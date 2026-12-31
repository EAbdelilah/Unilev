module.exports = {
  apps: [
    { name: "eswap-monitor", script: "ops/monitor.js", cron_restart: "*/5 * * * *", autorestart: false, env: { OPS_ENV: "ops/.env" } },
    { name: "eswap-liquidation-keeper", script: "ops/liquidationKeeper.js", autorestart: true, env: { OPS_ENV: "ops/.env" } },
    { name: "eswap-payout-keeper", script: "ops/payoutKeeper.js", autorestart: true, env: { OPS_ENV: "ops/.env" } },
  ],
};
