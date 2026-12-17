# V5 Step 3 — Design Lock (positionId ERC-721 + per-position ledger)

Status: LOCKED for Step 3 implementation (V5 new deployment, clean baseline from V4 HEAD).

## Scope
- Multiple positions per trader per pool via ERC-721 `positionId` ownership.
- Per-position ledger keyed by `positionId` (not `(poolId,trader)`).
- No position-collateral rehypothecation in V5 (full collateral available for close/liquidation).
- Solver reward = percentage of protocol earnings when the position is opened (sole solver reward once rehypothecation is removed). Exact bps/value wiring is Step 4; Step 3 reserves the accounting hook point and removes rehypothecation.

Out of scope for Step 3: ERC-4626 Solver Credit Vault (Step 4+), X-series/CoW receiver-binding redesign, deployment.

## Position identity
- `positionId` is `uint256`, monotonically increasing (`nextPositionId++`, starting at 1).
- ERC-721 token `EswapPositionNFT` represents ownership. Owner of token = trader/position owner.
- Mint on successful open; burn on full close/liquidation. Partial liquidation keeps the same `positionId` and NFT.
- One `positionId` maps to exactly one pool (`poolId`) and one position record; NFT owner is the authority for trader-only actions.

## Storage (hook = authority, V5 new layout)
`Position` keyed by `positionId`:
- `poolId` (PoolId) — pool binding (explicit; prevents cross-pool confusion)
- `trader` (address) — opener/owner snapshot for events/accounting (authority is NFT owner)
- `collateralAmount` (uint256)
- `borrowedAmount` (uint256)
- `leverage` (uint8)
- `isLong` (bool)
- `liquidationSqrtPrice` (uint160) (kept; unused/zero where not applicable, same as V4)
- `tickLower`/`tickUpper` (int24)
- `liquidity` (uint128)

Mappings:
- `positions[positionId] => Position` (was `(poolId,trader)`)
- `positionSolver[positionId] => address` (was `(poolId,trader)`)
- `solverDebts[positionId][solver] => SolverDebt` (solver keyed per position; single-solver invariant preserved)
- `positionEpoch` replaced by positionId lifecycle (mint/burn) + optional per-id nonce; `TriggerOrder` binds to `positionId` (follow-up) / legacy trader-order path disabled or migrated.
- REMOVE `rehypPrincipal` (rehypothecation removed).
- `positionCollateralUSD` keyed by `positionId` (or removed if unused after refactor; keep only if needed by OI accounting).
- `isAuthorizedPool`, `standardPoolKeys`, fee/insurance/oracle config remain pool-keyed.

## Rehypothecation removal
- Remove deploy/withdraw-to-rehypothecate path (`deployCollateral`, band deploy in afterSwap/open, rehyp yield settlement on close/liquidation).
- Collateral stays as hook-held ERC-6909 claims / accounted collateral; close/liquidation unwinds from available collateral (no LP-band removal).
- `rehypPrincipal`, `rehypothecatedLiquidity`/band state and related errors/events removed or left unused only if required for compile-safe staged removal; prefer delete.

## Solver reward (Step 3 hook point)
- No rehypothecation yield. Solver reward is a protocol-fee share on open (`solverFeeShareBps`, capped, default 5000) credited to solver claim ledger; pull-claimed. (Wiring landed in Step 4; Step 3 keeps interfaces/storage ready and does not add per-position borrow interest.)

## External/API changes (breaking, V5)
- Router/hook functions that identified a position by `(key,poolId,trader)` take `positionId` (and validate owner/pool where needed).
- Views: `getPosition(positionId)`, `positionOwner(positionId)`, pool+owner enumeration/indexes as needed for UX (minimal: owner+poolId in struct + NFT enumeration).
- Trigger orders / settlement callbacks bind to `positionId` (or are explicitly migrated) — no silent trader-only binding.

## Safety invariants preserved
- `PositionAlreadyOpen` becomes irrelevant for same trader/pool (multiple allowed) but `positionId` must be single-use/live-once.
- Only authorized router/settlement paths mutate positions; NFT owner authority for close.
- Solver debt repayment still principal-first from unwind; no underflow to insurance.
- Liquidation health/partial-liquidation safety checks preserved (keyed by positionId).
- Reentrancy/CEI/TrustedHook/settlement whitelist rules unchanged.

## Migration
- New deployment only. Old V4 positions settle on V4 contracts; no storage migration.
