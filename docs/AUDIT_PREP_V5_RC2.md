# V5 RC2 Audit-Prep / Internal Pre-Audit Evidence

Date: 2027-01-02 (local)
Scope requested: **rc2+ (margin/liquidation/JIT, 1x spot/intents, EswapRouterExtLib extraction, two-stage CREATE2 deploy/linking, ownership/timelock paths). Re-run full suite and re-freeze after fixes.**

## 1) Freeze / artifact identity
- Release line: `release/v5-hardening-rc2`
- Tag: `v5.0.0-rc2` (moved to B1-closed commit; see git tag)
- B1 commit: `4f13001` (default-profile EIP-170 fixed + guards)
- This pre-audit hardening commit: `HEAD` (adds DeployV5Fresh linked-bytecode guard + this report)
- Network target: Base mainnet (fresh V5 deploy; no V4 migration)
- Deploy profile: `FOUNDRY_PROFILE=deploy` (`optimizer_runs=1`, `via_ir=true`, Cancun, solc 0.8.27)

### EIP-170 / EIP-3860 (verified on this tree)
`node scripts/check-eip170.cjs` => PASS (`optimizer_runs: default=1 deploy=1`).

| Contract | Runtime (B) | Init (B) | Limit |
|---|---:|---:|---:|
| EswapMarginHook | 24126 | 25302 | 24576 / 49152 |
| EswapMarginHookLogic | 22368 | 23297 | 24576 / 49152 |
| EswapMarginHookLogic2 | 24140 | 24459 | 24576 / 49152 |
| EswapRouter | 23959 | 24727 | 24576 / 49152 |
| EswapRouterExt | 22275 | 23018 | 24576 / 49152 |
| EswapRouterExtLib | 3205 | 3235 | 24576 / 49152 |
| EswapMarginLib | 3631 | 3661 | 24576 / 49152 |
| EswapLeverageQuoter | 2352 | 2583 | 24576 / 49152 |
| PriceFeed | 3760 | 3804 | 24576 / 49152 |

Also verified: default and deploy profile runtime sizes are identical for all manifest contracts.

## 2) Verification evidence

### Scope-relevant suites (fresh run, this worktree)
Command shape: `forge test --via-ir -j 2` with generated skips, keeping scope suites.
Result: **121 passed, 0 failed, 14 skipped** (30 suites run). Includes:
- `src/v4/test/EswapSpotSwapTest.t.sol` (19/19)
- `EswapAtomicMarginHardeningTest` / `EswapAtomicMarginTest`
- `EswapJITSpotTest`
- `EswapLiquidationTest` / `EswapPartialLiquidationTest` / `EswapLiquidatorIncentiveTest`
- `EswapRouterAccessTest`
- `EswapTimelockTest`
- `EswapEmergencyPauseTest`
- `EswapReentrancyTest`
- `Eip170SizeGuardTest` (9/9)

### Full partitioned suite (same code-family run, RPC-flake rerun)
Command: `powershell -NoProfile -ExecutionPolicy Bypass -File $env:TEMP\opencode\run-partitions.ps1` (111 test files, batches of 12, `--via-ir -j 2`, generated skips).
Initial run result: **618 passed, 3 failed, 44 skipped (665 total)**.
All 3 failures were RPC infrastructure errors during fork setup (`block not found` / backend account fetch), not contract assertions:
- `EswapForkVerification.t.sol:EswapForkVerificationTest` setUp RPC error
- `EswapInvariantTest.t.sol:EswapLiveInvariantTest` setUp RPC error
- `ExternalSolverZeroTreasury.t.sol:ExternalSolverZeroTreasuryTest` setUp RPC error
Rerun of those 3 files: **53 passed, 0 failed, 14 skipped**.

Baseline full-suite run on identical B1 source before this report-only/script-guard change: **644 passed, 0 failed, 43 skipped (687 total)** (`Eip170SizeGuard` included). No production Solidity contract source changed in this pre-audit hardening commit.

### Static/tooling evidence
- `node scripts/check-eip170.cjs` PASS.
- `node javascript/update-dashboard.js --selftest` not rerun in this temp worktree (requires dashboard env context); last recorded passing on rc2/B1 prep in main workspace.
- `slither` not executed as a blocking gate here (not confirmed installed/configured for this Foundry profile in-session); recommend auditor-run Slither + manual review.

## 3) Focused internal review (named scope)

### A. 1x spot/intents (`EswapRouterExt`, `EswapRouterExtLib`)
Reviewed: `spotSwapExactInput`, `quoteSpotExactInput`, `fillSpotIntent`, `hashSpotIntent`, `_runSpotSwap`, `_spotSwapCallback`, `_isValidSignature`, fee config.

Positive controls observed:
- Trusted-hook binding: both entry and callback require `router.trustedHook() != 0` and key.hooks matches trusted hook.
- Deadline enforced in entry and callback.
- Nonce replay protection: `usedSpotIntentNonce[payer][nonce]` checked and set before swap; `DeadlineExpired` / `JITNonceUsed` revert.
- Signature validation: EIP-712 digest (`DOMAIN_SEPARATOR`, `SPOT_INTENT_TYPEHASH`) + OZ `ECDSA.tryRecover` (canonical low-s / malleability resistance) + ERC-1271 fallback for contract wallets.
- Native delegated-intent sourcing blocked (`SpotNativeIntentDelegationUnsupported`) because payer native cannot be pulled by third party.
- Filler authorization for delegated intents: payer, or `router.registeredSolvers`, or `router.executorWhitelist`.
- Plain AMM hookData `abi.encode(false, uint8(2))` (no margin/debt/position accounting).
- Output sent to explicit recipient via PoolManager `take`; minAmountOut/slippage enforced.
- Fee capped (`MAX_SPOT_SWAP_FEE_BPS = 100`) and treasury required when fee > 0.
- ERC20 input uses exact-received FoT check on swapAmount leg.

Residual / non-blocking notes:
- Delegated spot intent fill is permissioned (registered solver/executor or payer), not fully open to any signature holder. This is a product/integration constraint; document for aggregators.
- ERC20 fee leg is transferred separately and not FoT-checked (swapAmount leg is). For FoT tokens this can under-deliver treasury fee; impact is limited to fee accounting, not pool solvency.
- Two ERC20 `transferFrom` calls (swapAmount + fee) require sufficient allowance and inherit token-hook behavior; nonce/state ordering is safe.
- `VerifyV5Config` does not currently assert spot fee/treasury/router wiring.

### B. JIT/margin/liquidation
Reviewed entry points/tests and ownership of JIT plain-hookData path (regression-covered by atomic/JIT tests). Full line-by-line audit not claimed.
Evidence: atomic margin hardening + JIT spot + liquidation/partial/incentive/reentrancy suites passing. Prior checkpoint notes fix: `EswapMarginHookLogic2.afterSwap` decoded JIT hookData as margin schema; fixed by plain AMM hookData and ext-only path.

Residual / auditor focus:
- Margin accounting invariants across open/close/liquidation/partial liquidation/rebalance/bad debt.
- JIT hookData binding and any path where non-ext callers can influence margin state.
- Oracle freshness/staleness/confidence and liquidation sequencing under volatility.
- Native ETH accounting and transient settlement edge cases.

### C. EswapRouterExtLib extraction
Reviewed `EswapRouterExtLib` (same source file): signature verification, quote math, oracle-bound helpers, decimals handling.
- Extraction is size-motivated (EIP-170). No behavior change intended; runtime guarded by size/parity checks.
- `isValidSignature` returns false for zero signer and only falls back to ERC-1271 when code exists.

### D. Two-stage CREATE2 deploy/linking
Reviewed `DeployV5Libraries.s.sol` and `DeployV5Fresh.s.sol`.

Controls:
- Stage 1 deploys libs with canonical CREATE2 factory, fixed salts, fixed expected addresses, and asserts deployed address/code.
- Stage 2 asserts libs are predeployed at expected addresses, mines/validates hook salt, deploys hook/router/ext/quoter/pricefeed, wires router/ext/hook, sets spot fee, sets min collateral, transfers ownership.

Hardening fix applied in this pre-audit commit:
- `DeployV5Fresh` now fails closed if hook/routerExt creationCode contains an unlinked library placeholder (`__$...$__`) or if expected library addresses are not embedded in creationCode. This prevents an accidental unlinked/wrongly-linked deploy when `--libraries` flags are missing/mismatched.

Residual / operator controls:
- Stage ordering is still operator-critical: Stage 1 must run WITHOUT `--libraries`; Stage 2 must run WITH exact `--libraries` flags. (Documented; script now guards Stage 2 linkage.)
- `VerifyV5Config` is basic (owner/treasury/requireTwapOracle/paused/router owners). It should be extended before production to assert trusted hook, routerExt, spot fee/treasury, keeper, payout treasury, baseCurrency/caps, min collateral, and ownership acceptance state.

### E. Ownership / timelock paths
Reviewed hook/router/ext ownership surfaces.

Controls:
- `EswapRouter` and `EswapRouterExt` use OZ `Ownable2Step`.
- Hook ownership (logic storage, exposed through hook fallback) uses 2-step `transferOwnership`/`acceptOwnership` with zero-address guard and pending-owner check.
- Deploy script transfers router/routerExt/priceFeed/hook ownership to configured owner and logs target.

Residual notes:
- Hook ownership transfer cannot be canceled by setting pending owner to zero (OZ Ownable2Step allows cancel pattern); minor operational limitation.
- Final production owner must be real multisig/timelock and `acceptOwnership()` must be executed (VerifyV5Config currently checks owner == expected but not pending-state nuances).
- `VerifyV5Config` does not require `emergencyPaused == false` (it logs only) and does not check all privileged config.

## 4) Fixes made during this pre-audit pass
- `scripts/DeployV5Fresh.s.sol`: added `_assertLinked` + `_assertBytecodeContains` guards to fail closed on missing/mismatched library linking (no production contract bytecode change).

## 5) Recommended external-audit focus (still required)
- Economic solvency/liquidation correctness under oracle movement, partial liquidation, bad debt, rebates/incentives.
- JIT/margin hookData trust boundaries and all unlockCallback-authenticated paths.
- 1x spot intent semantics (permissioned fillers, fee/FoT edges, ERC-1271 signers, replay/domain separation).
- CREATE2 deployment procedure and governance/runbook correctness (two-stage linking, salt mining, ownership acceptance).
- Access control / pause / upgradeability-by-redeploy assumptions / emergency runbook.

## 6) Re-freeze
- If this hardening commit is accepted: rerun full suite, refresh `docs/RELEASE_V5_FREEZE.md` hash/note, move/annotate `v5.0.0-rc2` (or cut rc3) on `release/v5-hardening-rc2`.
- Current working audit conclusion: **no production-contract code changes; script hardening only; scoped tests green; full-suite RPC flakes rerun clean; EIP-170 guard green.**
