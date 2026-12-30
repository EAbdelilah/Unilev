# V5 Bad-Debt / Ops Readiness Runbook

## Signals (monitor)
- `EswapMarginHook.BadDebtRecorded(currency, amount)` — uncovered shortfall booked.
- `EswapMarginHook.badDebt(currency)` — outstanding bad debt per currency.
- `EswapMarginHook.insuranceFund(currency)` — insurance backing per currency.
- `EswapSolverVault.ShortfallRealized(positionId, reporter, loss)` — vault NAV shortfall.
- `EswapSolverVault.WithdrawQueued/WithdrawRequestProcessed` — liquidity pressure.
- Oracle freshness / `PriceFeed` revert or zero-price paths; pause state.

## Bad-debt handling (safe, PM-claim backed)
1. **Confirm bad debt:** read `hook.badDebt(currency)`.
2. **Recapitalize:** owner calls `hook.repayBadDebt(currency, amount)` after approving token to hook.
   - Hook pulls tokens, settles to PoolManager, mints PM claim, credits `insuranceFund`, reduces `badDebt`.
   - This preserves PM-claim backing (no sweepable-residue desync).
3. **Verify:** `badDebt` decreased, `insuranceFund` increased by same amount, hook PM claim balance increased.

## Solver-vault shortfall
- Only trusted `reporter` calls `vault.realizeShortfall(positionId, loss)` (capped to recorded principal).
- Before realizing, ensure position is settled/closed path is complete per ops procedure.
- After realization, monitor vault share price / `totalAssets()` / queued withdrawals.

## Emergency controls
- Pause opens via `setEmergencyPause(true)` (timelock/owner path as configured).
- Keep close/liquidation available during incident response.
- For oracle incident: confirm feed health before unpausing; do not bypass staleness checks.

## Operational checklist
- Keeper runs: liquidation, trigger orders, withdraw-queue processing.
- Alerting: badDebt > 0, insuranceFund below threshold, vault reserve/utilization/queue growth, stale oracle, failed tx spikes.
- Governance: timelock/multisig holds owner roles; deployer EOA has no privileged role.
- Pre-prod: full `forge test --via-ir` green on release commit; external audit sign-off.
