/**
 * Public entrypoint for the Eswap AgentKit action provider.
 *
 * ```ts
 * import { eswapActionProvider } from "./action-providers/eswap";
 *
 * const agentkit = new AgentKit({
 *   actionProviders: [eswapActionProvider()],
 * });
 * ```
 */
export { EswapActionProvider, eswapActionProvider, EswapProviderError } from "./eswapActionProvider.js";
export {
    EswapPairSchema,
    GetEswapQuoteSchema,
    OpenSpotMarginSchema,
    type EswapPair,
    type GetEswapQuoteArgs,
    type OpenSpotMarginArgs,
} from "./schemas.js";
export {
    ESWAP_ADDRESSES,
    ESWAP_CHAIN_ID,
    ESWAP_NETWORK_ID,
    PAIRS,
} from "./eswapActionProvider.js";
