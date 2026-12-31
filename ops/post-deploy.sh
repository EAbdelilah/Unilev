#!/usr/bin/env sh
set -eu
DEPLOYMENTS="${1:-ops/deployments.json}"
[ -f "$DEPLOYMENTS" ] || { echo "Missing deployments file: $DEPLOYMENTS"; exit 1; }
node ops/sync-from-deploy.js --input "$DEPLOYMENTS" --env ops/.env
if command -v pm2 >/dev/null 2>&1; then
  pm2 startOrRestart ops/ecosystem.pm2.cjs --update-env
  pm2 save
  echo "PM2 services started/restarted."
else
  echo "PM2 not found. Install: npm i -g pm2"
  echo "Then run: pm2 start ops/ecosystem.pm2.cjs"
fi
echo "Monitor (cron/Task Scheduler) should run: node ops/monitor.js"
