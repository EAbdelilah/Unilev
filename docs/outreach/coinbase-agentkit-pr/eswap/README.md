# Eswap AgentKit action provider

Drop-in provider for Coinbase AgentKit, targeting:

```
typescript/agentkit/src/action-providers/eswap/
```

## What it does

| Action | Mode | Description |
|---|---|---|
| `get_eswap_margin_quote` | read-only | Router quote for a 5x LONG, live hook fee tier, hook open-fit result, and 0%-carry comparison. |
| `open_spot_margin` | write | Approve USDC if needed, self-bond the 4x borrow leg in `erc20BorrowEscrow`, then send `swapMultiPool` with a quote-derived slippage floor and 15-minute deadline. |

Supported pairs: `WETH/USDC` and `cbBTC/USDC`. Actions are registered only on
Base mainnet (chain ID `8453`).

## Registration

```ts
import { AgentKit } from "@coinbase/agentkit";
import { eswapActionProvider } from "./action-providers/eswap";

const agentkit = new AgentKit({
  actionProviders: [eswapActionProvider()],
});
```

## Canonical Base deployment

| Role | Address |
|---|---|
| Hook | `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` |
| Router | `0x5b226aE5158de86f1E616875dBab886870B9aAd9` |
| Adapter | `0xC622558e9145dbe0Bc37Db5311e70f3F9Fa8cc48` |
| Quoter | `0xb1228De759119088D9aCEf20b80dD4ED93Dd2ba5` |
| Keeper | `0xe755c37CFC66873f563128DC4aF1D5f27Aa90B2F` |
| PoolManager | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |

Tokens: USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` (6 decimals), WETH
`0x4200000000000000000000000000000000000006` (18 decimals), cbBTC
`0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf` (8 decimals).

## Fee and risk notes

- The hook computes `protocolFee = boughtAmount × protocolFeeFor(trader) / 10000`.
  The default tier is `10` bps; the provider reads the live tier and falls back
  to 10 bps only if that read is unavailable.
- Eswap charges **0.00% daily borrow carry**. The provider's 12% APR figure is an
  illustrative benchmark, not an Eswap fee.
- Opening 5x requires `collateral × 5` USDC in the wallet: the margin plus the
  self-bonded borrow leg. That leg is escrowed in the router and refundable when
  unused.
- Accountant pool keys use fee `3000`, tick spacing `60`, and the Eswap hook.
  Deep-fill keys use fee `500`, tick spacing `10`, and no hook.

## Tests

```bash
pnpm --filter @coinbase/agentkit test -- eswapActionProvider
```

`eswapActionProvider.test.ts` uses an in-memory `EvmWalletProvider` stub. It
asserts selectors, canonical addresses, USDC decimal handling, slippage floors,
network gating, and fail-closed behavior. There are no live network calls.
