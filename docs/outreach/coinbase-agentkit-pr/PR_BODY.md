# PR title

`feat(action-providers): add Eswap spot-margin provider for Base`

# PR description

Adds a self-contained Coinbase AgentKit action provider for **Eswap**, a leveraged
swap venue on Uniswap v4 on **Base mainnet (chain ID 8453)**. Eswap offers 5x spot
margin with **0.00% daily borrow carry**; the only protocol charge is the hook's
flat fee tier, default **10 bps of the bought amount**.

The folder `typescript/agentkit/src/action-providers/eswap/` can be copied from
this PR pack as-is. It adds two agent actions:

- `get_eswap_margin_quote` — read-only router quote, live `protocolFeeFor(trader)`
  tier, hook open-fit check, and a 0%-carry comparison against a 12% APR benchmark.
- `open_spot_margin` — approve USDC, self-bond the borrow leg into
  `erc20BorrowEscrow`, and send `swapMultiPool` with a quote-derived slippage
  floor and 15-minute deadline.

Both actions fail closed outside Base mainnet. Supported pairs are `WETH/USDC`
and `cbBTC/USDC`.

## Base mainnet addresses used

| Contract | Address |
|---|---|
| Hook | `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` |
| Router | `0x5b226aE5158de86f1E616875dBab886870B9aAd9` |
| Adapter | `0xC622558e9145dbe0Bc37Db5311e70f3F9Fa8cc48` |
| Quoter | `0xb1228De759119088D9aCEf20b80dD4ED93Dd2ba5` |
| Keeper | `0xe755c37CFC66873f563128DC4aF1D5f27Aa90B2F` |
| PoolManager | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| USDC | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| WETH | `0x4200000000000000000000000000000000000006` |
| cbBTC | `0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf` |

## Tests

All tests are mocked in memory: no RPC provider, wallet, or network call is
created. Unexpected contract reads throw immediately.

```bash
pnpm install
pnpm --filter @coinbase/agentkit test -- eswapActionProvider
```

From this repository root, the drop-in pack can also be typechecked with:

```bash
pnpm exec tsc --noEmit --project typescript/agentkit/tsconfig.json
```
