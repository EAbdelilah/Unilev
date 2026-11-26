/**
 * Read-only protocol fee accrual checker for Eswap on Base mainnet.
 *
 *   node scripts/v4/live/check-fees.cjs
 *   node scripts/v4/live/check-fees.cjs --watch   # same loop as fee-monitor.cjs
 *
 * Reads BASE_RPC_URL silently from the root `.env` (public RPC fallback).
 * No private key, no transaction, no --dry-run flag needed.
 */
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");

const CHAIN_ID = 8453;
const HOOK = ethers.getAddress("0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8");
const USDC = { address: ethers.getAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), decimals: 6, symbol: "USDC" };
const WETH = { address: ethers.getAddress("0x4200000000000000000000000000000000000006"), decimals: 18, symbol: "WETH" };

const HOOK_ABI = ["function protocolFees(address currency) view returns (uint256)"];
const ERC20_ABI = ["function balanceOf(address account) view returns (uint256)"];

function rpcUrl() {
    if (process.env.BASE_RPC_URL) return process.env.BASE_RPC_URL;
    const file = path.resolve(process.cwd(), ".env");
    if (fs.existsSync(file)) {
        for (const line of fs.readFileSync(file, "utf8").split(/\r?\n/)) {
            const m = line.match(/^\s*BASE_RPC_URL\s*=\s*(.*?)\s*$/);
            if (m) return m[1].replace(/^["']|["']$/g, "");
        }
    }
    return "https://mainnet.base.org";
}

function formatFixed(value, decimals) {
    const [whole, fraction = ""] = ethers.formatUnits(value, decimals).split(".");
    return `${whole}.${fraction.padEnd(decimals, "0").slice(0, decimals)}`;
}

async function main() {
    const provider = new ethers.JsonRpcProvider(rpcUrl(), CHAIN_ID, { staticNetwork: true });
    const network = await provider.getNetwork();
    if (Number(network.chainId) !== CHAIN_ID) {
        throw new Error(`RPC chain ${network.chainId} != ${CHAIN_ID}`);
    }

    const hook = new ethers.Contract(HOOK, HOOK_ABI, provider);
    const [usdcFees, wethFees, usdcBalance, wethBalance, blockNumber] = await Promise.all([
        hook.protocolFees(USDC.address),
        hook.protocolFees(WETH.address),
        new ethers.Contract(USDC.address, ERC20_ABI, provider).balanceOf(HOOK),
        new ethers.Contract(WETH.address, ERC20_ABI, provider).balanceOf(HOOK),
        provider.getBlockNumber(),
    ]);

    console.log("=== Eswap Protocol Fee Accrual (Base Mainnet) ===");
    console.log(`USDC fees accrued : ${formatFixed(usdcFees, USDC.decimals)} USDC`);
    console.log(`WETH fees accrued : ${formatFixed(wethFees, WETH.decimals)} WETH`);
    console.log(`Hook USDC balance : ${formatFixed(usdcBalance, USDC.decimals)} USDC`);
    console.log(`Hook WETH balance : ${formatFixed(wethBalance, WETH.decimals)} WETH`);
    console.log(`Checked at block  : ${blockNumber}`);
}

if (process.argv.includes("--watch")) {
    const { startFeeMonitor } = require("./fee-monitor.cjs");
    startFeeMonitor().catch((error) => {
        console.error("FAILED:", error.shortMessage || error.message);
        process.exit(1);
    });
} else {
    main().catch((error) => {
        console.error("FAILED:", error.shortMessage || error.message);
        process.exit(1);
    });
}
