/**
 * Whitelist an external solver on the live EswapRouter (Base mainnet).
 *
 *   node scripts/v4/live/register-solver.cjs --solver 0x...
 *   node scripts/v4/live/register-solver.cjs --solver 0x... --dry-run
 *
 * PRIVATE_KEY (owner key) is read silently from the root `.env`.
 */
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");

const CHAIN_ID = 8453;
const ROUTER = ethers.getAddress("0x5b226aE5158de86f1E616875dBab886870B9aAd9");
const ABI = ["function setSolverWhitelist(address solver, bool approved)"];

function loadEnv() {
    const env = {};
    const file = path.resolve(process.cwd(), ".env");
    if (!fs.existsSync(file)) return env;
    for (const line of fs.readFileSync(file, "utf8").split(/\r?\n/)) {
        const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/);
        if (m) env[m[1]] = m[2].replace(/^["']|["']$/g, "");
    }
    return env;
}

function parseArgs(argv) {
    let solver;
    let dryRun = false;
    for (let i = 0; i < argv.length; i += 1) {
        const arg = argv[i];
        if (arg === "--solver") {
            solver = argv[++i];
        } else if (arg.startsWith("--solver=")) {
            solver = arg.slice("--solver=".length);
        } else if (arg === "--dry-run") {
            dryRun = true;
        } else {
            throw new Error(`Unknown argument: ${arg}`);
        }
    }
    return { solver, dryRun };
}

async function main() {
    const { solver: rawSolver, dryRun } = parseArgs(process.argv.slice(2));
    if (!rawSolver) {
        throw new Error("Usage: node scripts/v4/live/register-solver.cjs --solver <address> [--dry-run]");
    }
    const solver = ethers.getAddress(rawSolver);

    const env = loadEnv();
    const rpc = process.env.BASE_RPC_URL || env.BASE_RPC_URL || "https://mainnet.base.org";
    const provider = new ethers.JsonRpcProvider(rpc, CHAIN_ID, { staticNetwork: true });
    const network = await provider.getNetwork();
    if (Number(network.chainId) !== CHAIN_ID) {
        throw new Error(`RPC chain ${network.chainId} != ${CHAIN_ID}`);
    }

    if (dryRun) {
        const data = new ethers.Interface(ABI).encodeFunctionData("setSolverWhitelist", [solver, true]);
        console.log("=== DRY RUN: no transaction broadcast ===");
        console.log(`To       : ${ROUTER}`);
        console.log("Function : setSolverWhitelist(address,bool)");
        console.log(`Arguments: ${solver}, true`);
        console.log(`Calldata : ${data}`);
        return;
    }

    const privateKey = process.env.PRIVATE_KEY || env.PRIVATE_KEY;
    if (!privateKey) throw new Error("PRIVATE_KEY (router owner key) is required to broadcast");

    const wallet = new ethers.Wallet(privateKey, provider);
    const router = new ethers.Contract(ROUTER, ABI, wallet);
    const tx = await router.setSolverWhitelist(solver, true);
    const receipt = await tx.wait();
    if (receipt.status !== 1) throw new Error(`Transaction reverted: ${tx.hash}`);

    console.log(`✅ Solver ${solver} whitelisted at tx ${tx.hash}`);
}

main().catch((error) => {
    console.error("ERROR:", error.shortMessage || error.message);
    process.exit(1);
});
