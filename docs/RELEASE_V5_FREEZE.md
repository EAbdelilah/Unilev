# V5 Release Freeze Manifest

Date: 2026-12-31 (local)
Source branch (dirty): fix/v4-margin-trading-761692692537931785-10136473420863544148
Source HEAD: 968ff4a

## Status
- **Clean release commit created:** branch `release/v5-hardening-rc1`, tag `v5.0.0-rc1` (see final hash recorded in main worktree manifest).
- Release commit contains only intended V5 hardening/ops/frontend/deploy-script files (no unrelated dirty worktree changes, no `lib/v4-core` submodule pointer change).
- Full tests (exact dirty tree before freeze): `forge test --via-ir -j 2` => **116 suites, 589 passed, 0 failed, 34 skipped (623 tests)**.

## Dirty working tree (at freeze time)
- M .env.example
- M dashboard/VERCEL_ENV_VARS.txt
- M dashboard/next.config.mjs
- M docs/OPS_RUNBOOK.md
- M javascript/update-dashboard.js
- m lib/v4-core (submodule pointer dirty)
- M src/v4/test/EswapAtomicMarginHardeningTest.t.sol
- ?? deployments/
- ?? docs/DEPLOYMENTS.md
- ?? docs/RISK_DISCLOSURE.md
- ?? docs/RISK_PARAMS.md
- ?? docs/TERMS_OF_USE.md
- ?? ops/
- ?? scripts/DeployV5Base.s.sol
- ?? scripts/PostDeployV5.s.sol
- ?? scripts/VerifyV5Config.s.sol
- ?? scripts/v4/ConfigureV4Revenue.s.sol

## Build artifacts
- Default profile (`forge build --via-ir`, optimizer_runs=200, out=`out/`): built.
- Deploy profile (`FOUNDRY_PROFILE=deploy forge build --via-ir`, optimizer_runs=1, out=`out-deploy/`): built.

## Key artifact hashes (SHA256)
| Contract | Profile | Bytes | SHA256 | Path |
|---|---|---:|---|---|
| EswapMarginHook | out (runs=200) | 384049 | 12253A8BD013713228926A7F0CB01C462F3C117D47AEB1B94131E1C52FBA4EC0 | out/EswapMarginHook.sol/EswapMarginHook.json |
| EswapMarginHook | out-deploy (runs=1) | 380213 | CBD7E2531AE5EFFECFB9CA683EB3FD9D5AA95342070B5E566F54BA2579C66A14 | out-deploy/EswapMarginHook.sol/EswapMarginHook.json |
| EswapRouter | out (runs=200) | 312950 | D84D64D608AE914A7F5C6B16FF5C11412CB7B8DD3EECE1F3DA4E04E26CE1873D | out/EswapRouter.sol/EswapRouter.json |
| EswapRouter | out-deploy (runs=1) | 309011 | B45E8CB975DEE94371B972FCBAED178FF101B6A69E2DCDEB2AC1F30EC71A83B5 | out-deploy/EswapRouter.sol/EswapRouter.json |
| EswapRouterExt | out (runs=200) | 241692 | CE23ED1C728E2BF2E01C2A29D72F9E282A8F75E241FBD198B71D693D687E5CFB | out/EswapRouterExt.sol/EswapRouterExt.json |
| EswapRouterExt | out-deploy (runs=1) | 240265 | 4FDA1F39D0D42582FFFC9659F7F03D9FF2AE360F8D231233F306E718739D095F | out-deploy/EswapRouterExt.sol/EswapRouterExt.json |
| EswapMarginHookLogic | out (runs=200) | 315720 | B0E5202026F520180A0910569673F2E795757C5A7ADB96B22493C4F07C867335 | out/EswapMarginHookLogic.sol/EswapMarginHookLogic.json |
| EswapMarginHookLogic | out-deploy (runs=1) | 311746 | DA08C28763133F11635514707A1C5E48EE91ED8B42BB66CF62A587A16291D12B | out-deploy/EswapMarginHookLogic.sol/EswapMarginHookLogic.json |
| EswapMarginHookLogic2 | out (runs=200) | 302066 | F18759B6FAE59516995C3D6F6B359A0E4B31B3C7E675D1EDEA8A38AE7F9528AE | out/EswapMarginHookLogic2.sol/EswapMarginHookLogic2.json |
| EswapMarginHookLogic2 | out-deploy (runs=1) | 300526 | 3A1526F1B5474E3F45C1B2C08121D680A9AC2D342BD697D85D110470BE71CE52 | out-deploy/EswapMarginHookLogic2.sol/EswapMarginHookLogic2.json |
| EswapLeverageQuoter | out (runs=200) | 65642 | 12F28C13C9CD679F3CDD7E28FFAE7202CA546449031DD0D063F1C4CA77472C0B | out/EswapLeverageQuoter.sol/EswapLeverageQuoter.json |
| EswapLeverageQuoter | out-deploy (runs=1) | 65507 | 70EABC3B32BDA5057A5D4DE4F69D6FEB73369C3E74536B48CB7DB382A1F03113 | out-deploy/EswapLeverageQuoter.sol/EswapLeverageQuoter.json |
| PriceFeed | out (runs=200) | 49907 | EA36A009578879FB26557CDF2D13341BBB928BCF3EC037DBE97E6AFDCC82416B | out/PriceFeed.sol/PriceFeed.json |
| PriceFeed | out-deploy (runs=1) | 49859 | 1496B9A047CC3D25312A9AEA74AFDBFB39B68FAB0F992A036421E1552371B7DF | out-deploy/PriceFeed.sol/PriceFeed.json |

## To create a clean release commit/tag (manual, review scope first)
```bash
# Review changes, then commit only intended release files (do NOT blindly add unrelated dirty files).
git add <release-files>
git commit -m "release: v5 hardening + ops/frontend readiness"
git tag -a v5.0.0-rc1 -m "Eswap V5 RC1 (hardened, tests green)"
git rev-parse HEAD
```

## Verification
```bash
forge test --via-ir -j 2
forge build --via-ir
FOUNDRY_PROFILE=deploy forge build --via-ir
```

