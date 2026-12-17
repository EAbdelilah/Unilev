# V5 Static Analysis Triage

## Tooling

| Tool | Status | Command |
|---|---|---|
| `forge lint` (built-in) | available | `forge lint src/v4` |
| Slither | available via the real Python 3.12 install behind the `py` launcher | `slither . --compile-force-framework foundry` |
| Solhint | not installed (`node_modules` absent) | `npx solhint 'src/v4/**/*.sol'` after `npm install` |
| Yul/IR inspection | available | `forge inspect <contract> irOptimized` |

The Slither pass is a launch requirement and must be repeated on a machine with a
real Python install. The triage below covers `forge lint` on the frozen
candidate.

## Summary (`forge lint src/v4`, commit 899044c)

- 752 findings total, 271 in production files (the rest are legacy test files).
- Production findings by severity/kind:
  - `warning[unsafe-typecast]`: 91
  - `note[mixed-case-variable]`: 45 (naming style, matches Uniswap/`v4-core` conventions)
  - `note[unused-import]`: 38
  - `note[screaming-snake-case-immutable]`: 37
  - `note[asm-keccak256]`: 32 (intentional gas optimisation)
  - `note[unwrapped-modifier-logic]`: 16 (code-size suggestion)
  - `note[mixed-case-function]`: 11
  - `note[pascal-case-struct]`: 1

No production finding other than `unsafe-typecast` is a correctness warning.

## Slither

Command (from the project root, default profile):

```
slither . --compile-force-framework foundry
```

Result: **354 contracts analyzed with 101 detectors, 2743 results**. 1614 of the
raw finding lines touch production files (the rest are legacy test contracts).
Solc IR generation errors occurred only in fork TEST files
(`_seedLiquidity`, `setUp`, ...), never in a production contract.

Production findings by detector (raw line counts):

| Detector | Count | Triage |
|---|---|---|
| `reentrancy-vulnerabilities-1/3/4` | 846 | Mostly "state written after external call" / view reentrancy. The hook and router use transient/ReentrancyGuard locks on settlement entrypoints. Requires manual review per call site - the auditor's job. |
| `uninitialized-state-variables` | 115 | FALSE POSITIVE for the mirrored hook/logic storage: those slots are written through delegatecall from the logic contracts (Slither analyzes each contract alone). |
| `unused-return` | 108 | Benign: `manager.unlock/settle`, `swapMultiPoolFor*` return values are intentionally ignored. No unchecked raw ERC20 transfer found in this sample. |
| `block-timestamp` | 81 | Intended (pause expiry, deadlines, cached-price age). |
| `low-level-calls` | 56 | Intended (PoolManager, aggregator proxies, native transfers) with return checks. |
| `unused-state-variable` | 52 | Mirrored storage slots (see above) and legacy compat fields. |
| `calls-inside-a-loop` | 46 | Keeper scans, watch lists, settlement sweeps - bounded by design. |
| `arbitrary-from-in-transferfrom` | 22 | Intended: `from` is the trusted trader/solver after consent checks (`_swapCallback`, settlements, adapter). |
| `missing-zero-address-validation` | 22 | Review each; most are constructor/config setters that already validate elsewhere. |
| `divide-before-multiply` | 12 | Fee math `(amount*bps)/10000` then share split (rounding down, conservative) and intentional tick grid truncation. |
| `controlled-delegatecall` | 4 | FALSE POSITIVE: targets are the immutable `hookLogic`/`logic2`; selectors are fixed by `abi.encodeCall` and the fallback allowlist. |
| `incorrect-return-in-assembly` | 2 | FALSE POSITIVE: `_delegateToLogic` intentionally `return`s from the function in assembly. |
| `dangerous-strict-equalities` | 6 | Reviewed: pause expiry comparisons, zero-amount checks and queue `assets == 0` (handles by returning shares). |
| `local-variable-shadowing` | 4 | Style (`_solver` parameter vs `_solver()`). |
| others (naming, assembly, dead code, inheritance, complexity, lock-ether, events, digits, cache) | ~250 | Informational / style / intentional gas patterns. |

### Findings fixed in this pass

1. `missing-zero-address-validation` - added guards where a zero value would be dereferenced or silently no-op:
   - `EswapMarginHookLogic` constructor: `_logic2`/`_logic3` must be non-zero (a zero target would make the fallback delegatecall "succeed" with empty returndata).
   - `EswapTimelock.execute`: zero target rejected (a call to address(0) succeeds silently).
   - `EswapSolverAdapter` constructor: zero hook rejected.
   - `EswapCoWSettlement` constructor: zero router/settlement rejected.
   - Left as-is (zero is meaningful): `PriceFeed.setSequencerUptimeFeed` (zero disables the guard) and the TWAP anchor constructors (validated at deployment).
2. `EswapLeverageAdapter` parameter shadowing - renamed `_solver` to `solver_` in `setDefaultSolver`/`setBackupSolver`.
3. Reentrancy clusters - must be reviewed per call site during the external audit; the highest-risk ones are the settlement/payout paths in `EswapMarginHookLogic2` and vault attribution in `EswapRouter`.

## `unsafe-typecast` triage (91 production findings)

Grouped by cast target:

| Cast | Count | Classification |
|---|---|---|
| `uint256(...)` | 48 | from `int128` deltas after a `> 0` check, or from `uint160(address)` currency ids |
| `int256(...)` | 20 | from validated unsigned amounts (margin/borrow bounded by balance checks) |
| `int128(...)` | 14 | `SafeCast.toInt128` or `uint128(delta)` after sign checks / packing round-trips |
| `uint160(...)` | 4 | address -> currency id (lossless) |
| `uint16(...)` / `int24(...)` | 5 | bps and tick values already range-validated |

Examples of the recurring (safe) patterns:

- `receivedAmount = receivedDelta > 0 ? uint256(uint128(receivedDelta)) : 0;`
  (`EswapMarginHookLogic2/3`) - sign checked before the cast.
- `manager.unlock(abi.encode(currency, -SafeCast.toInt128(int256(amount)), true));`
  (`EswapMarginHook`) - `SafeCast` reverts on overflow.
- `int128 delta0 = int128(int256(packed >> 128));` (`EswapLeverageAdapter`)
  - inverse of a packing operation; the value was packed from an `int128`.

No unguarded narrowing cast was found in this pass. The auditor should still
review every `int128`/`uint128` conversion on settlement and liquidation paths
(27 in `EswapMarginHookLogic2`, 14 in `EswapMarginHookLogic3`, 12 in
`EswapMarginHook`), because a wrong bound there is a fund-loss class bug.

## Action items

1. Run Slither with the `foundry` framework on the candidate commit and triage
   every finding (launch gate).
2. Install Solhint and clear auto-fixable style findings.
3. Optionally annotate justified casts with `// forge-lint: disable-next-line(unsafe-typecast)`
   and a one-line reason, so future runs surface only new casts.
