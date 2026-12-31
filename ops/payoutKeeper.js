/**
 * Payout/withdraw-queue keeper template.
 * Scans tokens for hook payout credits and calls claimPayout (dry-run by default).
 */
const { ethers } = require("ethers");
try { require("dotenv").config({ path: process.env.OPS_ENV || "ops/.env" }); } catch {}

const HOOK_ABI = [
  "function payoutCredits(address token, address to) view returns (uint256)",
  "function claimPayout(address currency) returns (uint256)",
];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function main() {
  const rpc = process.env.RPC_URL;
  const hookAddr = process.env.HOOK_ADDRESS;
  const pk = process.env.PRIVATE_KEY;
  const tokens = (process.env.TOKEN_ADDRESSES || process.env.TOKEN_ADDRESS || "").split(",").map(s=>s.trim()).filter(Boolean);
  const recipients = (process.env.PAYOUT_RECIPIENTS || "").split(",").map(s=>s.trim()).filter(Boolean);
  if (!rpc || !hookAddr) throw new Error("RPC_URL and HOOK_ADDRESS required");
  const provider = new ethers.JsonRpcProvider(rpc);
  const wallet = pk ? new ethers.Wallet(pk, provider) : null;
  const hook = new ethers.Contract(hookAddr, HOOK_ABI, wallet || provider);
  const dryRun = (process.env.DRY_RUN ?? "true").toLowerCase() !== "false";
  const pollMs = Number(process.env.POLL_MS || 30000);

  for (;;) {
    try {
      for (const token of tokens) {
        for (const to of recipients.length ? recipients : (wallet ? [wallet.address] : [])) {
          const credit = await hook.payoutCredits(token, to);
          console.log(JSON.stringify({ ts: new Date().toISOString(), token, to, credit: credit.toString() }));
          if (credit > 0n) {
            if (dryRun || !wallet) console.log("DRY_RUN: would claimPayout", token);
            else {
              const tx = await hook.claimPayout(token);
              console.log("claimPayout tx:", tx.hash);
              await tx.wait();
            }
          }
        }
      }
    } catch (e) { console.error("payout loop error:", e.message); }
    await sleep(pollMs);
  }
}
main().catch((e) => { console.error(e); process.exit(1); });

