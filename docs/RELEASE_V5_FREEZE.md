# V5 Release Freeze Manifest (RC2)

Date: 2027-01-01 (local)
Base release: `release/v5-hardening-rc1` (`af66b2f`, tag `v5.0.0-rc1`)
Release commit: `release/v5-hardening-rc2` HEAD (tag `v5.0.0-rc2`, B1-closed)

## Status
- **Clean release commit:** rc2 = rc1 + 1x spot swap/intents + `EswapRouterExtLib` extraction + fresh V5 deploy path + spot tests/ABI sync/docs/ops monitoring.
- No unrelated dirty worktree files, no `lib/v4-core` submodule pointer change, no secrets.
- Tests on the exact post-B1 tree (partitioned `--via-ir -j 2`, including `Eip170SizeGuard.t.sol`):
  **644 passed, 0 failed, 43 skipped (687 total tests)**. `EswapSpotSwapTest.t.sol` 19/19 included.
- **B1 closed (default-profile EIP-170).** `[profile.default]` now uses `optimizer_runs = 1` (same as deploy), so a plain `forge build` / unprofiled `forge script` emits deployable bytecode. Guarded by `scripts/check-eip170.cjs` (Makefile `build`/`build-deploy`/`check-eip170`, CI `.github/workflows/eip170-guard.yml`) and `src/v4/test/Eip170SizeGuard.t.sol`.
- Size/artifact parity (default == deploy, runs=1, both under EIP-170 24,576 B):
  `EswapMarginHook` 24,126 B, `EswapRouter` 23,959 B, `EswapRouterExt` 22,275 B,
  `EswapMarginHookLogic2` 24,140 B, `EswapMarginLib` 3,631 B, `EswapRouterExtLib` 3,205 B.

## RC2 delta from RC1
- `src/v4/EswapRouterExt.sol`: 1x spot (`spotSwapExactInput`, `quoteSpotExactInput`, `fillSpotIntent`, `setSpotSwapFee`, `hashSpotIntent`, `usedSpotIntentNonce`), custom errors, native refund/payout routing, ECDSA/ERC-1271, nonce/deadline/slippage/pause/FoT guards; `EswapRouterExtLib` extracted to stay under EIP-170.
- `src/v4/test/EswapSpotSwapTest.t.sol`: 19 functional/adversarial spot and intent tests.
- `scripts/DeployV5Libraries.s.sol` + `scripts/DeployV5Fresh.s.sol`: two-stage fresh deploy with deterministic CREATE2 `EswapMarginLib` (`0x22a72b3053b476fFaFF1203c6EA794AC46eCE736`) and `EswapRouterExtLib` (`0x1213A85d40101049f7ad5EbA39088b56AF54ff6f`), hook salt mining, 1x spot fee/treasury (5 bps / `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036`), 2-step ownership handoff.
- `scripts/v4/HookMiner.sol`, `scripts/v4/mine-hook-salt.cjs` (replaces ESM-broken `.js`).
- `dashboard/src/abis/*.json`: synced from current artifacts via `node javascript/update-dashboard.js`; dashboard production build passes.
- `docs/V5_SPOT_INTEGRATION.md`, `docs/OPS_RUNBOOK.md`, `docs/RISK_PARAMS.md`, `ops/monitor.js`, `ops/.env.example`.
- **B1 closeout:** `foundry.toml` default `optimizer_runs=1` (matches deploy), `scripts/check-eip170.cjs`, `src/v4/test/Eip170SizeGuard.t.sol`, `.github/workflows/eip170-guard.yml`, Makefile `build`/`build-deploy`/`check-eip170` guards.
- **Pre-audit hardening (rc2+):** `scripts/DeployV5Fresh.s.sol` fails closed on unlinked/mismatched library creationCode; added `docs/AUDIT_PREP_V5_RC2.md` (scope/evidence/findings). No production contract source changes.

## Key artifact hashes (SHA256, unlinked artifacts)
| Contract | Profile | Bytes | SHA256 | Path |
|---|---|---:|---|---|
| EswapMarginHook | out-deploy (runs=1) | 380176 | FA28906130355AA585732D66B221E7A0D27606D252A302BB69F19AA86D4DBD2C | out-deploy/EswapMarginHook.sol/EswapMarginHook.json |
| EswapRouter | out-deploy (runs=1) | 309021 | FB4D1AE7B9C620A5AB28BFBE988B10DA5A74C9F15EF60592A6789AADFFC955ED | out-deploy/EswapRouter.sol/EswapRouter.json |
| EswapRouterExt | out-deploy (runs=1) | 279388 | BAE24ACC909FE8880DE9950AEA95EAEC5CA2CBCE750B68E1B1F22A1C5D5D2406 | out-deploy/EswapRouterExt.sol/EswapRouterExt.json |
| EswapRouterExtLib | out-deploy (runs=1) | 61883 | E6E2D60F84BE39DB2A7C679D6F359D09B02A4C6C93AEF4EF2C5E5117062C3557 | out-deploy/EswapRouterExt.sol/EswapRouterExtLib.json |
| EswapMarginHookLogic | out-deploy (runs=1) | 311670 | B14926384D74942370BA02129A50DBAE3545E5B06D9CAB69FD6BC5A408002D79 | out-deploy/EswapMarginHookLogic.sol/EswapMarginHookLogic.json |
| EswapMarginHookLogic2 | out-deploy (runs=1) | 300420 | F55D74A3633BF801AD3A599F51482B2C43B0CC8DF369821FE77DE942308B2299 | out-deploy/EswapMarginHookLogic2.sol/EswapMarginHookLogic2.json |
| EswapMarginLib | out-deploy (runs=1) | 44906 | 82C33F740E2564FFAE22FEEA52EC40DFC3C50964232D3121EAF32A5B1430C5D2 | out-deploy/EswapMarginLib.sol/EswapMarginLib.json |
| EswapLeverageQuoter | out-deploy (runs=1) | 65528 | 045DF6DC2C430A4C8209045D2D84EA01F626223C388054F387386D50C9B3773F | out-deploy/EswapLeverageQuoter.sol/EswapLeverageQuoter.json |
| PriceFeed | out-deploy (runs=1) | 49854 | 6E0E2FB4F37F79647D97DE9B2EB502BD411CBF94F1C0F00EBD5590FBEE9583F4 | out-deploy/PriceFeed.sol/PriceFeed.json |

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
make build          # default profile + EIP-170 guard
make build-deploy   # deploy profile + EIP-170 guard
make check-eip170   # cross-profile parity
node scripts/check-eip170.cjs
node javascript/update-dashboard.js --selftest
```
