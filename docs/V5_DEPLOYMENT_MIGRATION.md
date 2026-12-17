# V5 Deployment / Migration / Wind-down

## Model

- V5 is a **new deployment** (new addresses). Do not mutate V4 storage in place.
- Keep V4 live for **close/liquidation** until all legacy V4 positions/liabilities are settled.
- After V5 is deployed and verified, wind down V4 opens.

## V5 deploy

1. Deploy price feed (if needed): existing v4 price-feed flow.
2. Mine hook salt / deploy V5 stack:
   - `scripts/v4/DeployV5Base.s.sol` (`DeployV5Base`)
   - Deploys hook+logic+router stack, `EswapPositionNFT` (wired via `setPositionNft`), and `EswapSolverVaultFactory` + USDC `EswapSolverVault` (ERC-4626).
3. Record emitted `V5_*` addresses in `.env` (keep existing V4 addresses).
4. Run `node javascript/update-dashboard.js`.

## V4 wind-down (legacy)

Run only after V5 is ready:

- `scripts/v4/WindDownV4.s.sol` with `V4_HOOK_ADDRESS=<legacy hook>`
- Calls `setEmergencyPause(true)` on legacy V4 hook.
- Expected effect: **new opens paused**, **close/liquidation remain operational** for legacy position settlement.

## V5 config notes

- Solver fee share: `solverFeeShareBps` default 5000 (50%), cap 10000, owner-settable (`setSolverFeeShareBps`).
- Solver credit vaults: one ERC-4626 vault per debt asset via `EswapSolverVaultFactory`; default `liquidityReserveBps=2000` (20%), FIFO withdrawal queue when liquidity unavailable.
- Position IDs: V5 uses monotonic `positionId` + `EswapPositionNFT` ownership (not trader/pool keyed positions).

## Solver Credit Vault integration (router)

- Borrow: on the multi-pool open path the router draws the borrow leg from a solver vault when the named solver is a vault for that token and has authorized the router (`vault.borrow(positionId, amount, router)`). The position is registered before funding so the receivable is keyed by its real `positionId`. Wallet/`erc20BorrowEscrow` funding remains the fallback.
- Consent: a vault solver is the lender, so the wallet-draw consent gate does not require escrow for it.
- Repayment: the close callback snapshots the vault asset balance before the close and attributes the inflow to the position receivable afterwards (`attributeRepayment`, clamped to the outstanding principal), keeping vault NAV consistent.
- Attribution also runs on the full and partial liquidation branches.
- The `LendingIntent` validation, signature check and replay ledger moved to `EswapRouterExt` (`swapWithIntent` there, `openIntent` on the router) to create EIP-170 headroom. Router runtime is now 23,968 bytes (limit 24,576); `EswapRouterExt` is 20,476; the hook is 24,359 (217 bytes of headroom).

## Verification status

- Legacy suite: `forge test --via-ir` -> 590 passed, 0 failed, 36 skipped (fork-gated).
- V5 profile: `FOUNDRY_PROFILE=v5 forge test --via-ir -vv` -> 9 passed.
- Fork wind-down proof: `EswapV5WindDownForkTest` pauses the live V4 hook on a Base fork as its owner and asserts close/liquidation are not pause-gated (restores state). Skips without `BASE_RPC_URL`/`V4_HOOK_ADDRESS`.
- Dashboard ABIs: synced via `node javascript/update-dashboard.js --abis-only` (env-file generation is skipped until a V5 deployment exists).
- Static analysis: `forge lint` run (remaining production findings are code-size notes, not security warnings; real warnings are in legacy test files). Slither is not available in this environment (no Python).
- Deployment dry-run: `forge script scripts/v4/WindDownV4.s.sol --fork-url <base>` simulates correctly and reverts `NotOwner()` because the configured key is not the legacy hook owner - it must be run by the owner/timelock. A full `DeployV5Base` dry-run needs a freshly mined `HOOK_SALT` for the V5 initcode.

## Implementation notes (Step 3)

- Positions are keyed by a monotonic `positionId`; `latestPositionId[poolId][trader]` is a convenience pointer, never the source of truth.
- `positionEpoch` is monotonic: an epoch is never reused, so settlement's "position still open" check and trigger-order replay protection stay sound across close/reopen.
- `positionPoolKeys[poolId]` records the key a position was actually opened with, so accounting-only pools (no registered standard execution pool) can be valued, closed and liquidated by `positionId`.
- Rehypothecation is removed: `deployCollateral` is a no-op, no LP band is deployed, and `rebalancePosition` only re-validates. Collateral stays in the hook.
- The solver's protocol-fee share is reserved out of sweepable residue (`solverFeesReserved`) so it can never be swept before it is claimed.
