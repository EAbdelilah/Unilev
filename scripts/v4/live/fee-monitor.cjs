/**
 * Live protocol fee monitor for Eswap on Base mainnet.
 *
 *   node scripts/v4/live/fee-monitor.cjs
 *
 * Polls protocolFees(USDC/WETH) every 60s. On an increase it prints an alert
 * and, if TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are present in .env, sends
 * the same alert to Telegram. Credentials are never printed.
 */
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");

const CHAIN_ID = 8453;
const POLL_MS = 60_000;
const HOOK = ethers.getAddress("0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8");
const USDC = { address: ethers.getAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"), decimals: 6 };
const WETH = { address: ethers.getAddress("0x4200000000000000000000000000000000000006"), decimals: 18 };
const HOOK_ABI = ["function protocolFees(address currency) view returns (uint256)"];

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

function rpcUrl(env) {
    if (process.env.BASE_RPC_URL) return process.env.BASE_RPC_URL;
    if (env.BASE_RPC_URL) return env.BASE_RPC_URL;
    return "https://mainnet.base.org";
}

function formatUsdcAlert(value) {
    const [whole, fraction = ""] = ethers.formatUnits(value, USDC.decimals).split(".");
    return `${whole}.${fraction.slice(0, 2).padEnd(2, "0")}`;
}

async function sendTelegram(text, env) {
    const token = process.env.TELEGRAM_BOT_TOKEN || env.TELEGRAM_BOT_TOKEN;
    const chatId = process.env.TELEGRAM_CHAT_ID || env.TELEGRAM_CHAT_ID;
    if (!token || !chatId) return;

    const url = new URL(`https://api.telegram.org/bot${token}/sendMessage`);
    url.searchParams.set("chat_id", chatId);
    url.searchParams.set("text", text);
    try {
        const response = await fetch(url);
        if (!response.ok) console.warn(`Telegram alert failed: HTTP ${response.status}`);
    } catch (error) {
        console.warn(`Telegram alert failed: ${error.message}`);
    }
}

async function startFeeMonitor() {
    const env = loadEnv();
    const provider = new ethers.JsonRpcProvider(rpcUrl(env), CHAIN_ID, { staticNetwork: true });
    const network = await provider.getNetwork();
    if (Number(network.chainId) !== CHAIN_ID) {
        throw new Error(`RPC chain ${network.chainId} != ${CHAIN_ID}`);
    }

    const hook = new ethers.Contract(HOOK, HOOK_ABI, provider);
    let previous = null;

    const check = async () => {
        const [usdcFees, wethFees, blockNumber] = await Promise.all([
            hook.protocolFees(USDC.address),
            hook.protocolFees(WETH.address),
            provider.getBlockNumber(),
        ]);

        if (previous && (usdcFees > previous.usdc || wethFees > previous.weth)) {
            const usdcDelta = usdcFees > previous.usdc ? usdcFees - previous.usdc : 0n;
            const wethDelta = wethFees > previous.weth ? wethFees - previous.weth : 0n;
            const message =
                `🔔 NEW FEE: +${formatUsdcAlert(usdcDelta)} USDC / ` +
                `+${ethers.formatUnits(wethDelta, WETH.decimals)} WETH at block ${blockNumber}`;
            console.log(message);
            await sendTelegram(message, env);
        }

        previous = { usdc: usdcFees, weth: wethFees };
    };

    console.log("=== Eswap fee monitor started (60s interval, Ctrl+C to stop) ===");
    await check();

    const timer = setInterval(() => {
        check().catch((error) => {
            console.error("Fee check failed:", error.shortMessage || error.message);
        });
    }, POLL_MS);

    let stopped = false;
    const stop = () => {
        if (stopped) return;
        stopped = true;
        clearInterval(timer);
        console.log("\nFee monitor stopped.");
    };
    process.once("SIGINT", () => {
        stop();
        process.exit(0);
    });
    process.once("SIGTERM", () => {
        stop();
        process.exit(0);
    });

    return stop;
}

if (require.main === module) {
    startFeeMonitor().catch((error) => {
        console.error("FAILED:", error.shortMessage || error.message);
        process.exit(1);
    });
}

module.exports = { startFeeMonitor };
