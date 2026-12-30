# Eswap Margin — High-Level Technical & Business Specification

## 1. Executive Summary

**Eswap Margin** is a decentralized leveraged trading protocol designed to deliver **0% interest-rate (zero-carry) margin trading**—supporting long and short leveraged positions (2x–20x), 1x spot-backed positions, conditional trigger orders (take-profit / stop-loss), and JIT spot RFQ swaps—without requiring protocol-owned lending vaults or bootstrapping isolated liquidity pools.

The repository contains two generations of the protocol:

1. **Eswap V4 (`src/v4/`) — Active Production Architecture:** Built natively on **Uniswap V4 Hooks**, **EIP-1153 transient flash accounting**, and the **Solver-Delegated Integration Margin (SDIM)** execution model. Rather than locking passive LP capital in lending vaults, external solvers fund the borrowed leg per trade, hold a senior repayment claim against position collateral, and earn concentrated-liquidity rehypothecation swap fees instead of charging traders continuous funding or borrow interest.
2. **Eswap V3 (`src/`) — Legacy Architecture:** The original Uniswap V3 + Chainlink protocol using ERC-4626 single-asset lending vaults (`LiquidityPool.sol`) and ERC-721 position NFTs (`Positions.sol`) behind a `Market.sol` entrypoint.

Unless explicitly noted as legacy V3, this specification describes the **Eswap V4** contract architecture, project goals, business roles, and workflow-level business rules.

---

## 2. Project Goal & Strategic Design Pillars

### 2.1 Core Project Goal

Traditional decentralized perpetuals and margin DEXs suffer from two compounding problems:

- **The Liquidity Bootstrapping Trap:** New venues must attract deep isolated TVL before they can support realistic trade sizes without high slippage.
- **Funding & Borrow Drag:** Continuous interest rates and funding fees erode trader PnL over multi-day holding periods.

Eswap Margin solves both by decoupling **trade execution depth**, **leverage capital**, and **position accounting**:

> **Goal:** Enable traders to "trade the alpha, not the clock" with 0% ongoing borrow interest, institutional-grade order/risk controls, and deep execution sourced directly from existing Uniswap V4 pools and external DEX aggregators.

### 2.2 Four Architectural Pillars

1. **Solver-Delegated Integration Margin (SDIM) & 0% Carry:**
   - The protocol holds no lending vaults for trader borrows.
   - For a position with margin $M$ and leverage $L$, an off-chain **Solver** (either governance-registered or permissionlessly bonded via on-chain borrow escrow) supplies the borrowed leg $B = M \times (L - 1)$.
   - Traders pay a one-time opening protocol fee (`reserveFactor`, default `0.10%` / 10 bps of bought collateral) and **0% continuous borrow interest**.
   - To incentivize solver capital without charging traders interest, the hook rehypothecates 90% of position collateral into a single-sided concentrated Uniswap V4 LP band in the deep standard pool and routes **100% of accrued LP swap fees** to the financing solver upon unwind/rebalance.
2. **EIP-1153 Flash Accounting & Multi-Pool Deep Execution:**
   - All V4 state deltas settle transiently inside Uniswap V4 `PoolManager.unlock()` callbacks before returning to zero at lock exit.
   - While single-pool hook swaps are supported via negative `BeforeSwapDelta` flash expansion, production opens route physical swaps through **deep hookless Uniswap V4 standard pools** or **whitelisted external DEX aggregators** (0x, Enso, ParaSwap, KyberSwap, etc.), using the hook pool purely for custody, accounting, and risk enforcement.
3. **Collateral Custody via Non-Transferable ERC-6909 Claims:**
   - Position collateral is minted to `EswapMarginHook` as ERC-6909 claims on the Uniswap V4 `PoolManager` and mirrored internally per trader.
   - Collateral claim token IDs are locked against arbitrary ERC-6909 transfers (`UnsupportedFeature`) so position backing can never be detached from outstanding debt.
4. **Universal Router Compliance (URC-2/3/4) & Intent Rails:**
   - `EswapMarginHook` implements `IURC2` (`HookSwap` events), `IURC3` (`getHookTVL`, `getSwappableCapacity`), and `IURC4` (`getIndicativeQuote`) for solver/aggregator discovery.
   - Leveraged opens support native intent and orderbook ecosystems: **EIP-712 `LendingIntent`**, **CoW Protocol (`GPv2Settlement` domain)**, **1inch Fusion**, **UniswapX**, **ERC-7683 Cross-Chain Orders**, and **ODOS / Enso adapters**.

---

## 3. Contract Architecture & System Components

### 3.1 High-Level Component Topology

```mermaid
flowchart TB
    subgraph Actors["External Actors & Off-Chain Systems"]
        Trader["Trader / Smart Wallet (EOA, EIP-7702, ERC-1271)"]
        Agg["Aggregators & Relays (0x, Enso, ODOS, Socket, Li.Fi)"]
        Solver["Solver / Filler (Whitelisted or Escrow-Bonded)"]
        Keeper["Liquidator / Trigger Keeper / Chainlink Automation"]
        Gov["Multisig Admin (2-of-3 Gnosis Safe)"]
    end

    subgraph Entry["Routing, Adapters & Settlement Rails"]
        Adapter["EswapLeverageAdapter & EswapLeverageQuoter"]
        Router["EswapRouter (Core Entry & Borrow Escrow)"]
        RouterExt["EswapRouterExt (Trigger Orders, JIT Spot, ERC-7683, BestRoute)"]
        Settlements["EswapCoWSettlement / EswapSettlement / Fusion / UniswapX"]
        FlashVault["EswapFlashVault (Solver Backup Reserve)"]
    end

    subgraph Core["Core Hook & Accounting (EIP-170 Split via Delegatecall)"]
        Hook["EswapMarginHook (Custodian, Config, Views, URC, ERC-6909)"]
        Logic1["EswapMarginHookLogic (Register Open, Deploy LP, Insurance Staking, Claims, Admin)"]
        Logic2["EswapMarginHookLogic2 (afterSwap, Full Close, Full Liq, Rebalance, Settle)"]
        Logic3["EswapMarginHookLogic3 (Partial Liquidation Engine)"]
        Lib["EswapMarginLib (Liquidation Math, TWAP Breaker, Collateral Floor)"]
    end

    subgraph Infra["Uniswap V4, Oracles & Automation"]
        PM["Uniswap V4 PoolManager (Singleton + Standard Deep Pools)"]
        ExtProxy["Whitelisted External Aggregator Proxies"]
        Oracle["PriceFeed + EthTwapFeed / UsdcTwapFeed + SequencerGuard"]
        AutoKeeper["EswapLiquidationKeeper"]
        Timelock["EswapTimelock / OZ TimelockController"]
    end

    Trader --> Router
    Trader --> RouterExt
    Trader --> Adapter
    Agg --> Adapter
    Agg --> Router
    Solver --> Settlements
    Solver --> Router
    Solver <--> FlashVault
    Keeper --> AutoKeeper
    Keeper --> Router
    Keeper --> RouterExt
    Gov --> Timelock
    Timelock --> Hook
    Timelock --> Router

    Adapter --> Router
    Settlements --> Router
    RouterExt --> Router
    AutoKeeper --> Router

    Router --> PM
    Router --> ExtProxy
    Router --> Hook
    RouterExt --> PM
    Hook -. "delegatecall" .-> Logic1
    Logic1 -. "delegatecall" .-> Logic2
    Logic1 -. "delegatecall" .-> Logic3
    Hook --> Lib
    Hook --> Oracle
    Logic1 --> Oracle
    Logic2 --> Oracle
    Logic3 --> Oracle
    RouterExt --> Oracle
```

### 3.2 Smart Contract Inventory (`src/v4/`)

| Layer | Contract | Primary Responsibility |
| --- | --- | --- |
| **Core Custodian & Hook** | `EswapMarginHook.sol` | Uniswap V4 hook (`afterInitialize`, `beforeSwap`, `afterSwap`, `beforeSwapReturnsDelta`). Holds ERC-6909 collateral, insurance, and fee claims; enforces open risk gates, URC-2/3/4 views, `isLiquidatable`, fee/insurance withdrawals, and residue sweeps. Delegates heavy execution to Logic1/2/3 to stay below EIP-170 (24,576 bytes). |
| **Shared Storage & Math** | `EswapMarginHookLogicStorage.sol`, `EswapMarginLib.sol` | Single source of truth for storage slots across the hook and delegatecall logic contracts; stateless math for liquidation thresholds, TWAP deviation checks, collateral floors, and LP band sizing. |
| **Logic Split (Delegatecall)** | `EswapMarginHookLogic.sol`, `EswapMarginHookLogic2.sol`, `EswapMarginHookLogic3.sol` | **Logic1:** `registerMarginOpen`, `deployCollateral` LP rehypothecation, `insuranceStake`/`insuranceUnstake`, non-reverting `claimPayout`/`setPayoutRedirect`, owner setters. **Logic2:** `afterSwap`, `closePosition`, `executeLiquidation`, `rebalancePosition`, `_unwindBand`, `_settle`. **Logic3:** `partialLiquidation` & `_settlePartial`. |
| **Core Router** | `EswapRouter.sol` | Executes `PoolManager.unlock()` callbacks for single-pool (`swap`/`swapFor`), multi-pool standard (`swapMultiPool`/`swapMultiPoolFor`), solver-funded (`swapMultiPoolForSolverFunded`), aggregator (`swapMultiPoolForAggregator`), and signed intent (`swapWithIntent`) opens, plus `closePosition`, `liquidate`, `partialLiquidate`, `rebalance`, and solver native/ERC-20 borrow escrows. |
| **Router Extension** | `EswapRouterExt.sol` | Companion contract (pinned to `EswapRouter`'s EIP-712 domain) hosting signed conditional `TriggerOrder`s (limit/stop-loss), `executeJITSpotSwap`, `swapMultiPoolBestRoute` venue competition, and `ERC-7683` `initiate`/`resolve`. |
| **Aggregator Adapters** | `EswapLeverageAdapter.sol`, `EswapLeverageQuoter.sol` | Stateless routing adapters for ODOS / Enso / aggregator pipelines (`exactInputSingleWithLeverage*`, `selfPermit`, restricted `multicall`, automatic solver failover, pre-routing `quoteExactInputSingleWithLeverage`). |
| **Settlement & Orderbook Rails** | `EswapCoWSettlement.sol`, `EswapSettlement.sol`, `EswapOneInchFusionSettlement.sol`, `EswapUniswapXSettlement.sol`, `EswapSolverAdapter.sol` | Protocol-specific settlement gateways enabling CoW Protocol orders (`GPv2Settlement` domain + `appData` leverage commitment), ERC-7683 destination fills (`FillConsent`), 1inch Fusion fills, UniswapX fills, and bespoke EIP-712 intent verification. |
| **Solver Liquidity Reserve** | `EswapFlashVault.sol` | Single-asset backup ERC-20 vault allowing an authorized solver to pull capped shortfall liquidity (`maxOutstanding`) and repay it cleanly. |
| **Oracles & Guards** | `PriceFeed.sol`, `EthTwapFeed.sol`, `UsdcTwapFeed.sol`, `SequencerGuard.sol`, `V3TwapMath.sol` | Chainlink USD valuation normalized to 18 decimals, L2 sequencer uptime + 1-hour grace enforcement, per-token staleness/bounds checks, and independent Uniswap V3 30-minute TWAP adapters anchored against Chainlink feeds and hard stablecoin peg bands. |
| **Automation & Governance** | `EswapLiquidationKeeper.sol`, `EswapTimelock.sol` | On-chain Chainlink Automation (`checkUpkeep`/`performUpkeep`) + permissionless `liquidateAll`/`liquidate` keeper contract; mandatory-delay governance wrapper (`EswapTimelock`) with instant `emergencyPause` bypass (and `DeployOZTimelock.s.sol` for OpenZeppelin `TimelockController`). |

### 3.3 Off-Chain & Supporting Components

- **Intent Relay (`server/orderRelay.ts`):** HTTP + WebSocket orderbook accepting, validating, and streaming EIP-712 `LendingIntent`s.
- **Autonomous Solver Bot (`bot/solverBot.ts`):** Subscribes to the relay feed, tops up router `erc20BorrowEscrow` if needed, simulates, and broadcasts `EswapRouter.swapWithIntent`.
- **Liquidation Keepers (`javascript/liquidation-keeper.js`, `javascript/liquidate.js`):** Event-scanning off-chain keeper bots with health/metrics HTTP endpoints (`/health`, `/metrics`) and RPC failover.
- **Dashboard (`dashboard/`):** Next.js 16 + Wagmi v3 + React Query frontend synced via `javascript/update-dashboard.js`.
- **Flash-Arbitrage Harness (`contracts/EswapArbitrageExecutor.sol`):** Atomic Aave V3 flash-loan open-to-close measurement and arbitrage harness.

---

## 4. Business Roles, Permissions & Economic Incentives

Every workflow enforces strict separation of duties across seven distinct business roles:

| Business Role | Who Fulfills It | Core Capabilities | Hard Restrictions | Economic Incentive / Risk |
| --- | --- | --- | --- | --- |
| **Trader** | EOA, EIP-7702 account, or ERC-1271 smart contract wallet | Opens 1x–20x long/short positions; sets `minAmountOut` and `deadline`; manually closes own positions; arms/cancels `TriggerOrder`s; triggers `rebalance`; sets `payoutRedirect` and claims deferred payouts (`claimPayout`). | Cannot open a second position in the same `(poolId, trader)` while one is active; cannot transfer ERC-6909 collateral claims; cannot open during `emergencyPaused`. | **Upside:** Leveraged exposure with 0% ongoing borrow interest and user-defined stop-loss/take-profit protection.<br>**Cost/Risk:** Opening protocol fee (default 10 bps), swap spread/IL, and liquidation risk below maintenance threshold. |
| **Solver / Filler** | Whitelisted market maker OR permissionless capital provider with bonded router escrow | Funds borrowed leg $B = M \times (L - 1)$ on open; fills CoW, Fusion, UniswapX, ERC-7683, `LendingIntent`, or JIT RFQ orders; withdraws unused borrow escrow. | Cannot alter trader-signed leverage, direction, margin, or slippage floor; only one solver per position (`positionSolver`); cannot draw wallet allowance unless solver itself is `msg.sender` (third-party calls require full escrow bond). | **Upside:** Senior repayment of `principal` + **100% of rehypothecation LP fees** earned by the collateral band (plus execution spread).<br>**Risk:** Exposed to uncovered bad debt if both position collateral and the insurance fund are exhausted. |
| **Liquidator / Keeper** | Permissionless MEV bots, `EswapLiquidationKeeper`, Chainlink Automation | Calls `liquidate` / `partialLiquidate` on underwater positions; executes armed `TriggerOrder`s (`executeTriggerOrder`) when market price hits trigger. | Cannot liquidate healthy positions (`PositionNotLiquidatable`); cannot force bad unwind prices (oracle floor within `5%` + `minAmountOut`); cannot execute `TriggerOrder` before condition/epoch/deadline checks pass; cannot call `rebalance`. | **Upside:** Guaranteed minimum **0.50% (50 bps)** direct bounty (or higher `liquidatorIncentiveBps`) of post-solver liquidation surplus; signed `executorTipBps` (up to 10%) is carried in `TriggerOrder` metadata (on-chain split enforcement deferred per `EswapRouterExt.sol`). |
| **Aggregator / Executor / Settlement Relay** | ODOS, Enso, 0x, Socket, Li.Fi, `EswapLeverageAdapter`, `EswapRouterExt`, Settlement contracts | Relays position opens or rebalances on behalf of traders (`swapMultiPoolFor`, `swapMultiPoolForSolverFunded`, `rebalance`). | Must be in `executorWhitelist` or `settlementWhitelist` (and per-trader `approvedExecutor` on the adapter); cannot close trader positions manually (only `routerExt` via trader-signed `TriggerOrder`). | **Goal:** Routes volume cleanly via URC discovery, `EswapLeverageQuoter`, and atomic `multicall` (`selfPermit` + open) without holding user custody. |
| **Insurance Seeder** | Protocol team, DAO, or third-party backstop providers | Calls `seedInsuranceFund(currency, amount)` to backstop shortfall coverage. | Seeded tokens convert immediately into hook-held ERC-6909 claims reserved for insurance. | Strengthens protocol solvency; owner can stake up to 50% of insurance reserves into LP bands to compound yield back into `insuranceFund`. |
| **Governance / Owner (Timelock + Multisig)** | `EswapTimelock` / `TimelockController` (recommended 48h delay + 2-of-3 Gnosis Safe) | Registers/authorizes pairs (`registerTradingPair`), sets standard unwind pools, configures fees (`<= 100` bps), max leverage (`2..20`), OI caps, oracle bounds, solver/aggregator/executor whitelists, insurance staking/coverage/withdrawals, and `sweepResidue`. | Cannot sweep trader collateral, insurance funds (liquid or staked), or protocol fees (`sweepResidue` hard-capped); insurance withdrawals capped at 50% per currency per 24h; ownership transfer is 2-step; `trustedHook` and `routerExt` are one-shot immutable. | Maintains protocol solvency, risk parameters, and venue integrity; emergency pause bypasses timelock for immediate incident containment (max 72h). |
| **Treasury** | Configured `treasury` address | Receives accrued `protocolFees` withdrawn by governance (`withdrawProtocolFee`) and swept residue (`sweepResidue`). | Passive recipient only; cannot trigger withdrawals or touch position funds. | Captures 100% of protocol opening fee revenue (`reserveFactor`, default 10 bps). |

---

## 5. Core Workflows & Applied Business Rules

### 5.1 Workflow 1: Opening a Leveraged Position

Eswap V4 supports four execution paths for opening a position, all converging on identical hook validation and custody rules:

```mermaid
sequenceDiagram
    autonumber
    actor Trader
    actor Solver as Solver / Relayer
    participant Entry as EswapRouter / Adapter / Settlement
    participant Venue as Execution Venue (V4 Standard Pool or External Aggregator)
    participant PM as Uniswap V4 PoolManager
    participant Hook as EswapMarginHook (+ Logic1/Logic2)

    Trader->>Entry: Submit open (or sign EIP-712 LendingIntent / CoW / Fusion / UniswapX / 7683)
    Note over Entry: Verify caller auth, deadline, hook == trustedHook,<br/>solver auth/escrow, notional cap, standardPoolKey match

    alt Mode A: Standard Multi-Pool (Default)
        Entry->>PM: unlock()
        PM->>Venue: swap(standardPoolKey, margin + borrow)
        Entry->>PM: Settle trader margin + solver borrow (escrow first, then transferFrom)
    else Mode B: External Aggregator (0x / Enso / etc.)
        Entry->>Entry: _aggregatorPrefill() OUTSIDE PM.unlock()
        Entry->>Venue: forceApprove(notional) -> callData() -> forceApprove(0)
        Note over Entry: Assert exact inputConsumed == notional & output >= minAmountOut
        Entry->>PM: unlock()
    else Mode C: Single-Pool Hook Flash Swap
        Entry->>PM: unlock() -> swap(hookPoolKey, hookData)
        Hook->>Hook: beforeSwap() flash-provides -borrow delta via EIP-1153
        Hook->>Hook: afterSwap() validates & records position
    end

    Entry->>Hook: registerMarginOpen() [Modes A/B]
    Note over Hook: Check emergencyPause, leverage cap, single position/pool,<br/>collateral floor, TWAP breaker, OI caps, deduct protocol fee,<br/>check S12-09 PositionOpensLiquidatable (>=10x)
    Entry->>PM: mint ERC-6909 collateral claim to Hook
    Entry->>Hook: registerSolverDebt(poolId, trader, solver, borrow)
    Entry->>Hook: deployCollateral(key, trader) [requires >= 350k gasleft]
    Hook->>PM: modifyLiquidity() -> pin 90% collateral in single-sided LP band
```

#### Business Rules Applied to Position Opening

1. **Trusted Hook & Venue Binding:**
   - Every open on `EswapRouter` validates `key.hooks == trustedHook` (`trustedHook` is set once and immutable thereafter).
   - Multi-pool and aggregator paths require `standardPoolKey.hooks == address(0)` (must be hookless), matching token currencies, and exact equality with `hook.standardPoolKeys(poolId)` (preventing execution on a thin/unvalidated pool while the oracle checks the registered pool).
   - Single-pool hook swaps forbid empty `hookData` from external callers (`sender == address(this)` only) so fees and accounting cannot be bypassed.
2. **Pause & Eligibility Gates:**
   - Reverts `EmergencyPaused` if paused and `block.timestamp < pauseExpiry` (auto-unpauses after 72h).
   - Pool must be authorized (`isAuthorizedPool[poolId] == true`).
   - Only **one active position per `(poolId, trader)`** is allowed (`PositionAlreadyOpen`).
   - `params.amountSpecified` must be negative (exact-input swap).
3. **Leverage & Collateral Floor Rules:**
   - `1 <= leverage <= _maxLeverageForPool(poolId)` (pool override if set, else `defaultMaxLeverage`, bounded in `2..20`).
   - Margin must clear the collateral floor: if `minCollateralUsd > 0`, oracle USD value `>= minCollateralUsd`; otherwise 18-decimal normalized raw amount `>= MIN_COLLATERAL` (`0.01` token units).
   - **High-Leverage Opening Solvency Check (`>= 10x`):** Because leverage `>= 10x` uses a `105%` maintenance threshold, swap fees + opening toll could otherwise create an immediately liquidatable position. If `leverage >= 10` and `isLiquidatable(collUsd, debtUsd, leverage)` is true at open, the transaction reverts (`PositionOpensLiquidatable`).
4. **Open Interest (OI) Capacity Caps:**
   - Applied only to leveraged opens (`leverage > 1`); `1x` positions are exempt.
   - Caps activate when `totalCollateralUSDRunning > oiCapTvlFloorUsd` (default `100,000 USD`).
   - **Per-Trade Cap:** Borrowed USD value `<= maxSingleOIBps` (default `200` bps = `2%`) of tracked collateral TVL.
   - **Aggregate Cap:** New total OI `<= maxTotalOIBps` (default `1500` bps = `15%`) of tracked collateral TVL.
   - Aggregators can query `openInterestCapacity()`, `maxOpenBorrowRaw()`, and non-reverting `quoteOpenFit()` before quoting.
5. **Solver Authorization, Consent & Escrow Rules:**
   - If `leverage > 1`, `solver` must be non-zero and subject to `solverNotionalCap[solver]` (if `> 0`).
   - **Wallet-Draw Consent Rule:** A registered solver's wallet (`transferFrom(solver)`) may only be drawn when the **solver itself is the caller** (`msg.sender == solver`) or via a `settlementWhitelist` contract (`EswapCoWSettlement`) that cryptographically binds `params.solver == msg.sender`.
   - **Permissionless Third-Party / Orderbook Rule:** Any third-party relayer, trader, or permissionless settlement (`EswapSettlement`, `EswapOneInchFusionSettlement`, `EswapUniswapXSettlement`, `swapWithIntent`) requires the solver's borrow to be **fully pre-funded** in `erc20BorrowEscrow[solver][borrowToken]` (for ERC-20) or `nativeBorrowEscrow[solver]` (for native ETH). Escrow is always drawn before `transferFrom`.
6. **Delegation & Intent Consent Rules Across Rails:**
   - **Direct Relay (`swapFor`, `swapMultiPoolFor`):** Caller must be `trader` or in `executorWhitelist`.
   - **`EswapLeverageAdapter`:** Caller must be `recipient` or explicitly approved via `approvedExecutor[recipient][msg.sender]`. `multicall` only allows `selfPermit`, `setExecutorApproval`, and the four swap entrypoints.
   - **`swapWithIntent` (`LendingIntent`):** Verifies trader's EIP-712 signature (ECDSA canonical low-s first for EIP-7702 compatibility, then ERC-1271), enforces deadlines, consumes `(trader, nonce)` in `filledIntents`, and forbids parameter substitution.
   - **`EswapCoWSettlement`:** Requires `kind == "sell"`, `partiallyFillable == false`, `feeAmount == 0`, `erc20/erc20` balances, `buyAmount > 0`, `receiver == address(EswapCoWSettlement)` (venue binding), `appData == keccak256(appDataJson(leverage))` (leverage commitment), `params.solver == msg.sender`, and pulls margin from `owner` if allowance exists (falling back to solver only when owner hasn't approved settlement).
   - **Aggregator Fill Hygiene (`_aggregatorPrefill`):** Runs outside `PoolManager.unlock()`, rejects native ETH legs (`route.value != 0`), approves proxy for exact `notional`, unconditionally resets allowance to `0` immediately after proxy call, and asserts exact `inputConsumed == notional` before checking `outputAmount >= minAmountOut`.
7. **Fee Deduction & Position Direction:**
   - Protocol fee `protocolReserve = boughtAmount * protocolFeeFor(trader) / 10000` (uses `addressProtocolFeeBps[trader]` if non-zero, else `reserveFactor`, max `100` bps) is credited to `protocolFees[boughtCurrency]`.
   - Net `positionCollateral = boughtAmount - protocolReserve` is credited to `_claimBalances[trader]` and `totalCollateral[boughtCurrency]`.
   - `isLong` is `true` iff `boughtCurrency == baseCurrency[poolId]` (defaulting to `currency0` when unset).
   - `positionEpoch[poolId][trader]` increments by `1`.

---

### 5.2 Workflow 2: Collateral Rehypothecation & Rebalancing

Upon position opening, the router enforces `gasleft() >= 350,000` (`MIN_DEPLOY_COLLATERAL_GAS`) and calls `hook.deployCollateral(key, trader)` atomically (no `try/catch`—a position cannot exist without collateral deployment if `deployCollateral` fails).

```mermaid
flowchart LR
    A["Position Opened (collateralAmount)"] --> B["deployCollateral(): 90% placed into 10*tickSpacing single-sided LP band"]
    B --> C["Price moves; LP accrues trading fees & shifts asset mix"]
    C --> D{"Trader or Whitelisted Executor calls rebalance()"}
    D --> E{"_bandConsumed()? Out of range OR >= 25% of band width consumed"}
    E -- "No" --> F["No-op return"]
    E -- "Yes" --> G["Remove LP band; pay collateral fee surplus (> rehypPrincipal) to Solver"]
    G --> H["Swap any debt-token LP proceeds back to collateral currency"]
    H --> I["Reconcile IL loss against pos.collateralAmount, claims, TVL & USD running total"]
    I --> J["Re-deploy centered single-sided band (<= old liquidity & 90% availableCollateral)"]
```

#### Business Rules Applied to Rehypothecation & Rebalancing

1. **Single-Sided Concentrated Band Placement:**
   - Uses `90%` (`9/10`) of `pos.collateralAmount` in the `standardPoolKeys[poolId]` venue (or `key` if `requireStandardPoolKey == false`). The remaining `10%` stays retained in the accounting pool.
   - Band width is `10 * lpPool.tickSpacing`, placed strictly above `currentTick` if collateral is `currency0`, or at/below `currentTick` if collateral is `currency1`, ensuring single-sided collateral deployment without requiring debt tokens.
   - Stores deployed principal in `rehypPrincipal[poolId][trader]`.
2. **Restricted Rebalance Access (`[AUDIT MED-4]`):**
   - `EswapRouter.rebalance` is callable **only by `trader` or `executorWhitelist`**—not permissionlessly—preventing MEV/griefers from forcing impermanent-loss crystallization or burning trader gas.
3. **Consumption Trigger (`_bandConsumed`):**
   - Rebalances only when `currentTick` exits `[tickLower, tickUpper)` OR moves across at least `bandConsumptionTriggerBps` (default `2500` bps = `25%`) of the band's width from the collateral side.
4. **LP Fee Yield Routing & Stranded Yield Fallback:**
   - On band removal (during rebalance, close, full liquidation, or partial liquidation), `_distributeRehypothecation` computes `yieldAmount = recoveredCollateral - rehypPrincipal` (excess over principal deployed) and transfers it directly to `positionSolver[poolId][trader]` (or `trader` if no solver).
   - If the transfer reverts (e.g., blacklisted recipient or reverting `receive()`), `_creditStrandedYield` settles the tokens back into `PoolManager`, mints ERC-6909 claims, and credits `insuranceFund` so value is never stranded.
5. **Impermanent Loss Ledger Reconciliation:**
   - If adverse price movement reduced the recovered + swapped collateral below `oldCollateral`, `_clearCollateralAccounting` reduces `_claimBalances`, `totalCollateral`, `positionCollateralUSD`, and `totalCollateralUSDRunning` proportionally so all claims remain 100% physically backed.

---

### 5.3 Workflow 3: Closing a Position (Manual & Conditional Trigger Orders)

Traders can close a position manually at any time or arm an off-chain signed **Take-Profit / Stop-Loss `TriggerOrder`** for permissionless keeper execution.

```mermaid
flowchart TD
    Start["Close Initiated"] --> Mode{"Close Path?"}
    Mode -- "Manual Close" --> Manual["Trader calls EswapRouter.closePosition() (msg.sender == trader)"]
    Mode -- "Trigger Order" --> Arm["Trader signs EIP-712 TriggerOrder & calls EswapRouterExt.armTriggerOrder()"]
    Arm --> Exec["Keeper calls executeTriggerOrder(): checks epoch, expiry, non-replay, price condition"]
    Exec --> ExtPassthrough["EswapRouter.extTriggerClose() (one-shot routerExt)"]
    Manual --> Unwind
    ExtPassthrough --> Unwind

    Unwind["Logic2: Remove LP band -> distribute LP yield to Solver -> unwind actual held collateral"]
    Unwind --> CheckMin{"netToTrader >= minAmountOut?"}
    CheckMin -- "No" --> RevertSlip["Revert SlippageExceeded"]
    CheckMin -- "Yes" --> Waterfall

    subgraph Waterfall["Close Settlement Waterfall (_settle)"]
        W1["1. Solver Senior Claim (principal + accumulatedYield) from swap + bandProceeds"]
        W2{"Shortfall?"}
        W1 --> W2
        W2 -- "Yes" --> W3["Insurance covers up to insuranceCoverageBps & burnable claims; rest -> badDebt"]
        W2 -- "No" --> W4
        W3 --> W4["2. Remaining net proceeds -> Trader"]
        W4 --> W5["Non-reverting _payOrCredit(): failed push -> payoutCredits (claimPayout / redirect)"]
    end

    Waterfall --> Cleanup["Clear claims, release OI (non-reverting), delete Position & SolverDebt"]
```

#### Business Rules Applied to Closing & Trigger Orders

1. **Trader-Only Manual Close (`[FIX C-1]`):**
   - `EswapRouter.closePosition` enforces `msg.sender == trader`. Neither solvers, admins, nor arbitrary executors can manually close a trader's open position.
2. **Conditional `TriggerOrder` Rules (`EswapRouterExt`):**
   - **One Armed Order per `(trader, poolId)`:** Re-arming overwrites the prior armed order; `cancelTriggerOrder` disarms.
   - **Strict Economic Bounds (`_validateTriggerOrder`):** `triggerPrice18 > 0`, `minAmountOut > 0`, `executorTipBps <= 1000` (10% max), and `closeDeadline <= block.timestamp + 30 days` (`MAX_TRIGGER_DEADLINE`), enforced both at arm time and execution time.
   - **Epoch & Replay Protection:** Order binds to `positionEpoch` (so closing and reopening a new position invalidates old signatures) and consumes `(trader, poolId, nonce)` in `executedTriggerOrders`.
   - **Trigger Evaluation & Stop-Loss Priority (`[AUDIT HIGH-02]`):** Evaluated against `triggerPriceFeed` (`USD_per_whole_token0 / USD_per_whole_token1` in 18 decimals). Fires if `aboveOrBelow ? market >= triggerPrice18 : market < triggerPrice18`. Even if a position has crossed into liquidatable territory, a valid `TriggerOrder` whose `minAmountOut` clears is **not blocked**, allowing a trader's stop-loss to protect them before forced liquidation.
   - **One-Shot Companion Binding (`[AUDIT S12-06]`):** `EswapRouter.setRouterExt` can only be set once and cannot be repointed later.
3. **Actual-Holdings Unwind & No Oracle Lock on Trader Exit (`[FIX C-14 / AUDIT F-03]`):**
   - `_unwindBand` swaps only the collateral physically recovered from the LP band + retained accounting-pool balance (never the stale book `collateralAmount`), and adds `bandProceeds` (debt tokens already converted inside the LP band) directly to the payout pool.
   - `closePosition` passes `enforceFloor = false` so a temporary oracle outage can **never** strand a trader's voluntary exit.
4. **Seniority & Shortfall Accounting:**
   - Solver principal (`solverDebts.principal + accumulatedYield`, or fallback `pos.borrowedAmount`) is paid **first**.
   - Any shortfall beyond `receivedAmount + bandProceeds` draws from `insuranceFund[debtCurrency]` up to `insuranceCoverageBps` (default `100%`) and burnable ERC-6909 claims. Any uncovered remainder is booked to `badDebt[debtCurrency]` (`BadDebtRecorded`) rather than reverting, preventing permanently bricked positions.
5. **Non-Reverting Payout Credits (`[AUDIT F-08]`):**
   - `_payOrCredit` transfers to `payoutRedirect[to]` (if configured) or `to`. If an ERC-20 transfer or native ETH call fails (e.g., blacklisted address or reverting contract `receive()`), the payout is credited to `payoutCredits[to][currency]` and reserved in `payoutCreditsTotal[currency]` (`PayoutDeferred`) for later self-service withdrawal via `claimPayout(currency)`.

---

### 5.4 Workflow 4: Full & Partial Liquidations

Positions whose collateralization falls below the dynamic maintenance threshold can be liquidated **permissionlessly** by any keeper or via `EswapLiquidationKeeper` (Chainlink Automation or direct bot).

#### Maintenance Threshold & Health Formula (`EswapMarginLib`)

For a position with leverage $L$:

$$\text{liquidationThresholdBps}(L) = \begin{cases} 12000 - 200 \times L & \text{if } L < 10 \\ 10500 & \text{if } L \ge 10 \end{cases}$$

| Leverage ($L$) | Maintenance Threshold (`C / D`) | Effective Equity Buffer above Borrow |
| --- | --- | --- |
| **2x** | 116% (`11,600` bps) | 16% |
| **3x** | 114% (`11,400` bps) | 14% |
| **5x** | 110% (`11,000` bps) | 10% |
| **9x** | 102% (`10,200` bps) | 2% |
| **10x – 20x** | 105% (`10,500` bps floor) | 5% (prevents opening at zero-equity par) |

A position is liquidatable when:

$$\text{ActualCollateralValueUsd} \times 10000 < \text{BorrowedValueUsd} \times (\text{ThresholdBps} + \text{CircuitBreakerBps})$$

#### Business Rules Applied to Liquidations

1. **Actual-Holdings Mark-to-Market (`[AUDIT F-06]`):**
   - Rather than pricing the stale book `pos.collateralAmount`, `isLiquidatable` decomposes any active LP band at the pool's live `slot0` via `LiquidityAmounts.getAmountsForLiquidity` and sums the USD value of both the collateral-currency leg (plus retained accounting-pool balance) and the debt-currency leg.
2. **Oracle Outage Circuit Breaker (`[AUDIT F-04 / F-05]`):**
   - If the live `PriceFeed` reverts (stale heartbeat, sequencer grace period, or bounds breach), the health check falls back to `cachedPriceUsd[token]` (updated on every open/afterSwap, valid for `MAX_CACHED_PRICE_AGE = 4 hours`) and adds `CIRCUIT_BREAKER_BPS = 500` (`+5%`) to the maintenance threshold—widening the liquidation band rather than disabling liquidations during an outage.
   - If neither a live feed nor a valid cached price exists, `isLiquidatable` returns `false` non-reverting (`isPositionPriced` returns `false` so keepers can emit `OracleUnavailable` alerts without aborting batch loops).
3. **Oracle-Floored Unwind Protection (`[AUDIT F-03]`):**
   - Both `executeLiquidation` and `partialLiquidation` set `enforceFloor = true`: the USD value of realized unwind proceeds (`receivedAmount + bandProceeds`) must be at least `95%` (`10000 - MAX_UNWIND_SLIPPAGE_BPS`, where `MAX_UNWIND_SLIPPAGE_BPS = 500`) of the oracle USD value of collateral sold, preventing adversarial thin-pool MEV extraction on forced liquidations. Keepers also pass `minAmountOut`.
4. **Full Liquidation Waterfall (`executeLiquidation`):**
   - **1st:** Solver senior debt (`principal + accumulatedYield`, backed by `insuranceFund` up to `insuranceCoverageBps`, uncovered gap -> `badDebt`).
   - **2nd:** Direct Liquidator Bounty (`[AUDIT F-07]`): `max(liquidatorIncentiveBps, LIQUIDATOR_MIN_INCENTIVE_BPS=50)` bps (at least **0.50%**) of post-solver surplus paid directly to `liquidator`.
   - **3rd:** Insurance Fund Credit: `LIQUIDATION_REWARD_BPS = 300` (**3.00%**) of post-solver surplus minted as claim-backed `insuranceFund[debtCurrency]`.
   - **4th:** Any remaining surplus returned to `trader` via `_payOrCredit`.
5. **Partial Liquidation Rules (`partialLiquidation` in `EswapMarginHookLogic3`):**
   - Keeper specifies `liquidationBps` in `[1, 9999]`, bounded further so `liquidationBps * (10000 + LIQUIDATION_COVER_BPS=500) / 10000 < 10000` (effectively `< 9524` bps; larger slices must use full `executeLiquidation`).
   - Unwinds `liquidationBps` of the LP band and collateral, repays up to the slice's full realized debt proceeds (`liqDebt`) against the solver debt (improving the surviving `C / D` ratio for solvent-but-liquidatable positions where `C > D`), credits the 3% insurance reward and `>= 0.50%` keeper bounty from any surplus above solver principal, and updates `pos.collateralAmount`, `pos.borrowedAmount`, claims, and OI proportionally.
   - **Survivor Health Invariant (`[AUDIT CRIT-04 / S12-07]`):** After slicing, the surviving position MUST be healthy (`!isLiquidatable`); otherwise the transaction reverts `PartialLiquidationLeavesUnhealthyPosition` (forcing a larger slice or full liquidation for insolvent positions and preventing drip-drain loops).
6. **Keeper Automation Constraints (`EswapLiquidationKeeper`):**
   - Owner watch list capped at `MAX_WATCHES = 200` (permissionless off-chain discovery via `checkData` is uncapped).
   - Batch execution stops cleanly when `gasleft() < MIN_KEEP_GAS` (`900,000` gas) so one heavy batch never reverts out-of-gas.
   - `quoteMinAmountOut` conservatively prices only retained non-band collateral with `slippageBps` (default `500` bps = `5%`) so LP-band IL never causes false `SlippageExceeded` reverts.

---

### 5.5 Workflow 5: JIT Spot RFQ Swaps

`EswapRouterExt.executeJITSpotSwap` provides zero-AMM-slippage spot RFQ execution where a whitelisted solver fills the swapper's entire order directly against the hook's `beforeSwap` delta override.

#### Business Rules Applied to JIT Spot Swaps

1. **Dual-Party Opt-In & Consent:**
   - **Swapper Gate:** Swapper must be opted-in (`jitApprovedSwappers[params.swapper] == true`) AND must be the transaction caller (`msg.sender == params.swapper`), preventing any third party from initiating a swap against a victim's allowance.
   - **Solver Gate:** Solver must be in `router.registeredSolvers(params.solver)` AND must provide a valid EIP-712 `JITSpotConsent` signature bound to `poolId`, direction, `amountSpecified`, `solverOutput`, `minSolverOutput`, `swapper`, `deadline`, and one-time `nonce` (`usedJitSolverNonce`).
2. **Fail-Closed Two-Sided Oracle Price Band (`_jitOracleBounds`):**
   - `triggerPriceFeed` must be configured and return non-zero prices for both legs; `jitOracleFloorLeniencyBps` must be in `[1, 1000]` (cannot be disabled to `0`, initialized to `200` bps = `2%`).
   - Enforces `oracleMin <= solverOutput <= oracleMax`, where `oracleMin = fairOutput * (10000 - jitOracleFloorLeniencyBps) / 10000` and `oracleMax = fairOutput * (10000 + JIT_ORACLE_CEILING_PREMIUM_BPS=200) / 10000`, protecting both the swapper from under-fills and the solver from overpriced inventory drains.
3. **Currency Constraints & Delta Netting:**
   - Native ETH is supported on the **input** leg (`msg.value` settled with `settle{value}`, excess refunded), but native ETH on the **output** leg is rejected (`JitNativeCurrencyUnsupported`).
   - `beforeSwap` returns `(-amountSpecified, -solverOutput)` so the AMM performs zero swap math (`amountToSwap == 0`). Swapper settles input to `PoolManager`, solver pays `solverOutput` via `settleFor(hook)`, `PoolManager` sends `solverOutput` to swapper, and `router.extClearJITDelta` takes input to solver.

---

### 5.6 Workflow 6: Oracle Pricing, TWAP Anchoring & Circuit Breakers

The oracle stack (`PriceFeed`, `EthTwapFeed`, `UsdcTwapFeed`, `SequencerGuard`, `EswapMarginLib.checkTwap`) provides multi-layered defense against stale, halted, depegged, or manipulated prices:

1. **L2 Sequencer Uptime Gate (`SequencerGuard`):**
   - When `sequencerUptimeFeed != address(0)`, rejects `answer != 0` (sequencer down), requires `GRACE_PERIOD_TIME = 3600s` (1 hour) after `startedAt`, verifies `answeredInRound >= roundId`, and enforces `MAX_FEED_AGE = 7 days` on the uptime feed itself.
2. **Primary `PriceFeed` Validation:**
   - Normalizes all feed decimals (cross-checked at registration time) to 18 decimals; maps `address(0)` (native ETH) to `NATIVE_ETH_PRICE_KEY` (`0x4200000000000000000000000000000000000006`).
   - Enforces `price > 0`, `0 < updatedAt <= block.timestamp`, `answeredInRound >= roundId`, and staleness `<= maxOracleAgeSec[token]` (or global `MAX_ORACLE_AGE = 3600s`; per-feed overrides bounded to `[60s, 7 days]`).
   - Enforces two-sided circuit-breaker bounds `minAnswers[token] < price < maxAnswers[token]`; when `requireBounds == true`, both floor and ceiling must be configured (`BoundsNotConfigured`).
3. **TWAP Feed Adapters (`EthTwapFeed`, `UsdcTwapFeed`):**
   - Compute 30-minute Uniswap V3 pool TWAPs using **truthful observation timestamps** (newest pool observation timestamp, never `block.timestamp`).
   - Fail closed (`return 0`) if the TWAP diverges by more than `MAX_ANCHOR_DEVIATION_BPS = 200` bps (`2%`) from an independent Chainlink anchor (`ethUsdAnchor` / `usdcUsdAnchor`).
   - `UsdcTwapFeed` additionally enforces a hard stablecoin peg band of `[0.90 USD, 1.10 USD]`.
4. **Execution-Pool TWAP Circuit Breaker (`EswapMarginLib.checkTwap`):**
   - On every position open, compares the execution venue's `slot0` price ratio against the 18-decimal `getTwapPrice` ratio (decimal-normalized without precision truncation, anchored to the oracle denominator).
   - Reverts `TwapManipulated` if deviation exceeds `maxPriceSwingBps` (default `800` bps = `8%`, max `2000` bps = `20%`), or `TwapNotConfigured` if `requireTwapOracle == true` and feeds/slot0 are absent.

---

### 5.7 Workflow 7: Insurance Fund, Treasury Fees, Residue & Governance

1. **Yield-Bearing Insurance Fund Lifecycle:**
   - **Funding:** Funded via `seedInsuranceFund(currency, amount)`, `3%` liquidation surplus rewards, and stranded solver LP yield. Always backed 1:1 by hook-held ERC-6909 claims.
   - **Active LP Staking (`insuranceStake` / `insuranceUnstake`):** Owner can deploy up to `INSURANCE_STAKE_MAX_BPS = 5000` (`50%`) of `insuranceFund[currency]` into a centered full-range-like band (`±10 * tickSpacing`) on the registered deep standard pool. Unstaking returns principal + earned swap fees directly to `insuranceFund`.
   - **Shortfall Coverage & Bad Debt:** `insuranceCoverageBps` (default `10,000` = `100%`) bounds how much of a settlement shortfall insurance may absorb. Owner can manually offset `badDebt[currency]` using `repayBadDebt`.
   - **Withdrawal Guardrails:** `withdrawInsuranceFund` is limited to `insuranceWithdrawalCapBps` (`50%`) of current balance per call and gated by a **1-day (`INSURANCE_WITHDRAWAL_COOLDOWN`)** per-currency cooldown.
2. **Protocol Fee Collection & Residue Sweep Invariant:**
   - `withdrawProtocolFee(currency, amount)` transfers accrued `protocolFees` strictly to `treasury`.
   - `sweepResidue(currency, to, amount)` is hard-capped at:
     $$\text{sweepableResidue} = \text{heldReserve} - (\text{totalCollateral} + \text{insuranceFund} + \text{insuranceStaked} + \text{protocolFees})$$
     ensuring even a compromised owner key cannot extract user collateral, insurance backing, or unpaid fee reserves.
3. **Timelocked Governance & Emergency Controls:**
   - **Mandatory Timelock:** `EswapTimelock` (and OZ `TimelockController`) enforces a minimum delay (`>= 1 hour`, `48 hours` in production) and a `14-day` `GRACE_PERIOD` on all hook owner actions (`queue` -> wait -> `execute` or `cancel`). Only `emergencyPause(bool)` executes immediately without delay.
   - **Bounded Emergency Pause:** Each continuous pause window auto-expires after `MAX_PAUSE_DURATION = 72 hours` anchored to `firstPauseTimestamp`, preventing an attacker from extending a pause indefinitely via unpause/re-pause toggles. Only opens are paused; closes, liquidations, and rebalances remain live.
   - **Two-Step Ownership & One-Shot Rails:** Ownership transfers on `EswapMarginHook`, `EswapRouter`, `EswapRouterExt`, and `PriceFeed` require two steps (`transferOwnership`/`acceptOwnership`). `EswapRouter.setTrustedHook` and `setRouterExt` are one-shot immutable once set.

---

## 6. Key Protocol Invariants & Security Boundaries

| Invariant | Mechanism Enforcing It |
| --- | --- |
| **No Unbacked Claims / Delta Netting** | Uniswap V4 `PoolManager` requires all transient deltas to net to zero at unlock exit; collateral ERC-6909 claims are minted only against settled swaps and are non-transferable (`_isCollateralTokenId`). |
| **No Owner Extraction of User/Insurance Funds** | `sweepResidue` subtracts `totalCollateral + insuranceFund + insuranceStaked + protocolFees`; `_burnableClaims` protects fees & insurance during LP unwinds; `payoutCreditsTotal` protects deferred payouts from being spent by transient settlement. |
| **Solver Seniority & Consent** | Solvers are paid before trader residual on close/liquidation; third parties cannot draw a solver's wallet allowance (must use pre-funded borrow escrow); only one solver can back a position. |
| **Zero-Interest / No-Time-Decay Carry** | Debt tracks `principal + accumulatedYield` (where `accumulatedYield` is initialized to 0 and LP fees come exclusively from AMM swap volume, never from time-accrued trader interest). |
| **Liveness Under Adversity** | Traders can always exit via `closePosition` without oracle dependence; failed transfers fall back to pull-based `payoutCredits`; oracle outages degrade `isLiquidatable` to cached marks + `500` bps circuit breaker rather than disabling liquidations; uncovered shortfalls book `badDebt` rather than reverting closes/liquidations. |
| **Strict Hook & Venue Pinning** | `EswapRouter` pins `trustedHook` once, rejects hooked standard pools (`hooks != address(0)`), and enforces exact match with `hook.standardPoolKeys(poolId)`. |

---

## 7. Legacy V3 Architecture (`src/`) vs. Production V4 (`src/v4/`)

For reference when navigating the repository, the older V3 implementation in `src/` differs fundamentally from the active V4 system in `src/v4/`:

| Dimension | Legacy Eswap V3 (`src/`) | Production Eswap V4 (`src/v4/`) |
| --- | --- | --- |
| **DEX Substrate** | Uniswap V3 (`UniswapV3Helper.sol`, `PriceFeedL1.sol`) | Uniswap V4 Singleton + Hooks (`EswapMarginHook`, `PoolManager`) + External Aggregators |
| **Source of Leverage Capital** | Protocol-owned ERC-4626 vaults (`LiquidityPool.sol`, `LiquidityPoolFactory.sol`), capped at `maxBorrowRatio` (`80%` default, `90%` max) | Off-chain Solvers (`EswapRouter` borrow escrow / registered solvers / CoW / Fusion / UniswapX / ERC-7683) — zero protocol lending vaults |
| **Position Representation** | Transferable ERC-721 NFT (`Positions.sol`, `UNIMAX`), indexed by `posId` | Hook-tracked `Position` struct per `(PoolId, trader)` + non-transferable ERC-6909 collateral claims |
| **Entry Point & Fee Config** | `Market.sol` + `FeeManager.sol` (including `defaultPositionLifeTime` / block expiry) | `EswapRouter.sol` + `EswapRouterExt.sol` + `EswapMarginHook.sol` (no position expiration lifetime) |
| **Collateral Idle State** | Held passively in `Positions.sol` / V3 spot output | Rehypothecated (90%) into single-sided concentrated V4 LP bands earning yield for the financing solver |
| **Governance & Risk Controls** | `Ownable` + `Pausable` | 48h `EswapTimelock` / `TimelockController`, 72h capped emergency pause, OI caps, TWAP circuit breakers, oracle-floored liquidations, partial liquidations, non-reverting `payoutCredits` |
