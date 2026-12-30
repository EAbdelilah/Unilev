/**
 * Off-chain intent netting for the Eswap solver relay (Base 8453).
 * ================================================================
 *
 * The hook is untouched: this module is an EXECUTION OPTIMISATION for solvers.
 * It groups opposing signed intents (A->B and B->A on the same pair) into
 * batches so a solver's inventory / hedge requirement is the RESIDUAL SKEW,
 * not the gross flow. Every leg is still a normal signed CoW-style order that
 * settles on chain individually; the batch envelope is an off-chain
 * coordination artifact (EIP-712 digest) and is NOT accepted on chain.
 *
 * Residual skew still needs a home: the caller must route it to the solver's
 * wallet or `erc20BorrowEscrow`, and `maxResidualBps` flags batches whose skew
 * exceeds the configured appetite so they fall back instead of being
 * silently treated as netted.
 *
 * This is not a riba-free ruling: netting changes who carries inventory risk
 * during a batch, not the interest character of the fill. Any Shariah claim
 * must be reviewed separately.
 */

import { hashTypedData, type Hex } from "viem";

export interface RelayIntent {
    /** On-chain order UID hash (bytes32 hex). */
    id: Hex | string;
    owner: string;
    sellToken: string;
    buyToken: string;
    /** Raw sell amount in sell-token units. */
    sellAmount: bigint;
    leverage: number;
    /** Unix expiry, seconds. */
    expiresAt: number;
}

export interface NetBatch {
    /** Lower-cased token pair, tokenA < tokenB. */
    pair: { tokenA: string; tokenB: string };
    /** Intent selling tokenA and intent selling tokenB (matched against each other). */
    legA: RelayIntent;
    legB: RelayIntent;
    matchedAmount: bigint;
    /** Relay service fee on the matched volume (matched-amount units). */
    feeAmount: bigint;
    /** Rebate returned to flow sources on the matched volume. */
    rebateAmount: bigint;
    /** Batching window start (ms) the batch belongs to. */
    windowStart: number;
    /** EIP-712 digest of the off-chain batch envelope. */
    digest: Hex;
}

export interface FeeAccounting {
    feeBps: number;
    rebateBps: number;
    matchedVolume: bigint;
    grossFees: bigint;
    rebates: bigint;
    /** grossFees - rebates (relay net revenue). */
    netRevenue: bigint;
}

export interface FlowRebate {
    owner: string;
    amount: bigint;
}

export interface ResidualSkew {
    pair: string;
    /** Side with leftover flow ("A" sells tokenA, "B" sells tokenB). */
    side: "A" | "B";
    amount: bigint;
    exceedsCap: boolean;
    /** Where unnetted flow must go. */
    fallback: "erc20BorrowEscrow";
}

export interface NetResult {
    batches: NetBatch[];
    residuals: ResidualSkew[];
    /** Intents that had no opposing leg in this window. */
    unmatched: RelayIntent[];
    /** Aggregate relay fee/rebate accounting over the matched batches. */
    fees: FeeAccounting;
    /** Rebates owed to flow sources (order owners), split per batch leg. */
    rebates: FlowRebate[];
}

export interface NetOptions {
    chainId: number;
    relayAddress: string;
    nowSec?: number;
    /** Batching window in ms; the relay uses 1-3s. */
    windowMs?: number;
    /** Residual skew appetite, bps of matched flow. Default 2000 (20%). */
    maxResidualBps?: number;
    /** Relay fee charged to solvers on matched volume, bps. Default 0. */
    nettingFeeBps?: number;
    /** Rebate returned to flow sources, bps of matched volume. Default 0. */
    nettingRebateBps?: number;
}

const BPS = 10_000n;
export const MIN_WINDOW_MS = 1_000;
export const MAX_WINDOW_MS = 3_000;
export const MAX_NETTING_FEE_BPS = 100;
export const MAX_NETTING_REBATE_BPS = 100;

export function normalizeAddress(a: string): string {
    return a.toLowerCase();
}

export function pairKey(a: string, b: string): string {
    const x = normalizeAddress(a);
    const y = normalizeAddress(b);
    return x < y ? `${x}:${y}` : `${y}:${x}`;
}

/** Start of the batching window containing `nowMs`. */
export function windowStartMs(nowMs: number, windowMs: number): number {
    if (windowMs < MIN_WINDOW_MS || windowMs > MAX_WINDOW_MS) {
        throw new Error(`windowMs must be ${MIN_WINDOW_MS}-${MAX_WINDOW_MS}`);
    }
    return Math.floor(nowMs / windowMs) * windowMs;
}

export const netBatchDomain = (chainId: number, verifyingContract: string) =>
    ({
        name: "EswapIntentRelay",
        version: "1",
        chainId,
        verifyingContract: verifyingContract as Hex,
    }) as const;

export const NET_BATCH_TYPES = {
    NetBatch: [
        { name: "legA", type: "bytes32" },
        { name: "legB", type: "bytes32" },
        { name: "matchedAmount", type: "uint256" },
        { name: "windowStart", type: "uint256" },
    ],
} as const;

export function batchDigest(
    chainId: number,
    relayAddress: string,
    legA: string,
    legB: string,
    matchedAmount: bigint,
    windowStart: number
): Hex {
    return hashTypedData({
        domain: netBatchDomain(chainId, relayAddress),
        types: NET_BATCH_TYPES,
        primaryType: "NetBatch",
        message: {
            legA: legA as Hex,
            legB: legB as Hex,
            matchedAmount,
            windowStart: BigInt(windowStart),
        },
    });
}

/**
 * Matches opposing intents on the same pair.
 *
 * Determinism: intents are matched by expiry (soonest first), then by id, so
 * two relays running the same window produce the same batches.
 */
export function netIntents(intents: RelayIntent[], opts: NetOptions): NetResult {
    const nowSec = opts.nowSec ?? Math.floor(Date.now() / 1000);
    const windowStart = windowStartMs(Date.now(), opts.windowMs ?? 1_500);
    const maxResidualBps = BigInt(opts.maxResidualBps ?? 2_000);
    const feeBps = opts.nettingFeeBps ?? 0;
    const rebateBps = opts.nettingRebateBps ?? 0;
    if (!Number.isInteger(feeBps) || feeBps < 0 || feeBps > MAX_NETTING_FEE_BPS) {
        throw new Error(`nettingFeeBps must be an integer 0-${MAX_NETTING_FEE_BPS}`);
    }
    if (!Number.isInteger(rebateBps) || rebateBps < 0 || rebateBps > MAX_NETTING_REBATE_BPS) {
        throw new Error(`nettingRebateBps must be an integer 0-${MAX_NETTING_REBATE_BPS}`);
    }
    if (rebateBps > feeBps) {
        throw new Error("nettingRebateBps cannot exceed nettingFeeBps");
    }
    const feeBpsBig = BigInt(feeBps);
    const rebateBpsBig = BigInt(rebateBps);

    const live = intents.filter((i) => i.expiresAt > nowSec && i.sellAmount > 0n);

    const groups = new Map<string, RelayIntent[]>();
    for (const intent of live) {
        const k = pairKey(intent.sellToken, intent.buyToken);
        const list = groups.get(k) ?? [];
        list.push(intent);
        groups.set(k, list);
    }

    const batches: NetBatch[] = [];
    const residuals: ResidualSkew[] = [];
    const unmatched: RelayIntent[] = [];
    let matchedVolume = 0n;
    let grossFees = 0n;
    let totalRebates = 0n;
    const rebateByOwner = new Map<string, bigint>();

    for (const [pair, group] of [...groups.entries()].sort(([a], [b]) => (a < b ? -1 : 1))) {
        const [tokenA, tokenB] = pair.split(":");
        const sideA = group
            .filter((i) => normalizeAddress(i.sellToken) === tokenA)
            .sort((x, y) => x.expiresAt - y.expiresAt || (String(x.id) < String(y.id) ? -1 : 1));
        const sideB = group
            .filter((i) => normalizeAddress(i.sellToken) === tokenB)
            .sort((x, y) => x.expiresAt - y.expiresAt || (String(x.id) < String(y.id) ? -1 : 1));

        if (sideA.length === 0 || sideB.length === 0) {
            unmatched.push(...group);
            continue;
        }

        let ai = 0;
        let bi = 0;
        let remA = sideA[0]!.sellAmount;
        let remB = sideB[0]!.sellAmount;
        let matchedTotal = 0n;
        while (ai < sideA.length && bi < sideB.length) {
            const matched = remA < remB ? remA : remB;
            if (matched > 0n) {
                matchedTotal += matched;
                matchedVolume += matched;
                const feeAmount = (matched * feeBpsBig) / BPS;
                const rebateAmount = (matched * rebateBpsBig) / BPS;
                grossFees += feeAmount;
                if (rebateAmount > 0n) {
                    totalRebates += rebateAmount;
                    // Rebate flows back to the two flow sources (order owners),
                    // evenly split between the two matched legs.
                    const half = rebateAmount / 2n;
                    const ownerA = normalizeAddress(sideA[ai]!.owner);
                    const ownerB = normalizeAddress(sideB[bi]!.owner);
                    rebateByOwner.set(ownerA, (rebateByOwner.get(ownerA) ?? 0n) + half);
                    rebateByOwner.set(ownerB, (rebateByOwner.get(ownerB) ?? 0n) + (rebateAmount - half));
                }
                batches.push({
                    pair: { tokenA, tokenB },
                    legA: sideA[ai]!,
                    legB: sideB[bi]!,
                    matchedAmount: matched,
                    feeAmount,
                    rebateAmount,
                    windowStart,
                    digest: batchDigest(
                        opts.chainId,
                        opts.relayAddress,
                        String(sideA[ai]!.id),
                        String(sideB[bi]!.id),
                        matched,
                        windowStart
                    ),
                });
            }
            remA -= matched;
            remB -= matched;
            if (remA === 0n) {
                ai++;
                if (ai < sideA.length) remA = sideA[ai]!.sellAmount;
            }
            if (remB === 0n) {
                bi++;
                if (bi < sideB.length) remB = sideB[bi]!.sellAmount;
            }
        }

        // Remaining of the currently matched leg plus every untouched leg after it.
        let residualA = ai < sideA.length ? remA : 0n;
        for (let i = ai + 1; i < sideA.length; i++) residualA += sideA[i]!.sellAmount;
        let residualB = bi < sideB.length ? remB : 0n;
        for (let i = bi + 1; i < sideB.length; i++) residualB += sideB[i]!.sellAmount;
        const cap = (matchedTotal * maxResidualBps) / BPS;
        if (residualA > 0n) {
            residuals.push({
                pair,
                side: "A",
                amount: residualA,
                exceedsCap: residualA > cap,
                fallback: "erc20BorrowEscrow",
            });
        }
        if (residualB > 0n) {
            residuals.push({
                pair,
                side: "B",
                amount: residualB,
                exceedsCap: residualB > cap,
                fallback: "erc20BorrowEscrow",
            });
        }
    }

    const rebates: FlowRebate[] = [...rebateByOwner.entries()]
        .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
        .map(([owner, amount]) => ({ owner, amount }));

    return {
        batches,
        residuals,
        unmatched,
        fees: {
            feeBps,
            rebateBps,
            matchedVolume,
            grossFees,
            rebates: totalRebates,
            netRevenue: grossFees - totalRebates,
        },
        rebates,
    };
}
