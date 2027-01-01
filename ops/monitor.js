/**
 * Minimal health monitor (template). Reads v4 hook/vault/oracle signals and prints alerts.
 * Exit code 2 = critical alert. Configure ops/.env (or env vars).
 */
const { ethers } = require("ethers");
const { sendAlert } = require("./alert");
try { require("dotenv").config({ path: process.env.OPS_ENV || "ops/.env" }); } catch {}

const HOOK_ABI = [
  "function badDebt(address) view returns (uint256)",
  "function insuranceFund(address) view returns (uint256)",
  "function emergencyPaused() view returns (bool)",
  "function pauseExpiry() view returns (uint256)",
  "function owner() view returns (address)",
];
const VAULT_ABI = [
  "function balance() view returns (uint256)",
  "function totalPulled() view returns (uint256)",
  "function maxOutstanding() view returns (uint256)",
  "function outstanding(address) view returns (uint256)",
  "function solver() view returns (address)",
];
const FEED_ABI = [
  "function getAmountInUsd(address token, uint256 amount) view returns (uint256)",
  "function getTwapPrice(address token) view returns (uint256)",
];
const EXT_ABI = [
  "function spotSwapFeeBps() view returns (uint16)",
  "function spotFeeTreasury() view returns (address)",
];

async function main() {
  const rpc = process.env.RPC_URL;
  if (!rpc) throw new Error("RPC_URL required");
  const provider = new ethers.JsonRpcProvider(rpc);
  const token = process.env.TOKEN_ADDRESS;
  const hookAddr = process.env.HOOK_ADDRESS;
  const vaultAddr = process.env.FLASH_VAULT_ADDRESS;
  const feedAddr = process.env.PRICE_FEED_ADDRESS;
  const extAddr = process.env.ROUTER_EXT_ADDRESS;
  let critical = false;
  const alerts = [];

  if (hookAddr && token) {
    const hook = new ethers.Contract(hookAddr, HOOK_ABI, provider);
    const [badDebt, insurance, paused, pauseExpiry, owner] = await Promise.all([
      hook.badDebt(token), hook.insuranceFund(token), hook.emergencyPaused(), hook.pauseExpiry(), hook.owner()
    ]);
    console.log(JSON.stringify({ hook: hookAddr, owner, paused, pauseExpiry: pauseExpiry.toString(), badDebt: badDebt.toString(), insuranceFund: insurance.toString() }));
    if (badDebt > 0n) { critical = true; alerts.push(`CRITICAL badDebt>0 hook=${hookAddr} token=${token} badDebt=${badDebt}`); }
    if (paused) { alerts.push(`WARN emergencyPaused=true hook=${hookAddr}`); }
  } else {
    console.log("skip hook checks (HOOK_ADDRESS/TOKEN_ADDRESS missing)");
  }

  if (vaultAddr) {
    const vault = new ethers.Contract(vaultAddr, VAULT_ABI, provider);
    const solver = await vault.solver();
    const [bal, totalPulled, maxOutstanding, solverOut] = await Promise.all([
      vault.balance(), vault.totalPulled(), vault.maxOutstanding(), vault.outstanding(solver)
    ]);
    console.log(JSON.stringify({ vault: vaultAddr, solver, balance: bal.toString(), totalPulled: totalPulled.toString(), maxOutstanding: maxOutstanding.toString(), solverOutstanding: solverOut.toString() }));
    if (bal < solverOut) { critical = true; alerts.push(`CRITICAL vault balance < outstanding vault=${vaultAddr}`); }
    if (maxOutstanding > 0n && totalPulled > maxOutstanding) { critical = true; alerts.push(`CRITICAL totalPulled > maxOutstanding vault=${vaultAddr}`); }
  } else {
    console.log("skip vault checks (FLASH_VAULT_ADDRESS missing)");
  }

  if (feedAddr && token) {
    const feed = new ethers.Contract(feedAddr, FEED_ABI, provider);
    try {
      const [usd, twap] = await Promise.all([
        feed.getAmountInUsd(token, 10n ** 18n),
        feed.getTwapPrice(token),
      ]);
      console.log(JSON.stringify({ feed: feedAddr, usdPer1e18: usd.toString(), twap: twap.toString() }));
      if (usd === 0n || twap === 0n) { critical = true; alerts.push(`CRITICAL oracle returned zero feed=${feedAddr} token=${token}`); }
    } catch (e) {
      critical = true; alerts.push(`CRITICAL oracle read failed feed=${feedAddr}: ${e.message}`);
    }
  } else {
    console.log("skip oracle checks (PRICE_FEED_ADDRESS/TOKEN_ADDRESS missing)");
  }

  if (extAddr) {
    const ext = new ethers.Contract(extAddr, EXT_ABI, provider);
    const [feeBps, treasury] = await Promise.all([ext.spotSwapFeeBps(), ext.spotFeeTreasury()]);
    console.log(JSON.stringify({ routerExt: extAddr, spotSwapFeeBps: Number(feeBps), spotFeeTreasury: treasury }));
    if (feeBps > 100) { critical = true; alerts.push(`CRITICAL spotSwapFeeBps>100 ext=${extAddr} feeBps=${feeBps}`); }
    const expectedTreasury = process.env.EXPECTED_SPOT_TREASURY;
    if (expectedTreasury && treasury.toLowerCase() !== expectedTreasury.toLowerCase()) {
      alerts.push(`WARN spotFeeTreasury changed ext=${extAddr} treasury=${treasury}`);
    }
  } else {
    console.log("skip routerExt checks (ROUTER_EXT_ADDRESS missing)");
  }

  for (const a of alerts) console.error("ALERT:", a);
  if (alerts.length) await sendAlert(`[eswap-ops] ${alerts.join(" | ")}`);
  process.exit(critical ? 2 : 0);
}

main().catch(async (e) => { console.error(e); try { await sendAlert(`[eswap-ops] monitor crashed: ${e.message}`); } catch {} process.exit(1); });

