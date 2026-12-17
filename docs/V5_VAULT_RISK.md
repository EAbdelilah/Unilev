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
   NAV). Only governance/ops addresses should be reporters.
5. **Oracle dependence** - share value itself is not oracle-priced, but the
   router's attribution depends on the hook settlement amounts, which are
   oracle-bounded. A stale oracle delays settlement (hook circuit-breaker),
   not vault accounting.
6. **ERC-4626 edge cases** - donation-based share-price manipulation is
   mitigated by the decimals offset; the first deposit should still be seeded
   by the protocol.

## Owner sign-off checklist

Before production the owner must explicitly decide/confirm:

- [ ] Reserve percentage (default 20%) for each debt asset.
- [ ] Whether a per-solver or per-vault borrow cap is needed in addition to the
      reserve (currently none beyond `availableToBorrow`).
- [ ] Initial deposit seeding (recommended before accepting deposits).
- [ ] `isBorrower` set only for the V5 router; `isReporter` set only for the
      ops/timelock address.
- [ ] `realizeShortfall` operational policy (who reports, SLA, disclosure).
- [ ] Vault ownership transferred from the deployer to the timelock.
