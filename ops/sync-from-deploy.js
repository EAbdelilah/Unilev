/**
 * Sync deployed addresses into ops/.env (preserves existing secrets/keys).
 * Usage: node ops/sync-from-deploy.js --input deployments/base.json
 *
 * Expected JSON keys (any subset): HOOK_ADDRESS, FLASH_VAULT_ADDRESS,
 * LIQUIDATION_KEEPER_ADDRESS, ROUTER_EXT_ADDRESS, PRICE_FEED_ADDRESS,
 * TOKEN_ADDRESS, TOKEN_ADDRESSES, RPC_URL
 */
const fs = require("fs");
const path = require("path");

function parseArgs(argv) {
  const out = {};
  for (let i = 2; i < argv.length; i++) {
    if (argv[i] === "--input") out.input = argv[++i];
    else if (argv[i] === "--env") out.env = argv[++i];
  }
  return out;
}

function readEnv(file) {
  if (!fs.existsSync(file)) return {};
  const lines = fs.readFileSync(file, "utf8").split(/\r?\n/);
  const obj = {};
  for (const line of lines) {
    const m = line.match(/^([A-Z0-9_]+)=(.*)$/);
    if (m) obj[m[1]] = m[2];
  }
  return obj;
}

function writeEnv(file, obj) {
  const keys = Object.keys(obj);
  const content = keys.map((k) => `${k}=${obj[k] ?? ""}`).join("\n") + "\n";
  fs.writeFileSync(file, content, "utf8");
}

const args = parseArgs(process.argv);
const input = args.input || "ops/deployments.json";
const envFile = args.env || "ops/.env";
if (!fs.existsSync(input)) {
  console.error("Missing input:", input);
  process.exit(1);
}
const dep = JSON.parse(fs.readFileSync(input, "utf8"));
const env = readEnv(envFile);
const allowed = ["RPC_URL","HOOK_ADDRESS","FLASH_VAULT_ADDRESS","LIQUIDATION_KEEPER_ADDRESS","ROUTER_EXT_ADDRESS","PRICE_FEED_ADDRESS","TOKEN_ADDRESS","TOKEN_ADDRESSES","GOVERNANCE_MULTISIG"];
for (const k of allowed) {
  if (dep[k] !== undefined && dep[k] !== null && dep[k] !== "") env[k] = dep[k];
}
// never overwrite secrets from deployments file
for (const secret of ["PRIVATE_KEY","ALERT_WEBHOOK_URL","PAYOUT_RECIPIENTS","ORDERS_JSON","DRY_RUN","POLL_MS"]) {
  if (env[secret] === undefined && dep[secret] !== undefined) env[secret] = dep[secret];
}
writeEnv(envFile, env);
console.log("synced", input, "->", envFile);
