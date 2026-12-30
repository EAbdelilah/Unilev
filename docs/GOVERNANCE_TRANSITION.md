# Governance Transition Notes (EOA -> 2-of-3 Safe -> Timelock)

Target: no single EOA can configure or pause the protocol, while day-to-day
operations stay fast.

## Current state (deployment defaults)

| Role | Holder at deploy | Notes |
|---|---|---|
| Hook owner | deployer EOA | owner setters, `setEmergencyPause`, `setConfig` |
| Router owner | deployer EOA | Ownable2Step |
| PositionNFT owner | deployer EOA | Ownable |
| SolverVaultFactory owner | deployer EOA | Ownable2Step |
| SolverVault owner | factory owner (deployer EOA) | Ownable2Step |
| Treasury (`ConfigParams.treasury`) | `TREASURY` env or deployer | receives protocol fees |
| Vault reporter | deployer EOA (per the signed-off V5 risk doc) | `isReporter` |
| Vault borrower | V5 router | `isBorrower` |

## Target model

1. **Ops Safe (2-of-3)** - signers on hardware wallets, geographically and
   organisationally separated. Holds the reporter role, treasury funds, keeper
   funding and emergency-pause authority.
2. **Timelock** (e.g. `EswapTimelock`, admin = the Safe) - owns the hook, router,
   NFT, vault factory and vault. Every configuration change is queued with a
   delay (24-72h) and is publicly visible before it executes.

Small protocols sometimes use the Safe directly (no timelock) for speed; the
trade-off is that a 2-of-3 compromise is immediate. With the timelock, an
attacker also needs to wait out the delay while the team can cancel.

## Transition steps

1. Deploy the 2-of-3 Safe (Gnosis Safe on Base) and record its address.
2. Deploy (or reuse) the timelock with `admin = Safe`; record
   `V5_TIMELOCK_ADDRESS`.
3. Run `PostDeployV5` (from the deployer):
   - `vault.setBorrower(V5_ROUTER_ADDRESS, true)`
   - reporter wiring (deployer first, then ops)
   - 1 USDC seed deposit
   - `setConfig({treasury: timelock, ...unchanged})`
   - `transferOwnership(timelock)` on hook, router, NFT, vault, factory
4. The timelock (through the Safe) calls `acceptOwnership()` on every
   Ownable2Step contract: hook, router, vault, vault factory. The NFT is
   single-step Ownable, so its transfer is already effective.
5. Verify on chain:
   ```
   cast call <hook>   "owner()(address)"   --rpc-url $BASE_RPC_URL
   cast call <router> "owner()(address)"   --rpc-url $BASE_RPC_URL
   cast call <vault>  "owner()(address)"   --rpc-url $BASE_RPC_URL
   cast call <factory> "owner()(address)"  --rpc-url $BASE_RPC_URL
   cast call <nft>    "owner()(address)"   --rpc-url $BASE_RPC_URL
   ```
   Every answer must be the timelock; no EOA may remain owner or pendingOwner.
6. Move the reporter role from the deployer EOA to the ops Safe once the vault
   has been monitored for a while.

## Emergency model

- `setEmergencyPause(true)` blocks NEW OPENS only; close, liquidation,
  rebalance and claims stay live (V5 behavior).
- The pause auto-expires after at most 72h (`pauseExpiry`), so a compromised
  owner cannot freeze opens indefinitely.
- The keeper and the solver rails keep working during a pause; legacy V4
  positions settle on V4 contracts.

## Key handling rules

- No production admin key in `.env` on a laptop once the Safe owns everything.
- Keeper/deployer hot keys hold gas only, never ownership.
- Test the full ownership transfer on a fork before broadcasting.
