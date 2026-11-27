/**
 * Eswap AgentKit action provider — drop-in for
 * `typescript/agentkit/src/action-providers/eswap/`.
 *
 * Actions
 *   get_eswap_margin_quote : read-only router/hook quote, including the live
 *                            protocol fee tier and 0%-carry comparison.
 *   open_spot_margin       : approve USDC, self-bond the borrow leg into the
 *                            router escrow, then call swapMultiPool.
 *
 * The provider is registered only on Base mainnet (chain ID 8453). All
 * addresses below are the canonical Base deployment; there are no env
 * overrides and no live calls in the unit tests.
 */
import "reflect-metadata";
import { ActionProvider, CreateAction, type EvmWalletProvider, type Network } from "@coinbase/agentkit";
import {
    encodeAbiParameters,
    encodeFunctionData,
    formatUnits,
    keccak256,
    parseUnits,
    type Address,
    type Hex,
} from "viem";
import {
    GetEswapQuoteSchema,
    OpenSpotMarginSchema,
    type GetEswapQuoteArgs,
    type OpenSpotMarginArgs,
} from "./schemas.js";

/** Canonical Base mainnet deployment. */
export const ESWAP_ADDRESSES = {
    hook: "0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8" as Address,
    router: "0x5b226aE5158de86f1E616875dBab886870B9aAd9" as Address,
    adapter: "0xC622558e9145dbe0Bc37Db5311e70f3F9Fa8cc48" as Address,
    quoter: "0xb1228De759119088D9aCEf20b80dD4ED93Dd2ba5" as Address,
    keeper: "0xe755c37CFC66873f563128DC4aF1D5f27Aa90B2F" as Address,
    poolManager: "0x498581fF718922c3f8e6A244956aF099B2652b2b" as Address,
    usdc: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address,
    weth: "0x4200000000000000000000000000000000000006" as Address,
    cbbtc: "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf" as Address,
} as const;

export const ESWAP_CHAIN_ID = 8453;
export const ESWAP_NETWORK_ID = "base-mainnet";
export const BASESCAN_TX_URL = "https://basescan.org/tx/";

export const LEVERAGE = 5;
export const DEFAULT_SLIPPAGE_TOLERANCE_BPS = 50;
export const DEFAULT_TX_DEADLINE_SECONDS = 900;
export const DEFAULT_PROTOCOL_FEE_BPS = 10n;
export const BENCHMARK_APR_BPS = 1200n;
export const CARRY_BENCHMARK_DAYS = 7n;
export const MAX_UINT256 = 2n ** 256n - 1n;

const POOL_KEY_COMPONENTS = [
    { name: "currency0", type: "address" },
    { name: "currency1", type: "address" },
    { name: "fee", type: "uint24" },
    { name: "tickSpacing", type: "int24" },
    { name: "hooks", type: "address" },
] as const;

const ERC20_ABI = [
    {
        name: "balanceOf",
        type: "function",
        stateMutability: "view",
        inputs: [{ name: "account", type: "address" }],
        outputs: [{ type: "uint256" }],
    },
    {
        name: "allowance",
        type: "function",
        stateMutability: "view",
        inputs: [
            { name: "owner", type: "address" },
            { name: "spender", type: "address" },
        ],
        outputs: [{ type: "uint256" }],
    },
    {
        name: "approve",
        type: "function",
        stateMutability: "nonpayable",
        inputs: [
            { name: "spender", type: "address" },
            { name: "value", type: "uint256" },
        ],
        outputs: [{ type: "bool" }],
    },
] as const;

const ROUTER_ABI = [
    {
        name: "quoteExactInput",
        type: "function",
        stateMutability: "view",
        inputs: [
            { name: "key", type: "tuple", components: POOL_KEY_COMPONENTS },
            { name: "zeroForOne", type: "bool" },
            { name: "amountSpecified", type: "int128" },
            { name: "leverage", type: "uint8" },
        ],
        outputs: [{ name: "amountOut", type: "int128" }],
    },
    {
        name: "swapMultiPool",
        type: "function",
        stateMutability: "payable",
        inputs: [
            {
                name: "params",
                type: "tuple",
                components: [
                    { name: "key", type: "tuple", components: POOL_KEY_COMPONENTS },
                    { name: "standardPoolKey", type: "tuple", components: POOL_KEY_COMPONENTS },
                    { name: "zeroForOne", type: "bool" },
                    { name: "amountSpecified", type: "int256" },
                    { name: "leverage", type: "uint8" },
                    { name: "solver", type: "address" },
                    { name: "hookData", type: "bytes" },
                    { name: "deadline", type: "uint256" },
                    { name: "minAmountOut", type: "uint256" },
                ],
            },
        ],
        outputs: [{ type: "bytes" }],
    },
    {
        name: "erc20BorrowEscrow",
        type: "function",
        stateMutability: "view",
        inputs: [
            { name: "solver", type: "address" },
            { name: "token", type: "address" },
        ],
        outputs: [{ type: "uint256" }],
    },
    {
        name: "depositBorrowEscrow",
        type: "function",
        stateMutability: "nonpayable",
        inputs: [
            { name: "token", type: "address" },
            { name: "amount", type: "uint256" },
        ],
        outputs: [],
    },
] as const;

const HOOK_ABI = [
    {
        name: "protocolFeeFor",
        type: "function",
        stateMutability: "view",
        inputs: [{ name: "trader", type: "address" }],
        outputs: [{ type: "uint256" }],
    },
    {
        name: "quoteOpenFit",
        type: "function",
        stateMutability: "view",
        inputs: [
            { name: "key", type: "tuple", components: POOL_KEY_COMPONENTS },
            { name: "trader", type: "address" },
            { name: "inputCurrency", type: "address" },
            { name: "leverage", type: "uint8" },
            { name: "marginAmount", type: "uint256" },
            { name: "borrowedAmount", type: "uint256" },
        ],
        outputs: [
            { name: "fits", type: "bool" },
            { name: "reason", type: "string" },
        ],
    },
] as const;

interface PoolKey {
    currency0: Address;
    currency1: Address;
    fee: number;
    tickSpacing: number;
    hooks: Address;
}

/** viem tuple args must be plain named objects, not the compact internal type. */
function abiPoolKey(key: PoolKey) {
    return {
        currency0: key.currency0,
        currency1: key.currency1,
        fee: key.fee,
        tickSpacing: key.tickSpacing,
        hooks: key.hooks,
    };
}

interface PairConfig {
    readonly id: "WETH/USDC" | "cbBTC/USDC";
    readonly base: Address;
    readonly baseSymbol: "WETH" | "cbBTC";
    readonly baseDecimals: number;
    readonly quote: Address;
    readonly quoteDecimals: number;
    /** True when currency0 (USDC) is sold to buy cbBTC; false for WETH. */
    readonly longZeroForOne: boolean;
    readonly hookPoolKey: PoolKey;
    readonly standardPoolKey: PoolKey;
}

const ZERO_HOOK = "0x0000000000000000000000000000000000000000" as Address;

function makePair(
    id: "WETH/USDC" | "cbBTC/USDC",
    base: Address,
    baseSymbol: "WETH" | "cbBTC",
    baseDecimals: number,
): PairConfig {
    const [currency0, currency1] =
        base.toLowerCase() < ESWAP_ADDRESSES.usdc.toLowerCase()
            ? [base, ESWAP_ADDRESSES.usdc]
            : [ESWAP_ADDRESSES.usdc, base];
    return {
        id,
        base,
        baseSymbol,
        baseDecimals,
        quote: ESWAP_ADDRESSES.usdc,
        quoteDecimals: 6,
        longZeroForOne: currency0 === ESWAP_ADDRESSES.usdc,
        hookPoolKey: { currency0, currency1, fee: 3000, tickSpacing: 60, hooks: ESWAP_ADDRESSES.hook },
        standardPoolKey: { currency0, currency1, fee: 500, tickSpacing: 10, hooks: ZERO_HOOK },
    };
}

export const PAIRS = {
    "WETH/USDC": makePair("WETH/USDC", ESWAP_ADDRESSES.weth, "WETH", 18),
    "cbBTC/USDC": makePair("cbBTC/USDC", ESWAP_ADDRESSES.cbbtc, "cbBTC", 8),
} as const;

export class EswapProviderError extends Error {
    public readonly code: string;

    constructor(code: string, message: string, options?: { cause?: unknown }) {
        super(message, options);
        this.name = "EswapProviderError";
        this.code = code;
    }
}

function isBaseNetwork(network: Network): boolean {
    if (network.protocolFamily !== "evm") return false;
    if (network.networkId === ESWAP_NETWORK_ID) return true;

    const chainId = network.chainId;
    if (typeof chainId === "number") return chainId === ESWAP_CHAIN_ID;
    if (typeof chainId !== "string") return false;
    if (chainId.startsWith("0x") || chainId.startsWith("0X")) return BigInt(chainId) === BigInt(ESWAP_CHAIN_ID);
    return chainId === String(ESWAP_CHAIN_ID);
}

function assertBase(network: Network): void {
    if (!isBaseNetwork(network)) {
        throw new EswapProviderError(
            "UNSUPPORTED_NETWORK",
            "Eswap 5x spot margin is only available on Base mainnet (chain ID 8453).",
        );
    }
}

function parseMargin(amount: string): bigint {
    const raw = parseUnits(amount.trim(), 6);
    if (raw <= 0n) throw new EswapProviderError("INVALID_COLLATERAL", "collateralAmount must be greater than zero");
    return raw;
}

function formatAmount(raw: bigint, decimals: number): string {
    const formatted = formatUnits(raw, decimals);
    return formatted.includes(".") ? formatted.replace(/0+$/, "").replace(/\.$/, "") : formatted;
}

function poolIdOf(key: PoolKey): Hex {
    return keccak256(
        encodeAbiParameters(
            [
                { type: "address" },
                { type: "address" },
                { type: "uint24" },
                { type: "int24" },
                { type: "address" },
            ],
            [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
        ),
    );
}

function protocolFeeRaw(boughtAmountRaw: bigint, feeBps: bigint): bigint {
    if (feeBps < 0n || feeBps > 10_000n) {
        throw new EswapProviderError("INVALID_FEE_TIER", `Hook returned an out-of-range fee tier: ${feeBps}`);
    }
    return (boughtAmountRaw * feeBps) / 10_000n;
}

function carrySavedRaw(borrowedRaw: bigint): bigint {
    return (borrowedRaw * BENCHMARK_APR_BPS * CARRY_BENCHMARK_DAYS) / (365n * 10_000n);
}

function minAmountOut(expectedOutRaw: bigint, slippageBps: number): bigint {
    return (expectedOutRaw * BigInt(10_000 - slippageBps)) / 10_000n;
}

async function readFeeBps(walletProvider: EvmWalletProvider, trader: Address): Promise<bigint> {
    try {
        const value = (await walletProvider.readContract({
            address: ESWAP_ADDRESSES.hook,
            abi: HOOK_ABI,
            functionName: "protocolFeeFor",
            args: [trader],
        })) as bigint;
        return BigInt(value.toString());
    } catch {
        return DEFAULT_PROTOCOL_FEE_BPS;
    }
}

async function quoteOutput(
    walletProvider: EvmWalletProvider,
    pair: PairConfig,
    marginRaw: bigint,
): Promise<bigint> {
    const value = (await walletProvider.readContract({
        address: ESWAP_ADDRESSES.router,
        abi: ROUTER_ABI,
        functionName: "quoteExactInput",
        args: [abiPoolKey(pair.hookPoolKey), pair.longZeroForOne, -marginRaw, LEVERAGE],
    })) as bigint;
    const amount = BigInt(value.toString());
    if (amount <= 0n) {
        throw new EswapProviderError("QUOTE_EMPTY", "Router returned a non-positive quote; refusing to continue.");
    }
    return amount;
}

export class EswapActionProvider extends ActionProvider<EvmWalletProvider> {
    constructor() {
        super("eswap", []);
    }

    /** @inheritdoc AgentKit — register actions on Base mainnet only. */
    supportsNetwork(network: Network): boolean {
        return isBaseNetwork(network);
    }

    @CreateAction({
        name: "get_eswap_margin_quote",
        description:
            "Quote a 5x Eswap spot-margin LONG on Base mainnet. Returns the router's expected base-token fill, " +
            "the live hook protocol fee tier (default 10 bps of bought amount), the hook's open-fit result, and the " +
            "0% carry saving versus a 12% APR benchmark. Read-only; sends no transaction. Pairs: WETH/USDC, cbBTC/USDC.",
        schema: GetEswapQuoteSchema,
    })
    async getEswapMarginQuote(walletProvider: EvmWalletProvider, args: GetEswapQuoteArgs): Promise<string> {
        assertBase(walletProvider.getNetwork());
        const trader = walletProvider.getAddress() as Address;
        const pair = PAIRS[args.pair as keyof typeof PAIRS];
        const marginRaw = parseMargin(args.collateralAmount);
        const notionalRaw = marginRaw * BigInt(LEVERAGE);
        const borrowedRaw = notionalRaw - marginRaw;

        const expectedOutRaw = await quoteOutput(walletProvider, pair, marginRaw);
        const feeBps = await readFeeBps(walletProvider, trader);
        const feeRaw = protocolFeeRaw(expectedOutRaw, feeBps);
        const savedRaw = carrySavedRaw(borrowedRaw);

        let fit: readonly [boolean, string] | undefined;
        try {
            fit = (await walletProvider.readContract({
                address: ESWAP_ADDRESSES.hook,
                abi: HOOK_ABI,
                functionName: "quoteOpenFit",
                args: [abiPoolKey(pair.hookPoolKey), trader, pair.quote, LEVERAGE, marginRaw, borrowedRaw],
            })) as readonly [boolean, string];
        } catch {
            fit = undefined;
        }

        const lines = [
            `**Eswap 5x Spot Margin Quote — ${pair.id} (Base mainnet)**`,
            `Collateral: ${formatAmount(marginRaw, 6)} USDC`,
            `Notional: ${formatAmount(notionalRaw, 6)} USDC (5x)`,
            `Borrow leg: ${formatAmount(borrowedRaw, 6)} USDC, 0.00% daily carry, self-bonded in escrow`,
            `Expected fill: ≈ ${formatAmount(expectedOutRaw, pair.baseDecimals)} ${pair.baseSymbol}`,
            `Protocol fee: ${formatAmount(feeRaw, pair.baseDecimals)} ${pair.baseSymbol} (${feeBps} bps of bought amount)`,
            `Pool ID: ${poolIdOf(pair.hookPoolKey)}`,
            `Hook: ${ESWAP_ADDRESSES.hook} • Router: ${ESWAP_ADDRESSES.router}`,
        ];
        if (fit) {
            lines.push(fit[0] ? `Open-fit: passes (${fit[1] || "all size gates"})` : `Open-fit: fails — ${fit[1]}`);
        }
        lines.push(
            `Carry comparison: the same ${formatAmount(borrowedRaw, 6)} USDC at 12% APR would cost ≈ ` +
                `${formatAmount(savedRaw, 6)} USDC over 7 days; Eswap charges 0.00% (illustrative benchmark).`,
            `_Estimate only. The executable floor uses the quote less the selected slippage tolerance; live depth varies._`,
        );
        return lines.join("\n");
    }

    @CreateAction({
        name: "open_spot_margin",
        description:
            "Open a 5x Eswap spot-margin LONG on Base mainnet with 0.00% daily borrow carry. Approves USDC to the " +
            "router if needed, self-bonds the 4x borrow leg in erc20BorrowEscrow, then sends swapMultiPool with a " +
            "quote-derived minAmountOut and a 15-minute deadline. Pairs: WETH/USDC, cbBTC/USDC. The default 10 bps " +
            "protocol fee is charged on the bought amount.",
        schema: OpenSpotMarginSchema,
    })
    async openSpotMargin(walletProvider: EvmWalletProvider, args: OpenSpotMarginArgs): Promise<string> {
        assertBase(walletProvider.getNetwork());
        const trader = walletProvider.getAddress() as Address;
        const pair = PAIRS[args.pair as keyof typeof PAIRS];
        const marginRaw = parseMargin(args.collateralAmount);
        const notionalRaw = marginRaw * BigInt(LEVERAGE);
        const borrowedRaw = notionalRaw - marginRaw;
        const slippageBps = args.slippageToleranceBps ?? DEFAULT_SLIPPAGE_TOLERANCE_BPS;

        const balanceRaw = BigInt(
            (
                (await walletProvider.readContract({
                    address: pair.quote,
                    abi: ERC20_ABI,
                    functionName: "balanceOf",
                    args: [trader],
                })) as bigint
            ).toString(),
        );
        if (balanceRaw < notionalRaw) {
            throw new EswapProviderError(
                "INSUFFICIENT_BALANCE",
                `Opening ${formatAmount(marginRaw, 6)} USDC at 5x requires ${formatAmount(notionalRaw, 6)} USDC ` +
                    `(margin plus the self-bonded borrow leg); wallet has ${formatAmount(balanceRaw, 6)} USDC.`,
            );
        }

        const allowanceRaw = BigInt(
            (
                (await walletProvider.readContract({
                    address: pair.quote,
                    abi: ERC20_ABI,
                    functionName: "allowance",
                    args: [trader, ESWAP_ADDRESSES.router],
                })) as bigint
            ).toString(),
        );
        if (allowanceRaw < notionalRaw) {
            const approveHash = await walletProvider.sendTransaction({
                to: pair.quote,
                data: encodeFunctionData({
                    abi: ERC20_ABI,
                    functionName: "approve",
                    args: [ESWAP_ADDRESSES.router, MAX_UINT256],
                }),
            });
            await walletProvider.waitForTransactionReceipt(approveHash);
        }

        const escrowedRaw = BigInt(
            (
                (await walletProvider.readContract({
                    address: ESWAP_ADDRESSES.router,
                    abi: ROUTER_ABI,
                    functionName: "erc20BorrowEscrow",
                    args: [trader, pair.quote],
                })) as bigint
            ).toString(),
        );
        let escrowDepositHash: Hex | undefined;
        if (escrowedRaw < borrowedRaw) {
            escrowDepositHash = await walletProvider.sendTransaction({
                to: ESWAP_ADDRESSES.router,
                data: encodeFunctionData({
                    abi: ROUTER_ABI,
                    functionName: "depositBorrowEscrow",
                    args: [pair.quote, borrowedRaw - escrowedRaw],
                }),
            });
            await walletProvider.waitForTransactionReceipt(escrowDepositHash);
        }

        const expectedOutRaw = await quoteOutput(walletProvider, pair, marginRaw);
        const feeBps = await readFeeBps(walletProvider, trader);
        const feeRaw = protocolFeeRaw(expectedOutRaw, feeBps);
        const deadline = BigInt(Math.floor(Date.now() / 1000) + DEFAULT_TX_DEADLINE_SECONDS);
        const openData = encodeFunctionData({
            abi: ROUTER_ABI,
            functionName: "swapMultiPool",
            args: [
                {
                    key: abiPoolKey(pair.hookPoolKey),
                    standardPoolKey: abiPoolKey(pair.standardPoolKey),
                    zeroForOne: pair.longZeroForOne,
                    amountSpecified: -marginRaw,
                    leverage: LEVERAGE,
                    solver: trader,
                    hookData: "0x",
                    deadline,
                    minAmountOut: minAmountOut(expectedOutRaw, slippageBps),
                },
            ],
        });
        const openHash = await walletProvider.sendTransaction({ to: ESWAP_ADDRESSES.router, data: openData });
        await walletProvider.waitForTransactionReceipt(openHash);

        return [
            "**Eswap 5x spot-margin order sent on Base**",
            `pair: ${pair.id}`,
            `collateral: ${formatAmount(marginRaw, 6)} USDC • notional: ${formatAmount(notionalRaw, 6)} USDC (5x)`,
            `borrow leg: ${formatAmount(borrowedRaw, 6)} USDC (0.00% daily carry)`,
            `minAmountOut: ${formatAmount(minAmountOut(expectedOutRaw, slippageBps), pair.baseDecimals)} ${pair.baseSymbol} (${slippageBps} bps slippage)`,
            `protocol fee: ${formatAmount(feeRaw, pair.baseDecimals)} ${pair.baseSymbol} (${feeBps} bps of bought amount)`,
            escrowDepositHash ? `escrow tx: ${BASESCAN_TX_URL}${escrowDepositHash}` : "escrow already covered",
            `open tx: ${BASESCAN_TX_URL}${openHash}`,
        ].join("\n");
    }
}

/** Factory export required by AgentKit conventions. */
export const eswapActionProvider = (): EswapActionProvider => new EswapActionProvider();

export type { GetEswapQuoteArgs, OpenSpotMarginArgs };
