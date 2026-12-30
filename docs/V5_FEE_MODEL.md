# V5 Fee Model and Revenue Levers

Status: implemented in the V5 fresh-deployment hook/router/vault contracts and
off-chain relay. Every on-chain lever defaults to a live, bounded value unless
noted; all setters are `onlyOwner` and hard-capped in code.

Design constraint (business model, not a fatwa): V5 has **no continuous or
fixed interest on principal**. Revenue is only profit-contingent (mudarabah /
musharakah), a `ujrah` for a real service, or an execution spread/service fee.
No lever charges a trader for the passage of time.

## Summary of levers

| # | Lever | Default | Cap | Charged to | Where |
|---|---|---|---|---|---|
| 1 | Vault mudarabah profit share | 1000 bps (10%) | 5000 bps | Realized solver-vault profit | `EswapSolverVault.attributeProfit` |
| 2 | Vault instant-withdraw `ujrah` | 10 bps (0.10%) | 500 bps | Immediate `withdraw`/`redeem` | `EswapSolverVault._withdraw` |
| 3 | Close profit share | 1000 bps (10% of net trader profit) | constant | Profitable voluntary closes | `EswapMarginHookLogic2._closeProfitShare` |
| 4 | Tiered open fee | base 10 bps at 2x | 100 bps | Position open | `Logic._tieredOpenFee` / `Logic2._tieredOpenFee` |
| 5 | Liquidation protocol cut | 1000 bps of reward (= 30 bps surplus) | constant | Liquidation surplus | `Logic2._settle` / `Logic3._settlePartial` |
| 6 | Settlement rail fee | 0 bps (off) | 100 bps of margin | Solver/filler | `EswapSettlement`, `EswapCoWSettlement`, `EswapUniswapXSettlement`, `EswapOneInchFusionSettlement` |
| 7 | Netting fee / rebate | 0 bps | 100 bps / rebate <= fee | Solver (fee), flow owners (rebate) | `scripts/lib/netting.ts`, relay env |
| 8 | Licensing | BUSL-1.1 boundary | - | Integrators | `docs/LICENSE_BOUNDARY.md` |

## 1. Solver vault: mudarabah profit share + `ujrah`

`EswapSolverVault` is an ERC-4626 credit vault. LPs are the `rabb-ul-mal`
(capital provider); the protocol treasury is the `mudarib` (manager).

- **Profit share (`profitShareBps`, default 1000, max 5000).** Realized
  solver-vault financing profit is recorded explicitly by an authorized
  reporter via `attributeProfit(positionId, profit)`. The router attributes
  principal repayment from observed settlement inflow (`attributeRepayment`,
  capped to owed principal) but **does not infer profit from a raw vault-wide
  balance delta** (unsafe: unrelated inflows/donations could misattribute or
  drain the mudarib share). Profit attribution must be bound to the actual
  settlement profit amount.
  - Requires `positionPrincipal[positionId] == 0` (`OutstandingReceivable`):
    principal must be fully attributed first so profit and receivable can never
    double-count.
  - Reporter-only (`onlyReporter`); the router is wired as a reporter in
    `PostDeployV5.s.sol` (repayment attribution). Profit attribution is an
    explicit reporter action.
  - Zero share (`0 bps`) keeps 100% in the vault. `totalProfitAttributed` and
    `totalProtocolProfitShare` are tracked for reporting.
  - Principal itself is face-value, 0% interest. A shortfall reduces NAV via
    `realizeShortfall`; the mudarib takes nothing on a loss.
- **Instant-withdraw `ujrah` (`instantWithdrawFeeBps`, default 10, max 500).**
  Charged only on immediate `withdraw`/`redeem` as payment for instant
  liquidity. The fee is deducted from the receiver's assets and transferred to
  `treasury`. FIFO queued redemptions (`requestRedeem` Ã¢â€ â€™
  `processWithdrawQueue`) are **exempt** (the LP waits for liquidity, no
  instant service is provided). `setInstantWithdrawFeeBps(0)` disables it.
- **Treasury (`treasury`).** Initialized to the vault factory/deployer owner;
  `setTreasury` rejects `address(0)`. `PostDeployV5` sets it to the timelock.
- Events: `ProfitAttributed(positionId, profit, lpShare, protocolShare)`,
  `InstantWithdrawFeePaid(owner, receiver, fee)`, `TreasurySet`,
  `ProfitShareBpsSet`, `InstantWithdrawFeeBpsSet`.

## 2. Close profit share

On a **voluntary** close (`liquidator == address(0)`) with positive trader
payout, `_settle` carves out 10% of the trader's realized **net profit**:

```
marginUsd    = positionCollateralUSD[positionId] / leverage   // basis recorded at open
payoutUsd    = priceFeed.getAmountInUsd(debtCurrency, traderPayout)
if payoutUsd <= marginUsd: fee = 0
feeUsd       = (payoutUsd - marginUsd) * CLOSE_PROFIT_SHARE_BPS / 10000   // 1000 bps
feeTokens    = feeUsd * traderPayout / payoutUsd
```

- **Losses pay nothing**; liquidations pay nothing (only the liquidation cut
  below applies).
- The fee is split with the financing solver using the existing
  `solverFeeShareBps` (default 5000, max 10000). With no solver (`address(0)`)
  or `solverFeeShareBps == 0`, 100% goes to the protocol.
- Solver cut is paid in the debt currency with the solver's principal. If
  `payableAmount` cannot cover it (shortfall close), the solver cut is folded
  into the protocol cut and the event reports `solverCut = 0`.
- Protocol cut is added to `protocolFees[debtCurrency]`, physically settled to
  the PoolManager and backed by an ERC-6909 claim minted to the hook
  (`_settleToManager` + `manager.mint`), identical to other protocol fees. It is
  withdrawable via `withdrawProtocolFee` and counted by `sweepableResidue`.
- **Never blocks a close**: missing price feed, missing/zero basis or leverage,
  or a reverting `getAmountInUsd` degrades the fee to zero.
- Event: `CloseProfitFeeTaken(positionId, debtCurrency, protocolCut, solverCut)`.

## 3. Tiered open fee

`_tieredOpenFee(trader, leverage)` scales the configured base fee linearly with
leverage above 2x and caps it at 100 bps:

```
mult    = max(leverage, 2)
feeBps  = min(baseBps * mult / 2, 100)
baseBps = addressProtocolFeeBps[trader] if set else reserveFactor
```

| Leverage | Fee (base 10 bps) |
|---|---|
| 1x / 2x | 10 bps |
| 3x | 15 bps |
| 5x | 25 bps |
| 10x | 50 bps |
| 20x | 100 bps |

- Rationale: higher leverage consumes more solver/vault financing capacity.
- Applied both in `EswapMarginHookLogic.registerMarginOpen` and in the
  direct beforeSwap/afterSwap open path (`Logic2.afterSwap`).
- `protocolFeeFor(trader)` is unchanged (returns the base fee) for backward
  compatibility; VIP/partner overrides (`setAddressProtocolFee`) still set the
  base and are scaled/capped by the same formula.
- The existing solver share of the open fee (`solverFeeShareBps`,
  `pendingSolverFee`) continues to be computed from the actual charged
  `protocolReserve`, so it scales with the tiered fee.

## 4. Liquidation reward routing

The 300 bps LIQUIDATION_REWARD_BPS of post-solver liquidation surplus is
routed 100% to the insurance fund:

- **100% of the liquidation reward** (300 bps of surplus) goes to
  insuranceFund[debtCurrency] (settled to the PoolManager, ERC-6909 claim
  minted to the hook, PM-claim backed).
- Applied in both full liquidation (Logic2._settle) and partial liquidation
  (Logic3._settlePartial).

## 5. Settlement-rail service fee

Four settlement rails (direct `EswapSettlement` / ERC-7683, CoW, UniswapX,
1inch Fusion) each expose:

- `protocolFeeBps` (default **0**, cap 100 bps = 1% of margin) via
  `setProtocolFeeBps`.
- `feeRecipient` (default deployer/owner) via `setFeeRecipient` (rejects zero).

Fee = `margin * protocolFeeBps / 10000`, charged to the **solver/filler** in
the token that funded the margin, and transferred directly to `feeRecipient`:

| Rail | Charged in | Path |
|---|---|---|
| `EswapSettlement` | input token (ERC20: `safeTransferFrom(filler Ã¢â€ â€™ feeRecipient)`; native: requires `msg.value == notional + railFee`, forwards `railFee` to recipient, reverts `FeeTransferFailed` on failure) | `fill` |
| `EswapCoWSettlement` | order `sellToken` | `_fillOrder` |
| `EswapUniswapXSettlement` | `p.marginToken` | `fill` |
| `EswapOneInchFusionSettlement` | `p.marginToken` | `fill` |

Errors: `FeeTooHigh`, `ZeroAddress`; events `ProtocolFeeBpsSet`,
`FeeRecipientSet`, `RailFeeCharged`. All four rails are `Ownable`; the default
of 0 keeps existing fills byte-for-byte free until the owner opts in.

## 6. Off-chain netting fee / rebate

Netting (`scripts/lib/netting.ts`) is an execution optimization: opposing
signed intents are batched so the solver hedges only residual skew. The relay
may charge a fee on **matched volume**:

- `nettingFeeBps` (default 0, integer 0..100) and `nettingRebateBps`
  (default 0, integer 0..100, must be `<= nettingFeeBps`).
- Per-batch: `feeAmount = matched * feeBps / 10000`,
  `rebateAmount = matched * rebateBps / 10000`.
- Rebates are returned to the two flow sources (order owners), split evenly
  across the two matched legs (remainder to the second leg), aggregated and
  lowercased per owner in `rebates`.
- `fees` aggregate: `feeBps`, `rebateBps`, `matchedVolume`, `grossFees`,
  `rebates`, `netRevenue = grossFees - rebates`.
- Relay env: `RELAY_NETTING_FEE_BPS` (default 0) and
  `RELAY_NETTING_REBATE_BPS` (default 0); `/intents/netted` returns batch-level
  `feeAmount`/`rebateAmount`, aggregate `fees`, and `rebates`.
- No hook/router change: the fee/rebate is an off-chain coordination artifact
  between solver and flow sources.

## 7. Licensing boundary

Core protocol contracts `EswapMarginHook.sol`, `EswapRouter.sol` and
`EswapMarginLib.sol` are BUSL-1.1 (change date 2030-11-17); the rest of the
repository is MIT. See `docs/LICENSE_BOUNDARY.md`. Commercial integrators that
want a production license before the change date contact the maintainers.

## 8. Wiring and configuration

`scripts/v4/PostDeployV5.s.sol` performs the on-chain wiring as the deployer
(hook/vault owner):

- `vault.setBorrower(router, true)` and `vault.setReporter(router, true)` (the
  router attributes both principal repayment and realized profit).
- `vault.setReporter(reporter, true)` if `V5_VAULT_REPORTER != deployer`.
- `vault.setTreasury(timelock)`,
  `vault.setProfitShareBps(V5_VAULT_PROFIT_SHARE_BPS, default 1000)`,
  `vault.setInstantWithdrawFeeBps(V5_VAULT_INSTANT_WITHDRAW_FEE_BPS, default 10)`.
- `hook.setSolverFeeShareBps(V5_HOOK_SOLVER_FEE_SHARE_BPS, default 5000)`.
- Rail fees start at 0; enable per rail after launch with
  `setProtocolFeeBps` + `setFeeRecipient`.

Ordering note: `setTreasury`/profit setters are owner calls and must run
before ownership is handed to the timelock (the timelock address itself is the
treasury).

## 9. Test coverage

- `src/v4/test/EswapV5FeeModelTest.t.sol` - tiered fee across 2/3/5/10/20x,
  100 bps cap + VIP base, close profit fee + solver/protocol split + event +
  PM claim, losing close pays zero, no-solver route pays all to protocol,
  liquidation takes no close profit fee.
- `v5test/EswapV5SolverVault.t.sol` - defaults, setter caps/ownership,
  `attributeProfit` principal guard, mudarabah split and NAV growth, zero-share
  pass-through, instant withdraw/redeem `ujrah`, zero-fee skip, queued
  redemption exemption, 500 bps cap.
- `src/v4/test/EswapV5Invariants.t.sol` - `SolverVaultHandler.attributeProfit`
  (8-action selector set) so mudarabah accounting is fuzzed for NAV/claim
  invariants.
- `src/v4/test/EswapSettlementTest.t.sol`,
  `src/v4/test/EswapCoWSettlementTest.t.sol` - rail fee setters/caps/events,
  default-zero, fee forwarded in input/sell token.
- `scripts/test/netting.check.ts` checks 11-12 - fee/rebate accounting,
  both-owner rebate split, default-off, invalid config rejection.
- Existing E2E/logic/liquidation/insurance suites updated for the tiered open
  fee and 100% liquidation reward routed to insurance.
