# V5 Mainnet Deployment (Base) - Public Addresses

> Fill this file after deployment. This is the source of truth for frontend/SDK/ops wiring.

## Network
- Chain: Base mainnet (8453)
- Release commit: `<git-commit>`
- Deployment date: `<YYYY-MM-DD>`
- Governance/timelock admin: `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`

## Core Contracts
| Component | Address | Notes |
|---|---|---|
| PoolManager (canonical v4) | `0x498581fF718922c3f8e6A244956aF099B2652b2b` | Base canonical |
| EswapMarginHook (V5) | `0x...` | |
| EswapRouter | `0x...` | |
| EswapRouterExt | `0x...` | |
| EswapLeverageQuoter | `0x...` | |
| PriceFeed / Oracle | `0x...` | |
| FlashVault | `0x...` | |
| LiquidationKeeper | `0x...` | |
| CoW Settlement | `0x...` | if enabled |
| Timelock / Admin | `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036` | |

## Config (verify on-chain)
- `treasury()`: `0x...`
- `owner()`: `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`
- `reserveFactor()`: `<bps>`
- `requireTwapOracle()`: `true`
- `insuranceCoverageBps()`: `<bps>`
- `emergencyPaused()`: `false` (expected at launch)
- `LIQUIDATION_REWARD_BPS`: `300` (code constant)

## Publish checklist
1. Run `forge test --via-ir -j 2` (green) on the release commit.
2. Deploy hardened V5 bytecode; record addresses.
3. Run `scripts/PostDeployV5.s.sol` (timelock/multisig).
4. Run `scripts/VerifyV5Config.s.sol`.
5. Sync addresses to `ops/deployments.json` (`node ops/sync-from-deploy.js ...`).
6. Sync dashboard env/ABIs (`node javascript/update-dashboard.js`) using a private `.env` containing the V5 addresses.
7. Publish this file (sanitized) + ABIs + audit report in public repo.
