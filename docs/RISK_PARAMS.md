# Mainnet Risk Parameters (V5) - Confirm Before Launch

This is an operator checklist. Values must be confirmed on-chain (timelock/multisig owner).

## Core safety
| Parameter | Where | Recommended / Required | Setter / Check |
|---|---|---|---|
| Owner/admin | Hook/Router/RouterExt | `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036` (multisig/timelock), no EOA | `owner()` / `acceptOwnership()` |
| Treasury | Hook | multisig treasury (same or dedicated) | `setConfig(...)` / `treasury()` |
| TWAP oracle required | Hook | `true` | `setConfig.requireTwapOracle` / `requireTwapOracle()` |
| Emergency pause | Hook | `false` at launch; runbook ready | pause controls / `emergencyPaused()` |

## Economic / risk
| Parameter | Default in code (verify) | Launch guidance | Notes |
|---|---:|---|---|
| `reserveFactor` (bps) | set via config (script default 50 = 0.50%) | confirm explicitly | protocol fee to treasury path |
| `insuranceCoverageBps` | 10000 (script default) | confirm explicitly | bad-debt/insurance behavior |
| `maxPriceSwingBps` | 800 (script default) | conservative for thin pairs | limits manipulation/swing impact |
| `defaultMaxLeverage` | 5 | start low (2-5) on mainnet canary | per-pool override via `setMaxLeverageForPool` |
| `minCollateralUsd` | contract-configured | set >= dust threshold (e.g. $10-$100) | blocks dust/grief positions |
| `LIQUIDATION_REWARD_BPS` | 300 (3%, **code constant**) | accept or change code+redeploy | not runtime-configurable |
| `spotSwapFeeBps` (1x spot, `EswapRouterExt`) | 5 (0.05%), hard cap 100 (1.00%) | keep 5 bps at launch | owner-only `setSpotSwapFee(feeBps, treasury)`; fee paid in input token to `spotFeeTreasury` (`0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`) |
| Borrow token allowlist | owner-configured | allowlist only vetted tokens | avoid fee-on-transfer/weird ERC20s unless audited |
| Oracle staleness / TWAP window | oracle-specific | Chainlink staleness + TWAP required | set feeds via price feed config; verify freshness |

## Caps / rollout
- Start with **caps**: low max leverage, limited allowlisted pairs/tokens, conservative collateral floor.
- Enable JIT/trigger/atomic features only after audit + small-canary validation.
- Monitor: pause trigger, liquidation backlog, bad debt/insurance fund delta, oracle freshness, keeper health.

## Verification commands
```powershell
$env:V4_HOOK_ADDRESS="0x..."
$env:V4_ROUTER_ADDRESS="0x..."
$env:V4_ROUTER_EXT_ADDRESS="0x..."
$env:TIMELOCK_ADMIN="0xE7D59A5D58332c31CBFa10c728cF2042c94c7036"
forge script scripts/VerifyV5Config.s.sol:VerifyV5Config --rpc-url $env:BASE_RPC_URL
```
Also manually verify on Basescan: owner/treasury/reserveFactor/requireTwapOracle/insuranceCoverageBps/emergencyPaused.
