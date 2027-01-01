# V5 Release Freeze Manifest (RC2)

Date: 2027-01-01 (local)
Base release: `release/v5-hardening-rc1` (`af66b2f`, tag `v5.0.0-rc1`)
Release commit: `release/v5-hardening-rc2`, tag `v5.0.0-rc2`

## Status
- **Clean release commit:** rc2 = rc1 + 1x spot swap/intents + `EswapRouterExtLib` extraction + fresh V5 deploy path + spot tests/ABI sync/docs/ops monitoring.
- No unrelated dirty worktree files, no `lib/v4-core` submodule pointer change, no secrets.
- Tests on the exact rc2 source tree (partitioned `--via-ir -j 2` compilation of all 110 test files to avoid single-shot solc OOM):
  **635 passed, 0 failed, 43 skipped (678 total tests)**, plus `EswapSpotSwapTest.t.sol` 19/19 passing.
- Deploy profile sizes (all under EIP-170 24,576 B):
  `EswapMarginHook` 24,126 B, `EswapRouter` 23,959 B, `EswapRouterExt` 22,275 B,
  `EswapMarginHookLogic2` 24,140 B, `EswapMarginLib` 3,631 B, `EswapRouterExtLib` 3,205 B.
- Default profile (`optimizer_runs=200`): `EswapMarginHook` 24,750 B (**-174 B over EIP-170**, known B1); **use `FOUNDRY_PROFILE=deploy` for any deployment**.

## RC2 delta from RC1
- `src/v4/EswapRouterExt.sol`: 1x spot (`spotSwapExactInput`, `quoteSpotExactInput`, `fillSpotIntent`, `setSpotSwapFee`, `hashSpotIntent`, `usedSpotIntentNonce`), custom errors, native refund/payout routing, ECDSA/ERC-1271, nonce/deadline/slippage/pause/FoT guards; `EswapRouterExtLib` extracted to stay under EIP-170.
- `src/v4/test/EswapSpotSwapTest.t.sol`: 19 functional/adversarial spot and intent tests.
- `scripts/DeployV5Libraries.s.sol` + `scripts/DeployV5Fresh.s.sol`: two-stage fresh deploy with deterministic CREATE2 `EswapMarginLib` (`0x22a72b3053b476fFaFF1203c6EA794AC46eCE736`) and `EswapRouterExtLib` (`0x1213A85d40101049f7ad5EbA39088b56AF54ff6f`), hook salt mining, 1x spot fee/treasury (5 bps / `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`), 2-step ownership handoff.
- `scripts/v4/HookMiner.sol`, `scripts/v4/mine-hook-salt.cjs` (replaces ESM-broken `.js`).
- `dashboard/src/abis/*.json`: synced from current artifacts via `node javascript/update-dashboard.js`; dashboard production build passes.
- `docs/V5_SPOT_INTEGRATION.md`, `docs/OPS_RUNBOOK.md`, `docs/RISK_PARAMS.md`, `ops/monitor.js`, `ops/.env.example`.

## Key artifact hashes (SHA256, unlinked artifacts)
| Contract | Profile | Bytes | SHA256 | Path |
|---|---|---:|---|---|
| EswapMarginHook | out-deploy (runs=1) | 380213 | CBD7E2531AE5EFFECFB9CA683EB3FD9D5AA95342070B5E566F54BA2579C66A14 | out-deploy/EswapMarginHook.sol/EswapMarginHook.json |
| EswapRouter | out-deploy (runs=1) | 309011 | B45E8CB975DEE94371B972FCBAED178FF101B6A69E2DCDEB2AC1F30EC71A83B5 | out-deploy/EswapRouter.sol/EswapRouter.json |
| EswapRouterExt | out-deploy (runs=1) | 279385 | AEC83F6C6B8507D9A24A61995C2B10D56E49ABFFB3FE0D1DC6C7EAB35F579C3F | out-deploy/EswapRouterExt.sol/EswapRouterExt.json |
| EswapRouterExtLib | out-deploy (runs=1) | 61903 | EA8269C6E33548C744BC9147DC6A521D72618243EA55FEA8E2C0995E54F1F71D | out-deploy/EswapRouterExt.sol/EswapRouterExtLib.json |
| EswapMarginHookLogic | out-deploy (runs=1) | 311746 | DA08C28763133F11635514707A1C5E48EE91ED8B42BB66CF62A587A16291D12B | out-deploy/EswapMarginHookLogic.sol/EswapMarginHookLogic.json |
| EswapMarginHookLogic2 | out-deploy (runs=1) | 300526 | 3A1526F1B5474E3F45C1B2C08121D680A9AC2D342BD697D85D110470BE71CE52 | out-deploy/EswapMarginHookLogic2.sol/EswapMarginHookLogic2.json |
| EswapMarginLib | out-deploy (runs=1) | 44976 | 83437EE5AB59E5BCD58F4A08457903CE18EBE2277EDA3F037586F0E65F284C49 | out-deploy/EswapMarginLib.sol/EswapMarginLib.json |
| EswapLeverageQuoter | out-deploy (runs=1) | 65507 | 70EABC3B32BDA5057A5D4DE4F69D6FEB73369C3E74536B48CB7DB382A1F03113 | out-deploy/EswapLeverageQuoter.sol/EswapLeverageQuoter.json |
| PriceFeed | out-deploy (runs=1) | 49859 | 1496B9A047CC3D25312A9AEA74AFDBFB39B68FAB0F992A036421E1552371B7DF | out-deploy/PriceFeed.sol/PriceFeed.json |

## Deploy commands (two-stage; exact library flags)
```bash
# Stage 1: predeploy libraries WITHOUT --libraries (metadata hash changes otherwise)
FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Libraries.s.sol:DeployV5Libraries \
  --rpc-url "$BASE_RPC_URL"

# Stage 2: protocol deploy linked to the predeployed libraries
# (clear stale HOOK_SALT in .env / env: export HOOK_SALT=0x000...0 to auto-mine,
#  or set a salt mined for the actual deployer EOA via scripts/v4/mine-hook-salt.cjs)
FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Fresh.s.sol:DeployV5Fresh \
  --libraries 'src/v4/EswapMarginLib.sol:EswapMarginLib:0x22a72b3053b476fFaFF1203c6EA794AC46eCE736' \
  --libraries 'src/v4/EswapRouterExt.sol:EswapRouterExtLib:0x1213A85d40101049f7ad5EbA39088b56AF54ff6f' \
  --rpc-url "$BASE_RPC_URL"
```
Add `--broadcast --verify` only after funding the deployer EOA, setting `DEPLOYER_PRIVATE_KEY`, `HOOK_SALT`, `TIMELOCK_ADMIN`, and completing the external audit.

## Verification
```bash
forge test --via-ir -j 2
FOUNDRY_PROFILE=deploy forge build --sizes --skip "scripts/**" --skip "script/**"
node javascript/update-dashboard.js --selftest
```
