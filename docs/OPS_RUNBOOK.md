# Ops Runbook (v4 / production)

> Status: **documentation/runbook only**. Not live ops. On-chain actions require the real owner/timelock/multisig; never use an EOA for production admin. This repo's working tree must be verified (`forge test --via-ir` green) and changes externally audited before mainnet.

## 1) Roles & key management
- **Owner / governance** = timelock + multisig (Gnosis Safe). No deployer EOA retains ownership/treasury. Use `scripts/v4/DeployTimelock.s.sol` pattern; accept ownership via timelock.
- **Hot keys (keepers/bots)**: liquidation keeper, trigger-order executor, withdraw-queue processor, JIT/solver executor. Least privilege; fund with gas only; rotate on compromise; rate-limit; separate keys per role.
- **Solver keys**: registered/whitelisted solvers only (`router.setSolverWhitelist`). Separate hot execution key from treasury; cap exposure.
- **Trusted reporter** (bad debt / shortfall realization): governance-approved operator/multisig; actions are on-chain and auditable. Never automate `rescueDrain`/shortfall realization without human review + timelock where applicable.
- **Secrets**: RPC, keeper keys, Basescan/alerts in a vault (not repo/.env committed). `.env` is local only.

## 2) Keeper / bot duties (keep running)

### Liquidation keeper
- Contract: `src/v4/EswapLiquidationKeeper.sol` (`addWatch/removeWatch`, `checkUpkeep/performUpkeep`, `liquidate/liquidateAll`, `quoteMinAmountOut`).
- Run: monitor watched `(poolKey,trader)` positions; call `checkUpkeep` off-chain; execute `performUpkeep`/`liquidate` when liquidatable and priced. Set `slippageBps` conservatively.
- Safety: simulate before send; cap gas; skip when oracle/TWAP unhealthy or pool paused for opens (closes/liquidations remain allowed by design). Alert on repeated revert.

### Trigger orders (limit/stop)
- Contract: `EswapRouterExt` trigger-order flow (`executeTriggerOrder` / signed trigger params; EIP-712 domain separator).
- Run: index signed orders off-chain, check trigger condition + position health/epoch, execute when valid. Respect nonce/expiry/epoch binding.
- Safety: never execute stale/epoch-mismatched orders; simulate; handle revert reasons (not hit, expired, nonce used, liquidatable).

### Withdraw queue / payouts
- Hook payout credits/claims: `EswapMarginHook.claimPayout(currency)` (and logic `claimPayout`). Failed settlement payouts become credits.
- Run: poll `payoutCredits`/events; prompt/auto-claim for users; reconcile credited vs transferred.
- Flash vault: `EswapFlashVault` (`pull/repay/fund/balance`, `maxOutstanding`). Solver router pulls per reason; monitor outstanding and cap.

### JIT / solver execution
- JIT spot: `EswapRouterExt.executeJITSpotSwap` (requires approved swapper, whitelisted solver, solver signature, oracle bounds). Atomic flash: `atomicMarginTrade` (owner/whitelisted executor, trusted-hook bound, minProfit, atomic repay).
- Run: solver listens for intents/quotes; signs EIP-712 consent; executes atomically; never attach stray ETH to ERC20-input calls (router/ext now refund, but treat as bug to avoid).
- Safety: enforce minProfit/slippage/oracle bounds off-chain too; cap notional; monitor revert rate.

### 1x spot / aggregator / AI-agent flow
- Plain AMM swap with no margin, debt, or position accounting: `EswapRouterExt.spotSwapExactInput`, `quoteSpotExactInput`, and EIP-712 / ERC-1271 `fillSpotIntent`.
- Fee: `spotSwapFeeBps` (default 5 bps, owner-only cap 100 bps) charged on input, paid to `spotFeeTreasury`. Quote through `quoteSpotExactInput(router.standardPoolKey(poolId), zeroForOne, amountIn)`.
- `fillSpotIntent` authorization: `i.payer`, `router.registeredSolvers(msg.sender)`, or `router.executorWhitelist(msg.sender)`; ECDSA or ERC-1271 signature from `i.payer`; per-payer `nonce` replay guard; deadline and `minAmountOut` enforced. Delegated native-input intents are rejected (`SpotNativeIntentDelegationUnsupported`) — payer must submit native themselves.
- Fee-on-transfer input tokens are rejected (`SpotFoTUnsupported`). Hook emergency pause halts plain mode too.

## 3) Monitoring & alerts (page on)

| Signal | Source | Alert when |
|---|---|---|
| Bad debt | `EswapMarginHook.badDebt(currency)` / `BadDebtRecorded` | > 0 or increasing |
| Insurance fund | `insuranceFund(currency)` | below threshold or sudden drop |
| Bad-debt repayment / shortfall | `BadDebtRepaid` / `realizeShortfall` / reporter actions | any manual event; verify operator |
| Vault solvency | `EswapFlashVault.balance/outstanding/maxOutstanding` | outstanding near cap, balance < outstanding, pull/repay failures |
| Oracle staleness/TWAP | price feed `getTwapPrice` / `getAmountInUsd` revert, deviation | stale, revert, or deviation > configured bps |
| Liquidatable positions | keeper `isPositionPriced`/`quoteMinAmountOut`/position health | backlog growing, keeper failing |
| Failed settlements/refunds | settlement/router revert logs; `payoutCredits` growth | spike in reverts / credits |
| Pause state | `emergencyPaused`, `pauseExpiry`, `EmergencyPauseToggled` | paused, near expiry, unexpected toggle |
| Auth/config drift | owner/treasury/routerExt/trustedHook/allowlists | any change not in change log / not timelock |

## 4) Incident / pause runbook

### Severity levels
- **SEV-1 (funds at risk / active exploit):** pause opens, halt solvers/keepers as needed, notify governance/multisig, snapshot state.
- **SEV-2 (oracle/liquidity/keeper failure):** degrade safely (stop new opens / stop routing), investigate, no panic drains.
- **SEV-3 (non-critical):** ticket + monitor.

### Emergency pause (opens only; close/liquidate/rebalance intended to remain)
1. Confirm signal (oracle bad, exploit, abnormal bad debt). 
2. Governance/multisig calls `EswapMarginHookLogic.setEmergencyPause(true)` (delegated via hook) / emergency pause path; record tx hash. Auto-expiry/max window enforced by contract (`MAX_PAUSE_DURATION`, pause window).
3. Halt keepers that open/increase risk; keep liquidation/close keepers running unless unsafe.
4. Announce status; freeze frontend routing to opens.
5. Post-incident: root cause, audit/patch, redeploy/migrate if needed, unpause via governance (`setEmergencyPause(false)`) after verification.

### Oracle/TWAP incident
- Stop new opens/solver routing for affected pairs; do not widen deviation blindly. Confirm feed health; if feed compromised, rotate feed via governance. Keep close/liquidation monitored.

### Bad debt / shortfall
- Page on `BadDebtRecorded`. Verify cause (oracle move, liquidation failure, insolvent position). 
- Trusted reporter/governance may `repayBadDebt` only from legitimate insurance funds; document amounts/tx. `rescueDrain`/realizeShortfall actions require governance approval + on-chain record (no EOA, no silent automation).

### Stuck funds / failed payout
- Verify `payoutCredits`; instruct/execute `claimPayout`. For vault, reconcile `balance` vs `outstanding`; only solver pull/repay per rules.

## 5) Change management
- All admin/config changes via timelock; publish change ticket with calldata, simulation, and rollback.
- Before enabling a new pool/token: set TWAP/oracle, allowlist borrow token, confirm decimals, run smoke open/close/liquidate on fork.
- After deploy/upgrade: run config verification script; confirm no EOA admin/treasury; record addresses.

## 6) Fresh V5 deployment (hardened bytecode)
- Build/deploy bytecode: `[profile.default]` and `[profile.deploy]` both use `optimizer_runs = 1` (B1 closed) and must stay in sync. `make build` / `make build-deploy` / `make check-eip170` and `.github/workflows/eip170-guard.yml` enforce EIP-170/EIP-3860 + cross-profile parity. Default `EswapMarginHook` runtime is 24,126 B (under 24,576 B).
- **Stage 1 — predeploy libraries (NO `--libraries` flag!)**: `FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Libraries.s.sol:DeployV5Libraries --rpc-url "$BASE_RPC_URL" --broadcast --verify`. Deploys `EswapMarginLib` at `0x22a72b3053b476fFaFF1203c6EA794AC46eCE736` and `EswapRouterExtLib` at `0x1213A85d40101049f7ad5EbA39088b56AF54ff6f` via the canonical CREATE2 factory. Solc embeds `settings.libraries` in metadata, so passing `--libraries` during stage 1 would change the libraries' own creationCode and CREATE2 addresses.
- **Stage 2 — protocol deploy**: `scripts/DeployV5Fresh.s.sol:DeployV5Fresh` verifies those libraries, mines hook salt via `scripts/v4/HookMiner.sol` (or uses `HOOK_SALT`), calls `setSpotSwapFee` and `setTriggerPriceFeed`, and starts 2-step ownership handoff to `TIMELOCK_ADMIN`. **Clear any stale `HOOK_SALT` from `.env` (`HOOK_SALT=0x000...0`) or re-mine it for the actual deployer EOA**, otherwise `invalid HOOK_SALT permission bits` will revert. Pass one `--libraries` flag per library:
  `--libraries "src/v4/EswapMarginLib.sol:EswapMarginLib:0x22a72b3053b476fFaFF1203c6EA794AC46eCE736" --libraries "src/v4/EswapRouterExt.sol:EswapRouterExtLib:0x1213A85d40101049f7ad5EbA39088b56AF54ff6f"`
- Off-chain salt helper: `node scripts/v4/mine-hook-salt.cjs <poolManager> <priceFeed> <logic1> <logic2> <initialOwner> [marginLibAddr]` (defaults to the deterministic `EswapMarginLib` address above).
- After broadcast: `scripts/PostDeployV5.s.sol`, `scripts/VerifyV5Config.s.sol`, `node ops/sync-from-deploy.js ...`, `node javascript/update-dashboard.js`, then `cd dashboard && npm run build`.

## 7) Repo artifacts
- docs/OPS_RUNBOOK.md (this runbook)
- ops/monitor.js (health/alert monitor, exit code 2 on critical)
- ops/liquidationKeeper.js (liquidation keeper loop, DRY_RUN default)
- ops/.env.example (config template)
- Trigger/withdraw-queue/JIT-solver keepers: implement per deployment using the same env/key pattern; wire to EswapRouterExt trigger/JIT functions and hook payout-credit events.

## 8) Minimum go-live checklist
- [ ] `forge test --via-ir` green on release commit; adversarial tests included.
- [ ] External audit complete; findings remediated.
- [ ] Timelock/multisig owns all admin/treasury; deployer has no control.
- [ ] Keepers running (liq/trigger/withdraw/solver) with alerts.
- [ ] Dashboards/alerts for bad debt, insurance, vault, oracle, pause, settlement failures.
- [ ] Pause/incident drill completed; keys stored/rotated; trusted reporter appointed.

