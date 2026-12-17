# V5 Static Analysis Triage

## Tooling

| Tool | Status | Command |
|---|---|---|
| `forge lint` (built-in) | available | `forge lint src/v4` |
| Slither | NOT available in this environment (no Python installation, only the Microsoft Store stub) | `pip install slither-analyzer && slither . --compile-force-framework foundry` on a Python-capable machine |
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
