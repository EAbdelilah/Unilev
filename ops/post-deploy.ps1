param(
  [string]$Deployments = "ops/deployments.json",
  [switch]$RestartOnly
)

$ErrorActionPreference = "Stop"
if (-not (Test-Path $Deployments)) { throw "Missing deployments file: $Deployments" }

node ops/sync-from-deploy.js --input $Deployments --env ops/.env

if (Get-Command pm2 -ErrorAction SilentlyContinue) {
  pm2 startOrRestart ops/ecosystem.pm2.cjs --update-env
  pm2 save
  Write-Host "PM2 services started/restarted."
} else {
  Write-Host "PM2 not found. Install: npm i -g pm2"
  Write-Host "Then run: pm2 start ops/ecosystem.pm2.cjs"
}

Write-Host "Monitor (cron/Task Scheduler) should run: node ops/monitor.js"
