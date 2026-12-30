# V5 Audit Brief and Threat Model

- Candidate commit: `899044c` (tag `v5-audit-candidate`, branch `v5/phase1-baseline`)
- Compiler: solc 0.8.27, via-ir, optimizer runs 1 (deploy profile), Cancun
- Chain: Base (Uniswap V4 PoolManager `0x000000000004444c5dc75cB358380D2e3dE08A90`)

## Scope

| Contract | Role |
|---|---|
| `src/v4/EswapMarginHook.sol` | registered V4 hook: storage, compat views, fallback router |
| `src/v4/EswapMarginHookLogic.sol` | delegatecall logic 1: open/register, owner setters |
| `src/v4/EswapMarginHookLogic2.sol` | delegatecall logic 2: close, liquidation, settlement |
| `src/v4/EswapMarginHookLogic3.sol` | delegatecall logic 3: partial liquidation |
| `src/v4/EswapMarginHookLogicStorage.sol` | shared storage layout (must mirror the hook) |
| `src/v4/EswapRouter.sol` | PoolManager unlock flows, margin/borrow funding, intent relay, vault settlement |
| `src/v4/EswapRouterExt.sol` | trigger orders, JIT spot, ERC-7683, atomic margin, intent validation, vault module |
| `src/v4/EswapSettlement.sol` | solver order settlement and pro-rata filler repayment |
| `src/v4/EswapSolverVault.sol` | ERC-4626 solver credit vault |
| `src/v4/EswapSolverVaultFactory.sol` | one vault per debt asset |
| `src/v4/EswapPositionNFT.sol` | ERC-721 position ownership |
| `src/v4/EswapLiquidationKeeper.sol` | keeper/automation |
| `src/v4/EswapMarginLib.sol` | pricing/liquidation math helpers |
| `scripts/v4/DeployV5Base.s.sol` | deployment script |
| `scripts/v4/WindDownV4.s.sol` | legacy V4 open-pause script |

### Out of scope
- Uniswap `v4-core` math (assumed correct; only integration use is in scope).
- Legacy V3 contracts (`src/Positions.sol`, `src/LiquidityPool*.sol`, `src/Market.sol`, `src/PriceFeedL1.sol`) - untouched except where the V5 hook mirrors them.
- Price feed off-chain sources; dashboard; node/keeper infrastructure.
- Deployment keys and operational procedures (covered separately).

## Delta against the audited V4 baseline

The V4 baseline is the merge-base with `main` (`c22966a`). Regenerate the production delta with:

```
git diff c22966a..HEAD -- src/v4 ':!src/v4/test'
```

Summary (production only): 23 files changed, +2434 / -1745. Key structural changes:
- positions are `uint256 positionId`-keyed with an `EswapPositionNFT`, not `(PoolId, trader)`;
- rehypothecation removed (`deployCollateral` is a no-op, no LP band); collateral stays in the hook;
- solver debt is per position and the protocol-fee share is split with the financing solver;
- `positionEpoch` is monotonic; settlement and trigger orders bind to it;
- `EswapFlashVault` folded into `EswapSolverVault`;
- router split extended: intent validation moved to `EswapRouterExt`.

### Post-candidate delta: fee model and gas round (uncommitted)

After `v5-audit-candidate`, the working tree adds the revenue levers described
in `docs/V5_FEE_MODEL.md`:

- Vault mudarabah profit share (`profitShareBps`, 10% to treasury) via
  reporter-only `attributeProfit` (requires fully-repaid principal), plus
  instant-withdraw `ujrah` (`instantWithdrawFeeBps`, 0.10%, queued redemptions
  exempt). Router attributes principal repayment (capped to owed) from observed
  settlement inflow; profit is explicit reporter input, not inferred from a raw
  vault-wide balance delta.
- Voluntary-close profit share (10% of trader net profit, solver/protocol split
  via `solverFeeShareBps`; protocol cut claim-backed); degrades to zero, never
  blocks close.
- Leverage-tiered open fee (base * max(leverage,2)/2, capped 100 bps).
- Liquidation reward split 90/10 insurance/protocol in full and partial
  liquidation (30 bps of surplus to `protocolFees`).
- Optional rail service fee on `EswapSettlement`, `EswapCoWSettlement`,
  `EswapUniswapXSettlement`, `EswapOneInchFusionSettlement` (default 0, cap 100
  bps of margin, charged to solver/filler, owner-only setters). CoW settlement
  is now `Ownable`.
- Gas/storage round: removed `pendingSolverFeeCurrencyId` and
  `positionEpochById`/`positionEpochCounter` (epoch = active `positionId`),
  merged cached oracle price/timestamp into one `cachedOracleMark` slot, skip
  `positionPoolKeys` write when a standard execution pool exists. Hook and
  `EswapMarginHookLogicStorage` mirror the removals.
- Off-chain relay netting fee/rebate fields (`scripts/lib/netting.ts`,
  `scripts/server/intentRelay.ts`); no contract change.

## Trust model

| Actor | Trust |
|---|---|
| Owner / timelock | TRUSTED for configuration (router, treasury, fees, caps, pause). Cannot move trader collateral or bypass solver repayment. |
| Router | TRUSTED to fund/settle borrow and margin legs and to call the hook (onlyRouter). |
| RouterExt | TRUSTED by the router for intent validation and trigger execution (onlyRouterExt/one-shot). |
| Solver | SEMI-TRUSTED: can only be repaid for a recorded debt; wallet/escrow can only be drawn with its consent (escrow, registration, or signed intent). |
| Trader | Can only touch its own positions; payout floors are enforced on-chain. |
| Liquidator/keeper | Permissionless; liquidation validates health and enforces unwind floors. |
| V4 PoolManager | TRUSTED (Uniswap core). |
| Solver vault | TRUSTED only for its own credit; the router records/attributes receivables. |
| Price feed | TRUSTED for prices, but staleness/circuit-breaker paths must stay live. |

## Assets at risk
1. Trader margin/collateral held by the hook.
2. Solver principal owed per position.
3. Insurance fund and protocol fees (ERC-6909 claims held by the hook).
4. Solver-vault LP assets.
5. Settlement's parked repayment receipts.

## Key invariants

| # | Invariant | Enforced by | Coverage |
|---|---|---|---|
| 1 | Solver principal is repaid before any trader payout | `_settle`/`_settlePartial` ordering, `totalPayout` clamp | unit tests, settlement PoCs |
| 2 | No rehypothecation: collateral never leaves the hook's accounting | `deployCollateral` no-op, `Position.liquidity == 0` | V5 unit tests (band assertions flipped) |
| 3 | A position epoch (the monotonic, never-reused active `positionId`) is never reused; closed positions are cleared | `nextPositionId` monotonic write, delete on close | `EswapV5EpochInvariants` |
| 4 | Vault NAV == cash + outstanding principal receivables | `totalAssets` definition, borrow/repay/attribute/shortfall | `EswapV5VaultInvariants` |
| 5 | A borrower can never withdraw or lend the reserve | `availableToBorrow`/`_withdraw` reserve checks | `EswapV5VaultInvariants` |
| 6 | Insurance fund is claim-backed (`insuranceFund <= ERC-6909 claims held`) | `_settle` burn+take, `_creditStrandedYield`, `seedInsuranceFund` | unit tests |
| 7 | `totalCollateral` == sum of trader claim balances | open/close/partial clear accounting | unit tests |
| 8 | Only the trader (or the owner in the legacy compat flow) can close; only the router/hook logic can settle | router/hook auth gates | access tests |
| 9 | Emergency pause blocks opens only; close/liquidation stay live | `_checkEmergencyPause` only on open paths | `EswapEmergencyPauseTest`, fork wind-down proof |
| 10 | One trigger order execution per (trader, pool, nonce) | `executedTriggerOrders` keyed by hash | trigger tests |
| 11 | A `LendingIntent` can be filled at most once | `filledIntents` on the ext | intent tests |
| 12 | Position owner is the trader recorded at open | `ownerOfPosition`, NFT mint | position tests |
| 13 | The hook can never pay out more than it holds for a currency | `payableAmount` clamp, non-reverting `_payOrCredit` | settlement tests |
| 14 | Fee/tax ordering never strands a close or lets a fee exceed the payer's payout | `_closeProfitShare` zero-fallback + `payableAmount` clamps; fee computed on net profit only | `EswapV5FeeModelTest` |
| 15 | Every protocol fee cut is backed by an ERC-6909 claim | `_settleToManager` + `manager.mint` for close profit and liquidation cuts | `EswapV5FeeModelTest`, `sweepableResidue` tests |
| 16 | Vault profit attribution cannot double-count profit as receivable; mudarabah split conserves assets | `attributeProfit` requires `positionPrincipal == 0`; `protocolShare + lpShare == profit` | `EswapV5SolverVault.t.sol`, `EswapV5Invariants` |
| 17 | Rail fees never exceed the owner cap and default off; fee is forwarded in the same token as the margin | `FeeTooHigh` cap 100, default 0, direct transfer to `feeRecipient` | settlement tests |

## Threat model (attack classes)

1. **Oracle manipulation / outage** - flash-manipulated spot, stale Chainlink, sequencer downtime. Mitigations: TWAP circuit breaker, cached marks, unwind oracle floor, never-reverting settlement. To review: cached-mark staleness windows and floor math.
2. **Reentrancy** - hook settlement calls out to tokens/solvers; the router unlocks. To review: transient reentrancy guard coverage, `_payOrCredit` and vault attribution callbacks.
3. **Signature attacks** - intent/trigger replay, ECDSA malleability, ERC-1271, EIP-7702 delegated EOAs, cross-chain domain reuse. To review: domain separator, nonce/epoch binding, check ordering.
4. **Solver griefing / theft** - third-party draws on a solver wallet, escrow double spend, solver debt orphaning on reopen. To review: consent gate, per-position solver ledger.
5. **Liquidation economics** - bad debt manufacturing, partial-liquidation drip, survivor-health gate, unwind floor sandwich, insurance shortfall.
6. **Vault accounting** - NAV double count, share inflation, withdrawal queue liveness, shortfall reporting, borrower misuse.
7. **Storage/upgrade hazards** - the hook and logic contracts share one layout by mirroring; any mismatch is critical. To review: `EswapMarginHookLogicStorage` vs `EswapMarginHook` declarations, appended slots.
8. **EIP-170 module split** - a selector routed through the fallback to the wrong logic, or an owner-only function exposed by the fallback allowlist.
9. **Settlement accounting** - pro-rata receipts, skipped orders, epoch races, stranded principal.
10. **Native ETH handling** - msg.value accounting, refunds, ERC-6909 native claims. Rail fee on native `EswapSettlement.fill` requires `msg.value == notional + railFee` and forwards the fee via a raw call (`FeeTransferFailed` on failure). To review: recipient reentrancy/gas griefing and exact-value checks.
10b. **Fee accounting** - close-profit conversion (USD profit -> debt-token fee) uses the oracle; stale/reverting oracle degrades fee to 0; solver-cut overflow folds into the protocol cut; tiered open fee for 1x/2x and the 100 bps cap; vault `attributeProfit` is reporter-trusted and assumes tokens already sit in the vault (a malicious reporter could burn NAV via `realizeShortfall`, same existing trust assumption as reporter role).
11. **Denial of service** - reverting recipients (mitigated by credit-on-failure), blacklists, keeper races.
12. **Keeper automation** - stale quotes, double liquidation, watch list abuse.

## How to reproduce

```
forge build --via-ir
forge test --via-ir                 # 590 passed / 0 failed / 37 skipped
FOUNDRY_PROFILE=v5 forge test --via-ir -vv   # 9 passed
FOUNDRY_INVARIANT_RUNS=1000 FOUNDRY_INVARIANT_DEPTH=200 \
  forge test --via-ir --match-path src/v4/test/EswapV5Invariants.t.sol
forge lint src/v4                  # static analysis available offline
```

## Questions for the auditor
- Can a position ever be settled twice (fallback selector routing, duplicate positionId reads)?
- Can the hook's ERC-6909 claim ledger go insolvent relative to `insuranceFund` + `protocolFees` + `totalCollateral`?
- Can a solver extract trader collateral through `_settle`/`_settlePartial` clamps?
- Is `positionEpoch` sufficient to bind trigger orders and settlement to one position lifetime?
- Can the vault be inflated/drained by donation, queue manipulation, or borrower/reporter misuse?
- Does any storage-layout divergence exist between the hook and `EswapMarginHookLogicStorage`?
