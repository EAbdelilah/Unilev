import type { FetchResultFees, SimpleAdapter } from "../../adapters/types";
import { CHAIN } from "../../helpers/chains";
import { getBlock } from "../../helpers/getBlock";
import { getLogs } from "../../helpers/cache";
import { fetchURL } from "../../utils/fetchURL";
import { ethers } from "ethers";

/**
 * Eswap — leveraged swaps on Uniswap v4, Base mainnet.
 *
 * Every position open emits MultiPoolMarginOpened on the hook. `boughtAmount`
 * is the bought base-token amount and is the exact base for the protocol fee:
 *
 *   protocolReserve = boughtAmount * protocolFeeFor(trader) / 10000
 *   protocolFees[boughtCurrency] += protocolReserve
 *
 * The hook default is 10 bps (reserveFactor). Per-address overrides and global
 * ConfigSet changes are replayed from logs so historical days use the live tier.
 */

const HOOK = "0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8".toLowerCase();
const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913".toLowerCase();
const WETH = "0x4200000000000000000000000000000000000006".toLowerCase();
const CBBTC = "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf".toLowerCase();
const ZERO_HOOK = "0x0000000000000000000000000000000000000000".toLowerCase();

const MULTI_POOL_MARGIN_OPENED =
    "event MultiPoolMarginOpened(bytes32 indexed poolId,address indexed trader,uint8 leverage,uint256 marginAmount,uint256 boughtAmount)";
const ADDRESS_PROTOCOL_FEE_SET = "event AddressProtocolFeeSet(address indexed account,uint256 bps)";
const CONFIG_SET =
    "event ConfigSet((address treasury,address router,uint256 reserveFactor,uint160 maxPriceSwingBps,uint8 defaultMaxLeverage,bool requireTwapOracle) params)";

const DEFAULT_FEE_BPS = 10n;

interface Pool {
    readonly symbol: "WETH" | "cbBTC";
    readonly address: string;
    readonly decimals: number;
    readonly coinId: string;
    readonly poolIds: readonly string[];
}

function poolId(currency0: string, currency1: string, fee: number, tickSpacing: number, hooks: string): string {
    const encoded = ethers.utils.defaultAbiCoder.encode(
        ["address", "address", "uint24", "int24", "address"],
        [currency0, currency1, fee, tickSpacing, hooks],
    );
    return ethers.utils.keccak256(encoded).toLowerCase();
}

function idsFor(base: string): readonly string[] {
    const [currency0, currency1] = base < USDC ? [base, USDC] : [USDC, base];
    return [
        poolId(currency0, currency1, 3000, 60, HOOK), // accounting / hook pool
        poolId(currency0, currency1, 500, 10, ZERO_HOOK), // deep fill pool
    ];
}

const POOLS: readonly Pool[] = [
    {
        symbol: "WETH",
        address: WETH,
        decimals: 18,
        coinId: `base:${WETH}`,
        poolIds: idsFor(WETH),
    },
    {
        symbol: "cbBTC",
        address: CBBTC,
        decimals: 8,
        coinId: `base:${CBBTC}`,
        poolIds: idsFor(CBBTC),
    },
];

const POOL_BY_ID = new Map<string, Pool>();
for (const pool of POOLS) {
    for (const id of pool.poolIds) POOL_BY_ID.set(id, pool);
}

function toBigInt(value: unknown): bigint {
    return BigInt((value as { toString(): string }).toString());
}

function orderOf(log: { blockNumber?: number; logIndex?: number }): { block: number; index: number } {
    return { block: Number(log.blockNumber ?? 0), index: Number(log.logIndex ?? 0) };
}

function isBefore(
    candidate: { block: number; index: number },
    event: { block: number; index: number },
): boolean {
    return candidate.block < event.block || (candidate.block === event.block && candidate.index < event.index);
}

interface FeeChange {
    readonly order: { block: number; index: number };
    readonly bps: bigint;
}

async function fetchFees(timestamp: number): Promise<FetchResultFees> {
    const fromTimestamp = timestamp - 24 * 60 * 60;
    const [fromBlock, toBlock] = await Promise.all([
        getBlock(fromTimestamp, CHAIN.BASE, {}),
        getBlock(timestamp, CHAIN.BASE, {}),
    ]);

    const [openedLogs, feeOverrideLogs, configLogs] = await Promise.all([
        getLogs({
            chain: CHAIN.BASE,
            target: HOOK,
            eventAbi: MULTI_POOL_MARGIN_OPENED,
            fromBlock,
            toBlock,
            entireLog: true,
        }),
        getLogs({
            chain: CHAIN.BASE,
            target: HOOK,
            eventAbi: ADDRESS_PROTOCOL_FEE_SET,
            fromBlock,
            toBlock,
            entireLog: true,
        }),
        getLogs({
            chain: CHAIN.BASE,
            target: HOOK,
            eventAbi: CONFIG_SET,
            fromBlock,
            toBlock,
            entireLog: true,
        }),
    ]);

    const priceIds = [WETH, CBBTC, USDC].map((address) => `base:${address}`).join(",");
    const { coins } = await fetchURL(`https://coins.llama.fi/prices/historical/${timestamp}/${priceIds}`);
    const priceOf = (coinId: string): number => {
        const price = Number(coins?.[coinId]?.price ?? 0);
        if (!Number.isFinite(price) || price <= 0) throw new Error(`Missing historical price for ${coinId}`);
        return price;
    };

    const globalFeeChanges: FeeChange[] = configLogs
        .map((log: any) => ({
            order: orderOf(log),
            bps: toBigInt(log.args?.params?.reserveFactor ?? log.args?.[0]?.reserveFactor ?? DEFAULT_FEE_BPS),
        }))
        .sort((a: FeeChange, b: FeeChange) => a.order.block - b.order.block || a.order.index - b.order.index);

    const overrides = new Map<string, FeeChange[]>();
    for (const log of feeOverrideLogs as any[]) {
        const account = String(log.args?.account ?? log.args?.[0] ?? "").toLowerCase();
        if (!account) continue;
        const entries = overrides.get(account) ?? [];
        entries.push({
            order: orderOf(log),
            bps: toBigInt(log.args?.bps ?? log.args?.[1] ?? 0n),
        });
        overrides.set(account, entries);
    }

    let dailyVolume = 0;
    let dailyFees = 0;
    let dailyRevenue = 0;

    for (const log of openedLogs as any[]) {
        const args = log.args ?? log;
        const pool = POOL_BY_ID.get(String(args.poolId ?? args[0] ?? "").toLowerCase());
        if (!pool) continue; // ignore legacy/predecessor hook pools

        const eventOrder = orderOf(log);
        let globalBps = DEFAULT_FEE_BPS;
        for (const change of globalFeeChanges) {
            if (isBefore(change.order, eventOrder)) globalBps = change.bps;
        }

        const trader = String(args.trader ?? args[1] ?? "").toLowerCase();
        let effectiveBps = globalBps;
        const traderChanges = overrides.get(trader) ?? [];
        for (const change of traderChanges) {
            if (!isBefore(change.order, eventOrder)) continue;
            // bps = 0 clears an override and falls back to reserveFactor.
            effectiveBps = change.bps > 0n ? change.bps : globalBps;
        }

        const boughtRaw = toBigInt(args.boughtAmount ?? args[4]);
        const bought = Number(boughtRaw) / 10 ** pool.decimals;
        const basePrice = priceOf(pool.coinId);
        const volumeUsd = bought * basePrice;

        // Mirrors EswapMarginHookLogic.sol: protocolReserve is taken from the
        // bought currency itself, then credited to protocolFees[boughtCurrency].
        const feeRaw = (boughtRaw * effectiveBps) / 10_000n;
        const feeTokens = Number(feeRaw) / 10 ** pool.decimals;
        const feeUsd = feeTokens * basePrice;

        dailyVolume += volumeUsd;
        dailyFees += feeUsd;
        dailyRevenue += feeUsd; // protocolFees are retained by the protocol
    }

    return {
        dailyVolume: `${dailyVolume}`,
        dailyFees: `${dailyFees}`,
        dailyRevenue: `${dailyRevenue}`,
        timestamp,
    };
}

const adapter: SimpleAdapter = {
    version: 2,
    adapter: {
        [CHAIN.BASE]: {
            fetch: fetchFees,
            start: "2026-11-11",
            meta: {
                methodology:
                    "Volume is the USD value of boughtAmount in each MultiPoolMarginOpened event on the Eswap hook. " +
                    "Fees are boughtAmount multiplied by the effective protocol fee tier (default 10 bps of the " +
                    "bought token), replayed from ConfigSet and AddressProtocolFeeSet logs. All protocol fees are " +
                    "counted as revenue; no third-party audit claim is made.",
            },
        },
    },
};

export default adapter;
