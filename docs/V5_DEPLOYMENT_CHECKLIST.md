# V5 Deployment Checklist (frozen for the audit candidate)

Status: REHEARSED on a Base fork (pre-fee-model build). Not executed on-chain.
Sources: commit `54fef24` (on top of `v5-audit-candidate` `899044c`), plus the
uncommitted fee-model/gas round (`docs/V5_FEE_MODEL.md`). **Re-mine the salt,
re-run the dry-run and update the rehearsal addresses below before broadcasting
the fee-model build.**

## 0. Preconditions (all must be true)

- [ ] External audit completed; no open critical/high findings.
- [ ] `forge test --via-ir` green and `FOUNDRY_PROFILE=v5 forge test --via-ir -vv` green on the deploy tag.
- [ ] Invariant campaign green (`FOUNDRY_INVARIANT_RUNS=1000 FOUNDRY_INVARIANT_DEPTH=200`).
- [ ] Vault sign-off recorded (`docs/V5_VAULT_RISK.md`).
- [ ] `HOOK_SALT` mined for the EXACT deploy build (see section 2).
- [ ] A stable, archive-capable `BASE_RPC_URL` and a funded deployer key are configured.
- [ ] Two reviewers available to sign section 7.

## 1. Environment variables

| Variable | Purpose |
|---|---|
| `PRIVATE_KEY` | deployer (also the temporary vault reporter) |
| `BASE_RPC_URL` | Base RPC for the fork/dry-run and broadcast |
| `PRICE_FEED_ADDRESS` | existing V4/V5 price feed on Base |
| `HOOK_SALT` | mined salt (section 2) |
| `TREASURY` (optional) | defaults to the deployer |
| `SOLVER_ADDRESS` (optional) | defaults to the deployer |
| `RESERVE_FACTOR`, `MAX_PRICE_SWING_BPS`, `DEFAULT_MAX_LEVERAGE`, `REQUIRE_TWAP_ORACLE`, `MIN_COLLATERAL_USD` (optional) | hook config defaults |
| `V5_TIMELOCK_ADDRESS` | required; receives vault treasury + ownership (MUST NOT be deployer EOA) |
| `V5_VAULT_REPORTER` (optional) | extra vault reporter (defaults deployer; router is always added) |
| `V5_VAULT_PROFIT_SHARE_BPS` (optional) | default 1000 (10% mudarabah share, cap 5000) |
| `V5_VAULT_INSTANT_WITHDRAW_FEE_BPS` (optional) | default 10 (0.10% ujrah, cap 500) |
| `V5_HOOK_SOLVER_FEE_SHARE_BPS` (optional) | default 5000 (solver share of open fee + close profit fee, cap 10000) |
| `V5_ROUTER_EXT_ADDRESS` | required for hardening; RouterExt allowlist/ownership |
| `V5_ENFORCE_BORROW_TOKEN_ALLOWLIST` (optional) | default true; RouterExt fail-closed allowlist |
| `V5_REQUIRE_TWAP_ORACLE` (optional) | default true; must remain true in production |
| `V5_EXTRA_ALLOWED_BORROW_TOKEN` (optional) | additional allowlisted borrow token (e.g. WETH) |

## 2. Mine the hook salt (same build as the deploy)

`HOOK_SALT` depends on the compiled initcode (metadata hash) and the logic addresses,
so it must be mined with the same profile and source as the deployment:

```
FOUNDRY_PROFILE=deploy forge script scripts/v4/DeployV5Base.s.sol:DeployV5Base --sig "mine()"
```

Rehearsal result (this candidate):
- logic2 `0xAc747c9577df350763c4Eeb613ca103BF8915e11`
- logic3 `0x709a22340B426e84634b69FE73C4640e63DAeB93`
- logic1 `0x26D2D50c4547a2F328c8C69D91dEaA32784B0B50`
- tries 208,784
- `HOOK_SALT=0x0000000000000000000000000000000000000000000000000000000000032f90`
- expected hook `0xeB19E8c92aB1153866490ea108d68676A652D0c8`

NOTE: re-mine if any source or compiler setting changes after this point.

## 3. Dry-run (no broadcast)

```
FOUNDRY_PROFILE=deploy forge script scripts/v4/DeployV5Base.s.sol:DeployV5Base \
  --fork-url $BASE_RPC_URL
```

Rehearsal result: SUCCESS (log: `legacy_test`-independent `dryrun.log`, gas estimate
55,479,251). Emitted addresses:

| Name | Address |
|---|---|
| Hook (CREATE2, deterministic) | `0xeB19E8c92aB1153866490ea108d68676A652D0c8` |
| Router | `0xC0A8566a5292807327882612F322b95B553F579b` |
| RouterExt | `0x1e3003a685Ba44BDD83C1A48d961574bfd79A767` |
| LiquidationKeeper | `0x5fF0A42B94de071d991aB94E2FdC1fb242239ac9` |
| PositionNFT | `0x56cbD4368e6AB730A3762f8E7a9D95B3563E913f` |
| SolverVaultFactory | `0x5f64C088ff4Aa7D30D3d7030D2ca50B27b112953` |
| SolverVault (USDC) | `0x9412B5C028D43708844A516dD1117AA338dF70F7` |
| LeverageAdapter | `0x77938a501aD01b629F15286019866202081b0652` |
| LeverageQuoter | `0x0cD6EddBB12B2dfE894Ad5f028D8A101EC642ec9` |
| CoW Settlement | `0xc74B9d478766c2BeBf102722348fa50b84332Bed` |
| Settlement | `0xD00110DdF0C57d938514EcBfF011263805D116d1` |
| PriceFeed | `0x91d75C7f750510C04516fC4dcEB5737E5B170c02` |
| PoolId | `0x3bb841d9be1457504f2322712821eb9e924fef351a4d05eff293f5ef891a49a2` |

Only the hook address is CREATE2-deterministic. Every other address depends on the
deployer nonce at the fork block, so record them from the dry-run log of the exact
broadcast preparation. All `V5_*` env names are emitted by `_summary`.

## 4. Broadcast

```
FOUNDRY_PROFILE=deploy forge script scripts/v4/DeployV5Base.s.sol:DeployV5Base \
  --fork-url $BASE_RPC_URL --broadcast --verify
```

- [ ] Hook address equals the mined address.
- [ ] Every `V5_*` line captured in `.env` (keep V4 entries).
- [ ] Basescan verification succeeded for all contracts.

## 5. Post-deploy configuration

- [ ] `hook.setPositionNft(positionNFT)` (already done by the script) and `positionNFT.setHook(hook)`.
- [ ] `vault.setBorrower(V5_ROUTER_ADDRESS, true)`.
- [ ] `vault.setReporter(V5_ROUTER_ADDRESS, true)` (required: router attributes principal + realized profit).
- [ ] `vault.setReporter(deployer, true)` then `setReporter(opsMultisig, true)` and revoke the EOA before scaling.
- [ ] `vault.setTreasury(V5_TIMELOCK_ADDRESS)`, `vault.setProfitShareBps(1000)`, `vault.setInstantWithdrawFeeBps(10)` (done by `PostDeployV5`).
- [ ] `hook.setSolverFeeShareBps(5000)` (done by `PostDeployV5`).
- [ ] 1 USDC seed deposit; verify `totalAssets`, share price and `maxWithdraw`.
- [ ] Hook config: authorized pools, standard pool keys, base currencies, OI caps, TWAP requirement, min collateral.
- [ ] Run PostDeployV5.s.sol: enforces TWAP oracle, sets borrow-token allowlist (fail-closed) for vault asset (+ extra), configures treasury/fees, initiates ownership transfer to timelock.
- [ ] Run VerifyV5Config.s.sol: must pass (owner/treasury==timelock, TWAP required, allowlist enforced, vault asset allowlisted).
- [ ] Solver whitelist / notional caps; insurance seeding.
- [ ] Settlement rail fees: verify all four rails default to `protocolFeeBps == 0` and `feeRecipient == deployer`; enable only after launch (`setProtocolFeeBps` <= 100 + `setFeeRecipient`).
- [ ] Relay env: `RELAY_NETTING_FEE_BPS` / `RELAY_NETTING_REBATE_BPS` default 0 (rebate <= fee, both <= 100); set only if charging netting.
- [ ] `node javascript/update-dashboard.js`; point the dashboard at V5.

## 6. Ownership

- [ ] Transfer hook / router / routerExt / vault-factory / vault / settlement-rail / keeper / adapter / quoter ownership to the timelock (Ownable2Step requires timelock `acceptOwnership()`).
- [ ] Verify `owner()` on every contract; no EOA retains admin rights (including deployer). Verify borrow-token allowlist enforcement is ON.
- [ ] Verify `vault.treasury() == timelock`, `hook.solverFeeShareBps() == 5000`, and fee events for the initial config.

## 7. Abort / rollback criteria

Abort before broadcast if: hook address mismatch, any test red, salt stale, RPC unstable,
or a reviewer finds a delta between the audited tag and the deploy source.
After broadcast, V5 is pausable (opens only) and V4 remains operational - a failed
launch never strands V4 settlement.

## 8. Fork migration test (CI endpoint)

`EswapV5WindDownForkTest` needs `BASE_RPC_URL` and `V4_HOOK_ADDRESS`. It pauses the
live V4 hook as its owner on a fork, asserts close/liquidation are not pause-gated,
and restores state. In this environment the user's `BASE_RPC_URL` worked; CI must
provide a stable archive-capable endpoint (documented as a deployment secret).

## 9. Reviewer sign-off

| Reviewer | Scope | Signature |
|---|---|---|
| pending | dry-run log vs checklist | |
| pending | env/ownership/config | |
