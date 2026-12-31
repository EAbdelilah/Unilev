# Ops templates

Runnable templates (not deployed infra). Configure env, then run with Node 18+.

## Setup
1. Copy `.env.example` to `.env` and fill addresses/keys/RPC.
2. `npm install` (repo root) so `ethers` is available.
3. Ensure ABIs/addresses match the deployed release (run `node javascript/update-dashboard.js` after deploy).

## Post-deploy link (protocol deploy -> ops config)
1. Save deployed addresses as `ops/deployments.json` (see `ops/deployments.example.json`).
2. Run `powershell -ExecutionPolicy Bypass -File ops/post-deploy.ps1 -Deployments ops/deployments.json` (or `sh ops/post-deploy.sh ops/deployments.json`).
   - Syncs addresses into `ops/.env` (keeps existing secrets like `PRIVATE_KEY`/`ALERT_WEBHOOK_URL`).
   - Starts/restarts PM2 services from `ops/ecosystem.pm2.cjs`.

## Scripts
- `node ops/monitor.js` — one-shot health check (bad debt, insurance, vault, pause, oracle). Exit nonzero on critical alerts; sends `ALERT_WEBHOOK_URL` if set. Schedule via cron/Task Scheduler.
- `node ops/liquidationKeeper.js` — liquidation loop using `EswapLiquidationKeeper` (`checkUpkeep`/`performUpkeep`). Dry-run by default.
- `node ops/payoutKeeper.js` — scans payout credits and calls `claimPayout`. Dry-run by default.
- `node ops/triggerOrderKeeper.js` — trigger-order executor template (wire RouterExt ABI + orders source).
- `node ops/jitSolverBot.js` — JIT/solver executor template (wire quote/signing/EIP-712 + execution).

## Run as service
- PM2: `pm2 start ops/ecosystem.pm2.cjs`
- Windows Task Scheduler: schedule `node ops/monitor.js` every 5 min; run keepers as always-on tasks.
- cron: `*/5 * * * * cd /app && /usr/bin/node ops/monitor.js >> /var/log/eswap-monitor.log 2>&1`

## Safety
- Use separate hot keys per role; fund gas only.
- Mainnet admin actions go through timelock/multisig (`GOVERNANCE_MULTISIG=0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`).
- Set `DRY_RUN=true` until validated on fork/testnet.
