# Eswap Margin Hook — 5x leverage solver for Base mainnet

**Network:** Base mainnet, chainId `8453`
**Status:** live contracts; this is a solver-listing proposal, not an announced partnership.

Eswap is a Uniswap v4 margin layer that opens a fixed **5x** long with **0.00%
borrow interest**. A trader posts margin `M`; a solver bonds the `4 × M` borrow
leg into router escrow; the physical fill executes in the deep no-hook
`500/10` pool; the hook registers the position and the solver debt. There is no
money-market position and no protocol balance-sheet capital for the borrow leg.

## Live rail addresses

| Role | Address |
| --- | --- |
| `EswapMarginHook` | `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` |
| `EswapRouter` | `0x5b226aE5158de86f1E616875dBab886870B9aAd9` |
| Uniswap v4 `PoolManager` | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| ERC-7683 settlement (`NEXT_PUBLIC_V4_SETTLEMENT_ADDRESS` in the live dashboard) | `0x6F347acB3bD901731e192d482b7a40c50f30FCa1` |
| CoW settlement rail | `0x7341859C0D7e039118b3f85F341583EBCDB8c960` |

Both settlement addresses are intentionally listed: the CoW rail is the
CoW-specific settlement contract; the `0x6F347…` address is the ERC-7683 /
UniswapX settlement currently configured in the public dashboard. Do not
substitute the retired deployment.

## Fee structure

- **10 bps protocol fee at open**, charged on the bought leg. For a USDC-margin
  long this is roughly 10 bps of the leveraged notional, not 10 bps of the
  collateral alone — please quote it that way when comparing venues.
- **5 bps** Uniswap v4 standard fill pool fee on the physical leg.
- **0** flash/borrow premium; borrow carry is `0.00%` by construction.
- Round-trip cost floor is about **30 bps** (open + close), before slippage.

## JIT escrow bonding mechanic

1. Solver calls `EswapRouter.depositBorrowEscrow(token, amount)` to bond `4M`, or
   is governance-registered / already fully capitalised in escrow.
2. `swapMultiPool(params)` flash-expands the margin inside one
   `PoolManager.unlock`; the router pulls `M` from the trader and `4M` from the
   solver, then executes the fill.
3. On close, rebalance, or liquidation, unwind proceeds repay the solver's
   **senior principal first**. The recorded `positionSolver` receives **100%**
   of realized rehypothecation LP yield. Residual value goes to the trader.
4. "Senior" is a waterfall position, not a guarantee. If unwind proceeds are
   insufficient, the solver can take a loss. Solvers must underwrite slippage
   and market risk themselves.

## Interested?

Open-source, MIT-licensed integration material, ABI mirror, calldata helpers, and
a Base fork test are available at:
https://github.com/EAbdelilah/eswap-public-integrations

Happy to answer integration questions or walk through a fork simulation.
