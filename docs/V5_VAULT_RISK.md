# V5 Solver Credit Vault - parameter risk review

This document is the explicit risk record for the ERC-4626 solver credit vault
(`EswapSolverVault`) and its factory. It states the current parameters, why they
were chosen, the residual risks, and what the protocol owner must decide before
production.

## Parameters

| Parameter | Value | Where |
|---|---|---|
| `liquidityReserveBps` | 2000 (20% of total assets) | `EswapSolverVault` |
| New-borrow ceiling | `cash - reserve` (`availableToBorrow`) | `EswapSolverVault` |
| Immediate-withdraw ceiling | `cash - reserve` (`availableLiquidity`) | `EswapSolverVault` |
| Withdrawal queue | FIFO, share-escrowed, cancellable | `EswapSolverVault` |
| Borrow key | one receivable per `positionId` (`ExistingReceivable`) | `EswapSolverVault` |
| Interest | none (V5 has no continuous borrow interest) | design |
| Mudarabah profit share | `profitShareBps = 1000` (10% of realized profit to treasury) | `EswapSolverVault` |
| Instant-withdraw `ujrah` | `instantWithdrawFeeBps = 10` (0.10% on `withdraw`/`redeem`) | `EswapSolverVault` |
| Treasury | initial owner; `PostDeployV5` sets timelock | `EswapSolverVault` |
| Share decimals offset | 3 (1000x virtual shares) | `_decimalsOffset` |
| Vault owner | factory owner (deployer / timelock) | `EswapSolverVaultFactory` |

## Why these defaults

- **20% reserve**: keeps a buffer for queue processing and redemptions while the
  book is partly lent out. Higher reserve = smoother exits, lower capital
  efficiency; lower reserve = more exits blocked behind the queue.
- **FIFO queue**: deterministic and fair (first requestor first served) and it
  cannot be reordered by a later, larger redeemer. It trades exit latency for
  fairness when liquidity is lent out.
- **No borrow interest**: V5 deliberately has 0% continuous borrow interest; the
  solver is compensated through the protocol-fee share (`solverFeeShareBps`),
  not through vault interest.
- **Face-value receivables**: NAV = cash + outstanding principal. Realised
  shortfall reduces NAV (`realizeShortfall`), so losses are borne by share
  holders pro rata instead of being hidden.
- **`_decimalsOffset = 3`**: mitigates the well-known ERC-4626 inflation attack
  (attacker donates assets to dilute the first depositor's shares). This is the
  OpenZeppelin-recommended mitigation.
- **Mudarabah profit share (10%)**: profit-contingent only. The protocol
  (mudarib) takes 10% of realized financing profit reported explicitly through
  `attributeProfit` by an authorized reporter (amount bound to actual
  settlement; not inferred from a raw vault-wide balance delta). LPs keep 90%
  as NAV growth. Zero on losses. Capped at 50% (`5000 bps`) by
  `setProfitShareBps`; 0% disables it.
- **Instant-withdraw `ujrah` (0.10%)**: a service fee for immediate liquidity,
  not a charge for time. Taken only from the receiver's assets on
  `withdraw`/`redeem`; FIFO queued redemptions are exempt. Capped at 5%
  (`500 bps`); 0% disables it. `treasury` receives both streams and cannot be
  set to the zero address.

## Residual risks and mitigations

1. **Credit risk on receivables** - a position can close with a shortfall (bad
   debt). The receivable is only reduced by `realizeShortfall`, which is a
   reporter action. Mitigation: the router attributes repayments automatically
   on close/liquidation, and the owner must monitor and call `realizeShortfall`
   for uncovered losses. NAV overstates until that call is made.
2. **Withdrawal liveness** - while most assets are lent, redemptions wait in the
   FIFO queue. Mitigation: 20% reserve, cancellable requests, and the fact that
   borrows are bounded by cash minus reserve.
3. **Borrower trust** - `isBorrower` accounts (the router) can move liquidity.
   Mitigation: only the router should be a borrower, and the router only draws
   for a position opened with the vault as solver and with a recorded
   receivable.
4. **Reporter trust** - `isReporter` accounts can realize shortfalls (reduce
   NAV) and attribute realized profit (`attributeProfit`, which assumes the
   profit tokens are already in the vault and transfers the mudarib share to
   `treasury`). The router is a reporter for settlement repayment attribution
   (capped to owed principal). Profit attribution is an explicit reporter action
   with an amount bound to the actual settlement (never inferred from a raw
   vault-wide balance delta); only router/deployer (bootstrap)/ops multisig
   should be reporters. `attributeProfit` requires
   `positionPrincipal[positionId] == 0`, so profit cannot be attributed as
   principal and the LP/mudarib split is conservation-preserving.
5. **Treasury trust** - `treasury` receives profit share and instant-withdraw
   fees. Default is the initial owner; `PostDeployV5` sets it to the timelock
   and `setTreasury` rejects zero.
5. **Oracle dependence** - share value itself is not oracle-priced, but the
   router's attribution depends on the hook settlement amounts, which are
   oracle-bounded. A stale oracle delays settlement (hook circuit-breaker),
   not vault accounting.
7. **ERC-4626 edge cases** - donation-based share-price manipulation is
   mitigated by the decimals offset; the first deposit should still be seeded
   by the protocol.

## Owner sign-off (DECIDED)

Recorded with the protocol owner. These are the signed-off values.

- [x] **Reserve**: `liquidityReserveBps = 2000` (20%) for the USDC vault - the
      contract default, no `setLiquidityReserveBps` call needed.
- [x] **Extra borrow cap**: none. `availableToBorrow = cash - reserve` remains
      the only lending limit.
- [x] **Shortfall reporting**: ops multisig reports uncovered losses with
      `realizeShortfall` within **24 hours** of a bad-debt event; NAV is
      corrected on that schedule.
- [x] **Initial seed**: **1 USDC** for the first mainnet deployment, to confirm
      the share math on-chain before scaling. Increase after verification.
- [x] **isReporter**: **deployer EOA** for the first deployment (fastest path);
      MUST be moved to the ops multisig before scaling deposits.
- [x] **isBorrower**: only the V5 router.
- [x] **Profit share**: `profitShareBps = 1000` (10% mudarabah share to
      treasury).
- [x] **Instant-withdraw `ujrah`**: `instantWithdrawFeeBps = 10` (0.10%);
      queued redemption exempt.
- [x] **Treasury**: timelock address (`setTreasury(timelock)` in
      `PostDeployV5`).
- [x] **Router as reporter**: enabled in `PostDeployV5` so realized profit is
      attributed automatically after principal.

## Exact deploy parameters

| Item | Value |
|---|---|
| Vault asset | Base USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| `liquidityReserveBps` | 2000 (default, unchanged) |
| Extra borrow cap | none |
| `isBorrower` | V5 router address (`V5_ROUTER_ADDRESS`) |
| `isReporter` | V5 router + deployer EOA (migrate deployer to ops multisig) |
| `profitShareBps` | 1000 (10%, default) |
| `instantWithdrawFeeBps` | 10 (0.10%, default) |
| `treasury` | timelock address (`V5_TIMELOCK_ADDRESS`) |
| Seed deposit | 1 USDC (1_000_000 units) from the deployer, after `setBorrower`/`setReporter` |
| Shortfall SLA | 24h, ops multisig |
| Ownership | factory/vault owner = timelock (post-deploy transfer) |

## Post-deploy actions (tracked in the deployment checklist)

- [ ] `setBorrower(V5_ROUTER_ADDRESS, true)`
- [ ] `setReporter(V5_ROUTER_ADDRESS, true)` (router attributes principal + profit)
- [ ] `setReporter(deployer, true)` then `setReporter(opsMultisig, true)` + revoke the EOA before scaling
- [ ] `setTreasury(V5_TIMELOCK_ADDRESS)`, `setProfitShareBps(1000)`, `setInstantWithdrawFeeBps(10)` (done by `PostDeployV5`)
- [ ] 1 USDC seed deposit and share-price sanity check
- [ ] Transfer factory/vault ownership to the timelock
- [ ] Wire monitoring for NAV, receivables, queue depth, realized losses, `totalProfitAttributed`, `totalProtocolProfitShare` and treasury inflows
