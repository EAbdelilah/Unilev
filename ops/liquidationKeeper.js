/**
 * Liquidation keeper template (dry-run by default).
 * Uses EswapLiquidationKeeper contract. Requires deployed keeper + watchlist.
 */
const { ethers } = require("ethers");
try { require("dotenv").config({ path: process.env.OPS_ENV || "ops/.env" }); } catch {}

const KEEPER_ABI = [
  "function watchesLength() view returns (uint256)",
  "function checkUpkeep(bytes checkData) view returns (bool upkeepNeeded, bytes performData)",
  "function performUpkeep(bytes performData)",
  "function liquidateAll() returns (uint256[])",
  "function owner() view returns (address)",
];

async function sleep(ms){ return new Promise(r=>setTimeout(r, ms)); }

async function main() {
  const rpc = process.env.RPC_URL;
  const pk = process.env.PRIVATE_KEY;
  const keeperAddr = process.env.LIQUIDATION_KEEPER_ADDRESS;
  if (!rpc || !keeperAddr) throw new Error("RPC_URL and LIQUIDATION_KEEPER_ADDRESS required");
  const provider = new ethers.JsonRpcProvider(rpc);
  const wallet = pk ? new ethers.Wallet(pk, provider) : null;
  const keeper = new ethers.Contract(keeperAddr, KEEPER_ABI, wallet || provider);
  const dryRun = (process.env.DRY_RUN ?? "true").toLowerCase() !== "false";
  const pollMs = Number(process.env.POLL_MS || 15000);

  console.log(`keeper=${keeperAddr} dryRun=${dryRun} pollMs=${pollMs}`);
  for (;;) {
    try {
      const len = await keeper.watchesLength();
      const [upkeepNeeded, performData] = await keeper.checkUpkeep("0x");
      console.log(JSON.stringify({ ts: new Date().toISOString(), watches: len.toString(), upkeepNeeded }));
      if (upkeepNeeded) {
        if (dryRun || !wallet) {
          console.log("DRY_RUN: would performUpkeep", performData);
        } else {
          const tx = await keeper.performUpkeep(performData);
          console.log("performUpkeep tx:", tx.hash);
          const rc = await tx.wait();
          console.log("status:", rc.status);
        }
      }
    } catch (e) {
      console.error("keeper loop error:", e.message);
    }
    await sleep(pollMs);
  }
}

main().catch((e) => { console.error(e); process.exit(1); });

