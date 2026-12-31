/**
 * JIT/solver bot template.
 * Deployment-specific: build signed JIT params off-chain, then execute.
 * IMPORTANT: never attach stray ETH on ERC20-input swaps.
 */
const { ethers } = require("ethers");
try { require("dotenv").config({ path: process.env.OPS_ENV || "ops/.env" }); } catch {}

// TODO: replace with deployed RouterExt ABI / param shape.
const ROUTER_EXT_ABI = [
  "function executeJITSpotSwap((address keyCurrency0,address keyCurrency1,uint24 fee,int24 tickSpacing,address hooks,bool zeroForOne,int256 amountSpecified,address solver,uint256 solverOutput,uint256 minSolverOutput,address swapper,uint256 deadline,uint256 nonce) params, bytes solverSignature) payable returns (bytes)",
];

async function main() {
  const rpc = process.env.RPC_URL; const pk = process.env.PRIVATE_KEY; const ext = process.env.ROUTER_EXT_ADDRESS;
  if (!rpc || !ext) throw new Error("RPC_URL and ROUTER_EXT_ADDRESS required");
  const provider = new ethers.JsonRpcProvider(rpc);
  const wallet = pk ? new ethers.Wallet(pk, provider) : null;
  const routerExt = new ethers.Contract(ext, ROUTER_EXT_ABI, wallet || provider);
  const dryRun = (process.env.DRY_RUN ?? "true").toLowerCase() !== "false";
  console.log("jit solver template ready", { ext, dryRun, wallet: wallet?.address });
  // TODO: pull intent, quote, sign EIP-712 consent, simulate, then:
  // if (!dryRun) await routerExt.executeJITSpotSwap(params, sig, { value: nativeInputOnlyOrZero });
  console.log("No-op template: wire quote/signing/execution for your deployment.");
}
main().catch((e) => { console.error(e); process.exit(1); });

