/**
 * Trigger-order executor template.
 * Deployment-specific: feed signed orders into ORDERS_JSON (file path) and wire exact RouterExt ABI/args.
 */
const fs = require("fs");
const { ethers } = require("ethers");
try { require("dotenv").config({ path: process.env.OPS_ENV || "ops/.env" }); } catch {}

// TODO: replace with deployed RouterExt ABI for trigger execution.
const ROUTER_EXT_ABI = [
  "function executeTriggerOrder(bytes order, bytes signature) returns (bytes)",
];

async function main() {
  const rpc = process.env.RPC_URL; const pk = process.env.PRIVATE_KEY; const ext = process.env.ROUTER_EXT_ADDRESS;
  const ordersPath = process.env.ORDERS_JSON || "ops/orders.json";
  if (!rpc || !ext) throw new Error("RPC_URL and ROUTER_EXT_ADDRESS required");
  const provider = new ethers.JsonRpcProvider(rpc);
  const wallet = pk ? new ethers.Wallet(pk, provider) : null;
  const routerExt = new ethers.Contract(ext, ROUTER_EXT_ABI, wallet || provider);
  const dryRun = (process.env.DRY_RUN ?? "true").toLowerCase() !== "false";
  if (!fs.existsSync(ordersPath)) { console.log("no orders file:", ordersPath); return; }
  const orders = JSON.parse(fs.readFileSync(ordersPath, "utf8"));
  for (const o of orders) {
    try {
      if (dryRun || !wallet) { console.log("DRY_RUN trigger order", o.id || "(no id)"); continue; }
      const tx = await routerExt.executeTriggerOrder(o.order, o.signature);
      console.log("trigger tx:", tx.hash); await tx.wait();
    } catch (e) { console.error("trigger order failed:", o.id, e.message); }
  }
}
main().catch((e) => { console.error(e); process.exit(1); });

