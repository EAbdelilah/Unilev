# V5 Gas Profile and Optimizations

Measured with `forge test --via-ir --match-path src/v4/test/GasProfileOpenTest.t.sol --gas-report`
(default profile: solc 0.8.27, via-ir, optimizer_runs = 1).

## Open path

| Function | Baseline | Final | Delta |
|---|---|---|---|
| `EswapMarginHookLogic.registerMarginOpen` | 574,701 | **455,185** | **-119,516 (-20.8%)** |
| `EswapRouter.swapMultiPoolFor` | 798,749 | **704,304** | **-94,445 (-11.8%)** |
| `GasProfileOpenTest.test_ProfileOpen_Steps` (whole scenario) | 1,559,719 | **1,306,571** | **-253,148 (-16.2%)** |

## What was optimized

1. **Epoch derived from `positionId`** (`EswapMarginHookLogic`/`Logic2`, hook view).
   `positionId` is monotonic and never reused, so it already is a safe epoch.
   Removed the `positionEpochById` mapping and `positionEpochCounter`: two cold
   SSTOREs per open plus the delete on close (~24k gas).
2. **`pendingSolverFeeCurrencyId` removed.** The pending solver share is
   denominated in the position's collateral currency, which is derived at
   register/settle time - one cold SSTORE saved per open (~22k gas).
3. **`positionPoolKeys` written only when no standard execution pool exists.**
   Production pools always have one, so the cold SSTORE is skipped (~20k gas).
4. **Cached oracle mark packed into one slot.** `cachedPriceUsd` + `cachedPriceAt`
   became `cachedOracleMark` (price high 224 bits | timestamp low 32 bits): every
   cache refresh is one SSTORE instead of two and every cached read one SLOAD
   instead of two. `test_ProfileOpen_Steps` dropped a further 253,148 gas
   (-16.2%) on its own.

All four also reduce storage footprint; the hook runtime was 24,324 bytes
(EIP-170 limit 24,576) before the fee-model round.

## Fee-model round (unmeasured)

The revenue-lever edits (`docs/V5_FEE_MODEL.md`) landed after the gas
measurements above: tiered open fee in `registerMarginOpen`/`afterSwap`,
close-profit share and liquidation protocol cut in `_settle`/`_settlePartial`,
vault `attributeProfit` + instant-withdraw `ujrah`, and rail fees in the four
settlement contracts. Runtime sizes and open/close gas must be re-measured on
the final build (`forge build --sizes` / `GasProfileOpenTest --gas-report`); the
table above remains the pre-fee baseline for the storage-optimization round.

## Deployment gas

Deployment is dominated by code deposit (200 gas/byte) and constructor storage
writes. Last full fork dry-run (before this round): **55,479,251 gas total**
(~0.000333 ETH at 6 gwei). This round shaves only ~4.2k gas from the hook deposit
(-21 bytes) - deployment cost is code-size bound, not logic bound.

Per-contract deployment cost from the gas report (before this round):

| Contract | Deployment gas | Deployed size (B) |
|---|---|---|
| EswapRouter | 5,284,926 | 24,656* |
| EswapMarginHookLogic2 | 4,139,630 | 19,234* |
| EswapMarginHookLogic | 3,166,480 | 14,789* |
| EswapMarginLib | 726,977 | 3,661* |

*Gas-report sizes include the creation-code context; the authoritative EIP-170
runtime sizes are in `docs/V5_STATIC_ANALYSIS.md`.

## Remaining opportunities (not applied, ranked)

1. **ERC-721 mint (~66k gas/open)**: inherent to position ownership; a custom
   minimal ERC-721 could cut it, at the cost of wallet/tooling compatibility.
2. **`SolverDebt.accumulatedYield`**: always zero in V5 (no interest); removing
   the field saves one slot per position (~2.2k gas).
3. **Batch deployment configuration** (many owner transactions, ~21k base each):
   limited by hook code-size headroom; better handled by a deployment helper
   contract than by growing the hook.
4. **Optimizer runs**: `optimizer_runs = 1` minimises deployment size/cost; a
   higher value would improve runtime gas but breaks EIP-170 for the hook. Not an
   option unless the hook shrinks substantially.

## Reproduce

```
forge test --via-ir --match-path src/v4/test/GasProfileOpenTest.t.sol --gas-report
```
