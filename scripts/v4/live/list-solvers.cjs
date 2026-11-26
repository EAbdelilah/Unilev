/**
 * List currently whitelisted Eswap solvers from the live Router on Base.
 *
 *   node scripts/v4/live/list-solvers.cjs
 *
 * Scans the last 500 blocks for SolverWhitelisted events, then confirms each
 * candidate against the on-chain registeredSolvers() getter. The live router
 * does not emit SolverWhitelisted, so SolverNotionalCapUpdated events and the
 * canonical solver address are also used as candidates.
 */
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");

const CHAIN_ID = 8453;
const WINDOW = 500;
const ROUTER = ethers.getAddress("0x5b226aE5158de86f1E616875dBab886870B9aAd9");
const CANONICAL_SOLVER = ethers.getAddress("0x3fc88b834aC96Fa4c65913a6D3d5523418f7F037");

const EVENT_ABI = [
    "event SolverWhitelisted(address indexed solver, bool approved)",
    "event SolverNotionalCapUpdated(address indexed solver, uint256 cap)",
];
const GETTER_ABI = ["function registeredSolvers(address) view returns (bool)"];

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

// Some hosted RPC plans restrict eth_getLogs to 10 blocks per request.
async function queryEventsInChunks(contract, filter, fromBlock, toBlock, size = 10) {
    const events = [];
    for (let start = fromBlock; start <= toBlock; start += size) {
        const end = Math.min(start + size - 1, toBlock);
        events.push(...(await contract.queryFilter(filter, start, end)));
    }
    return events;
}

async function main() {
    const provider = new ethers.JsonRpcProvider(rpcUrl(), CHAIN_ID, { staticNetwork: true });
    const network = await provider.getNetwork();
    if (Number(network.chainId) !== CHAIN_ID) {
        throw new Error(`RPC chain ${network.chainId} != ${CHAIN_ID}`);
    }

    const router = new ethers.Contract(ROUTER, EVENT_ABI, provider);
    const latest = await provider.getBlockNumber();
    const fromBlock = Math.max(0, latest - WINDOW);

    const [whitelistEvents, capEvents] = await Promise.all([
        queryEventsInChunks(router, router.filters.SolverWhitelisted(), fromBlock, latest),
        queryEventsInChunks(router, router.filters.SolverNotionalCapUpdated(), fromBlock, latest),
    ]);

    const candidates = new Set([CANONICAL_SOLVER]);
    for (const event of whitelistEvents) candidates.add(event.args.solver);
    for (const event of capEvents) candidates.add(event.args.solver);

    const readRouter = new ethers.Contract(ROUTER, GETTER_ABI, provider);
    const whitelisted = [];
    for (const candidate of candidates) {
        if (await readRouter.registeredSolvers(candidate)) whitelisted.push(candidate);
    }

    console.log("=== Eswap Router whitelisted solvers (Base 8453) ===");
    console.log(`Blocks scanned     : ${fromBlock} - ${latest}`);
    console.log(`SolverWhitelisted  : ${whitelistEvents.length} event(s) in window`);
    if (whitelistEvents.length === 0) {
        console.log("Note: the live router does not emit SolverWhitelisted; status is read from registeredSolvers().");
    }
    if (whitelisted.length === 0) {
        console.log("Currently whitelisted: none found in scanned candidates.");
    } else {
        for (const address of whitelisted) console.log(`WHITELISTED ${address}`);
    }
}

main().catch((error) => {
    console.error("ERROR:", error.shortMessage || error.message);
    process.exit(1);
});
