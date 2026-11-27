import { describe, expect, it } from "vitest";
import { getFunctionSelector, type Address, type Hex } from "viem";
import type { EvmWalletProvider } from "@coinbase/agentkit";
import {
    ESWAP_ADDRESSES,
    eswapActionProvider,
    PAIRS,
} from "./eswapActionProvider.js";
import { OpenSpotMarginSchema } from "./schemas.js";

const TRADER = "0xC3bda178808aB93Ced2D3a8f4c21d34f06436988" as Address;
const QUOTE_WETH_RAW = 2_162_485_868_520_759n; // 1 USDC margin, 5x -> ~0.00216249 WETH
const QUOTE_CBBTC_RAW = 2_100_000n; // 1 USDC margin, 5x -> ~0.021 cbBTC

const SEL_APPROVE = getFunctionSelector("approve(address,uint256)");
const SEL_DEPOSIT_ESCROW = getFunctionSelector("depositBorrowEscrow(address,uint256)");
const SEL_SWAP_MULTI_POOL = getFunctionSelector(
    "swapMultiPool(((address,address,uint24,int24,address),(address,address,uint24,int24,address),bool,int256,uint8,address,bytes,uint256,uint256))",
);

type NetworkStub = { protocolFamily: string; networkId?: string; chainId?: string | number };

interface MockOptions {
    readonly network?: NetworkStub;
    readonly quoteRaw?: bigint;
    readonly balanceRaw?: bigint;
    readonly allowanceRaw?: bigint;
    readonly escrowRaw?: bigint;
    readonly feeBps?: bigint;
    readonly openFit?: readonly [boolean, string];
}

interface ReadLog {
    readonly functionName: string;
    readonly address: Address;
    readonly args: readonly unknown[];
}

interface SendLog {
    readonly to: Address;
    readonly data: Hex;
}

/** Fully in-memory wallet stub: any unexpected call throws instead of reaching RPC. */
function makeWallet(options: MockOptions = {}) {
    const reads: ReadLog[] = [];
    const sends: SendLog[] = [];
    let tx = 0;

    const wallet = {
        getAddress: () => TRADER,
        getNetwork: () =>
            options.network ?? ({ protocolFamily: "evm", networkId: "base-mainnet", chainId: "8453" } as NetworkStub),
        readContract: async (call: { address: Address; functionName: string; args?: readonly unknown[] }) => {
            reads.push({ functionName: call.functionName, address: call.address, args: call.args ?? [] });
            switch (call.functionName) {
                case "quoteExactInput":
                    return options.quoteRaw ?? QUOTE_WETH_RAW;
                case "protocolFeeFor":
                    return options.feeBps ?? 10n;
                case "quoteOpenFit":
                    return options.openFit ?? ([true, ""] as const);
                case "balanceOf":
                    return options.balanceRaw ?? 1_000_000_000n; // 1,000 USDC
                case "allowance":
                    return options.allowanceRaw ?? 0n;
                case "erc20BorrowEscrow":
                    return options.escrowRaw ?? 0n;
                default:
                    throw new Error(`Unexpected readContract call: ${call.functionName}`);
            }
        },
        sendTransaction: async (txCall: { to: Address; data: Hex }) => {
            sends.push({ to: txCall.to, data: txCall.data });
            tx += 1;
            return `0x${tx.toString(16).padStart(64, "0")}` as Hex;
        },
        waitForTransactionReceipt: async () => ({ status: "success" }),
    };

    return { wallet: wallet as unknown as EvmWalletProvider, reads, sends };
}

describe("EswapActionProvider.supportsNetwork", () => {
    it("registers only on Base mainnet", () => {
        const provider = eswapActionProvider();
        expect(provider.name).toBe("eswap");
        expect(provider.supportsNetwork({ protocolFamily: "evm", networkId: "base-mainnet" } as never)).toBe(true);
        expect(provider.supportsNetwork({ protocolFamily: "evm", chainId: "8453" } as never)).toBe(true);
        expect(provider.supportsNetwork({ protocolFamily: "evm", chainId: "0x2105" } as never)).toBe(true);
        expect(provider.supportsNetwork({ protocolFamily: "evm", chainId: 8453 } as never)).toBe(true);
        expect(provider.supportsNetwork({ protocolFamily: "evm", chainId: "1" } as never)).toBe(false);
        expect(provider.supportsNetwork({ protocolFamily: "solana", networkId: "solana-mainnet" } as never)).toBe(false);
    });
});

describe("get_eswap_margin_quote", () => {
    it("reads the canonical router/hook with negative exact-input margin and sends nothing", async () => {
        const { wallet, reads, sends } = makeWallet();
        const result = await eswapActionProvider().getEswapMarginQuote(wallet, {
            pair: "WETH/USDC",
            collateralAmount: "1",
        });

        const quoteCall = reads.find((read) => read.functionName === "quoteExactInput");
        expect(quoteCall?.address).toBe(ESWAP_ADDRESSES.router);
        expect(quoteCall?.args[1]).toBe(false); // WETH/USDC: USDC is currency1 -> zeroForOne=false
        expect(quoteCall?.args[2]).toBe(-1_000_000n);
        expect(quoteCall?.args[3]).toBe(5);

        const feeCall = reads.find((read) => read.functionName === "protocolFeeFor");
        expect(feeCall?.address).toBe(ESWAP_ADDRESSES.hook);

        expect(result).toContain("0.00216248 WETH");
        expect(result).toContain("10 bps of bought amount");
        expect(result).toContain("0.00% daily carry");
        expect(sends).toHaveLength(0);
    });

    it("uses zeroForOne=true for cbBTC/USDC because USDC is currency0", async () => {
        const { wallet, reads } = makeWallet({ quoteRaw: QUOTE_CBBTC_RAW });
        await eswapActionProvider().getEswapMarginQuote(wallet, {
            pair: "cbBTC/USDC",
            collateralAmount: "1",
        });
        const quoteCall = reads.find((read) => read.functionName === "quoteExactInput");
        expect(quoteCall?.args[1]).toBe(true);
        expect(PAIRS["cbBTC/USDC"].hookPoolKey.currency0).toBe(ESWAP_ADDRESSES.usdc);
    });

    it("surfaces hook fit failures and refuses off-Base networks", async () => {
        const { wallet } = makeWallet({ openFit: [false as const, "COLLATERAL_TOO_LOW"] });
        const provider = eswapActionProvider();
        expect(
            await provider.getEswapMarginQuote(wallet, { pair: "WETH/USDC", collateralAmount: "1" }),
        ).toContain("COLLATERAL_TOO_LOW");

        const { wallet: wrongChain } = makeWallet({ network: { protocolFamily: "evm", chainId: "84532" } });
        await expect(
            provider.getEswapMarginQuote(wrongChain, { pair: "WETH/USDC", collateralAmount: "1" }),
        ).rejects.toThrow(/Base mainnet/);
    });
});

describe("open_spot_margin", () => {
    it("approves, self-bonds the borrow leg, then sends swapMultiPool", async () => {
        const { wallet, reads, sends } = makeWallet();
        const result = await eswapActionProvider().openSpotMargin(wallet, {
            pair: "WETH/USDC",
            collateralAmount: "100",
            leverage: 5,
            slippageToleranceBps: 50,
        });

        expect(sends).toHaveLength(3);
        const [approve, escrow, open] = sends as [SendLog, SendLog, SendLog];
        expect(approve.to).toBe(ESWAP_ADDRESSES.usdc);
        expect(approve.data.slice(0, 10)).toBe(SEL_APPROVE);
        expect(escrow.to).toBe(ESWAP_ADDRESSES.router);
        expect(escrow.data.slice(0, 10)).toBe(SEL_DEPOSIT_ESCROW);
        expect(open.to).toBe(ESWAP_ADDRESSES.router);
        expect(open.data.slice(0, 10)).toBe(SEL_SWAP_MULTI_POOL);

        const quoteCall = reads.find((read) => read.functionName === "quoteExactInput");
        expect(quoteCall?.args[2]).toBe(-100_000_000n);
        expect(result).toContain(ESWAP_ADDRESSES.router);
        expect(result).toContain("10 bps of bought amount");
    });

    it("skips approve and escrow when allowance and escrow already cover the open", async () => {
        const { wallet, sends } = makeWallet({
            allowanceRaw: 1_000_000_000n,
            escrowRaw: 1_000_000_000n,
        });
        await eswapActionProvider().openSpotMargin(wallet, {
            pair: "WETH/USDC",
            collateralAmount: "100",
            leverage: 5,
            slippageToleranceBps: 50,
        });
        expect(sends).toHaveLength(1);
        expect((sends[0] as SendLog).data.slice(0, 10)).toBe(SEL_SWAP_MULTI_POOL);
    });

    it("fails closed on insufficient balance and invalid model arguments", async () => {
        const { wallet, sends } = makeWallet({ balanceRaw: 1_000_000n }); // 1 USDC < 500 needed
        await expect(
            eswapActionProvider().openSpotMargin(wallet, {
                pair: "WETH/USDC",
                collateralAmount: "100",
                leverage: 5,
                slippageToleranceBps: 50,
            }),
        ).rejects.toThrow(/requires 500 USDC/);
        expect(sends).toHaveLength(0);
        expect(OpenSpotMarginSchema.safeParse({ pair: "WETH/USDC", collateralAmount: "0" }).success).toBe(false);
        expect(
            OpenSpotMarginSchema.safeParse({
                pair: "WETH/USDC",
                collateralAmount: "1",
                leverage: 5,
                unexpected: true,
            }).success,
        ).toBe(false);
    });
});
