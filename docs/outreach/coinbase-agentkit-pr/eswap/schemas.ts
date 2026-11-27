/**
 * Strict Zod schemas for the Eswap AgentKit actions.
 *
 * The schemas are passed to `@CreateAction`, so model-produced arguments are
 * validated at the tool boundary before any wallet or RPC call happens.
 */
import { z } from "zod";

export const EswapPairSchema = z.enum(["WETH/USDC", "cbBTC/USDC"]);
export type EswapPair = z.infer<typeof EswapPairSchema>;

const collateralAmountSchema = z
    .string()
    .trim()
    .min(1)
    .regex(/^\d+(\.\d+)?$/, "collateralAmount must be a positive decimal string, e.g. '100.5'")
    .refine((value) => {
        const [, fraction = ""] = value.split(".");
        return fraction.length <= 6;
    }, "collateralAmount is finer than USDC's 6 decimals")
    .refine((value) => Number(value) > 0, "collateralAmount must be greater than zero")
    .describe("USDC margin to commit as a human-readable decimal string, e.g. '100.5'");

const leverageSchema = z
    .literal(5)
    .default(5)
    .describe("Leverage multiplier (Eswap's fixed 5x spot-margin mode)");

/**
 * Arguments for `open_spot_margin`. Unknown keys are rejected so a model cannot
 * smuggle in unused fields that look like protocol parameters.
 */
export const OpenSpotMarginSchema = z
    .object({
        pair: EswapPairSchema,
        collateralAmount: collateralAmountSchema,
        leverage: leverageSchema,
        slippageToleranceBps: z
            .number()
            .int()
            .min(0)
            .max(3000)
            .default(50)
            .describe("Slippage tolerance in basis points (default 50 = 0.5%)"),
    })
    .strict();
export type OpenSpotMarginArgs = z.infer<typeof OpenSpotMarginSchema>;

/** Arguments for the read-only `get_eswap_margin_quote` action. */
export const GetEswapQuoteSchema = z
    .object({
        pair: EswapPairSchema,
        collateralAmount: collateralAmountSchema,
    })
    .strict();
export type GetEswapQuoteArgs = z.infer<typeof GetEswapQuoteSchema>;
