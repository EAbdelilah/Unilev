# Eswap V4 — Full Self-Audit (2026-12-03)

**Target:** `src/v4/` at the current working tree (HEAD-equivalent to the 2026-11-11 Base redeploy).
**Method:** manual adversarial static review of every v4 contract, cross-checked against `lib/v4-core/src/PoolManager.sol` and the existing findings registers (`AGGREGATOR_SOLVER_READINESS.md`, `security_audit_report_v4_new.md`, `MAINNET_PROOF.md`).

**Line references:** the line numbers in the finding descriptions below refer to the **pre-fix** tree the review was performed on. The *Remediation status* table describes the current working tree.
**Status:** engineering self-review. This is **not** a third-party audit and cannot be used as one. No named firm, no signature, no public report, no independent reviewer.

## Verdict

The previous claim in `AGGREGATOR_SOLVER_READINESS.md` that there is "no fund-siphoning path" is **not true at the reviewed tree**. There was one Critical fund-siphoning primitive reachable from every open path, plus two High authorization gaps (all three are fixed in the working tree — see *Remediation status* below). Everything else is robust: the fee math, oracle bounds, CEI ordering, partial-liquidation accounting, and the N-01..N-05 remediations all check out.

Severity summary:

| ID | Severity | Title |
|---|---|---|
| **C-01** | **Critical** | Unvalidated `params.key.hooks` mints the full position collateral — including the solver's borrowed leg — to an attacker-chosen address |
| **H-01** | High | `_multiPoolOpen` omits the `thirdPartyDraw` consent gate that exists in the single-pool path |
| **H-02** | High | UniswapX / 1inch-Fusion settlements pull margin from an arbitrary `p.trader` with no signature or executor gate |
| M-01 | Medium | Hook ownership transfer is single-step; a typo permanently bricks governance |
| M-02 | Medium | CoW settlement can finance the trader's margin from the solver with no on-chain repayment of that leg |
| M-03 | Low | `EswapSettlement.fill` accepts fabricated `orderId`/`originData` with no proof of origin |
| M-04 | Low | Deploy scripts reference stale constructor signatures; `scripts/` is outside the Foundry compile path |
| M-05 | Low | `EswapCoWSettlement.fillOrders` discards failure reasons; the documented `Failure` event does not exist |
| M-06 | Info | Legacy `PriceFeed.setPriceFeed(token, feed)` bypasses the decimals cross-check |

## Remediation status (working tree, post-audit)

| ID | Status | What changed |
|---|---|---|
| **C-01** | **Fixed** | `EswapRouter` now has an owner-settable-once `trustedHook`. `_requireTrustedHook()` runs at the top of every open path (`_swapCallback`, `_multiPoolOpen`, `_aggregatorPrefill`, `_aggregatorSettle`, `_multiPoolOpenAggregator`). Every open therefore requires `params.key.hooks == trustedHook`, so the ERC-6909 claim can only be minted to the real hook. Both the multi-pool and aggregator paths additionally require `params.standardPoolKey.hooks == address(0)`. **Deployment note:** `setTrustedHook(hook)` must be called once by the router owner after deployment; until then every open reverts `HookMismatch`. |
| **H-01** | **Fixed** | `_multiPoolOpen` and `_aggregatorPrefill` now take the initiator identity and mirror the single-pool `thirdPartyDraw` gate: a solver's wallet/allowance is only drawn when the solver itself is the caller (`refundRecipient == params.solver`). Any other initiator must fully bond the borrow in `erc20BorrowEscrow`. The one exception is a governance-whitelisted settlement (`settlementWhitelist`), which is trusted to have already bound `params.solver` to its caller (CoW `fillOrder` requires `params.solver == msg.sender`; `fillOrders` binds every batch entry to `msg.sender` before the self-call); a whitelisted settlement is therefore treated as solver-consented. Fixed the latent callback bug where `msg.sender` (the PoolManager inside the callback) was compared against the solver. |
| **H-02** | **Fixed** | Both inventory settlements (`EswapUniswapXSettlement`, `EswapOneInchFusionSettlement`) now require an EIP-712 trader-signed `FillParams` whenever `msg.sender != trader`, with a per-trader nonce. The digest binds **every** field of both `PoolKey`s (currencies, fee, tickSpacing, hooks) plus margin/leverage/minAmountOut/deadline/nonce. |
| **M-01** | **Fixed** | `transferOwnership` is now two-step (`pendingOwner` + `acceptOwnership`) in the hook logic, with the new slot appended at the tail of both `EswapMarginHookLogicStorage` and the hook mirror. `acceptOwnership` is allowlisted through the hook fallback. **Not live until the hook is redeployed** — the deployed Base hook is pre-M-01 single-step bytecode, so the runbook below keeps the single-step path for it. |
| **M-05** | **Fixed** | `EswapCoWSettlement.fillOrders` emits `OrderFillFailed(index, selector)` for both the non-caller skip and every caught revert; `_selectorOf` extracts the selector from the revert payload. |
| **M-06** | **Fixed** | The legacy 2-arg `PriceFeed.setPriceFeed` now rejects a live feed whose `decimals()` cannot be read instead of silently defaulting to 8. The 8-decimal default is retained only for codeless placeholders and feeds that explicitly report 0. |
| M-02 | Accepted (design) | CoW solver-financed margin remains an off-chain claim on the CoW batch, as documented. Solvers integrating that route must treat the margin leg as unsecured. |
| M-03 | Accepted (design) | `EswapSettlement.fill` remains permissionless and does not prove cross-chain origin. The filler funds the notional, `claimRepayment` is pro-rata over receipts, and the position slot is the only griefing surface. Revisit if ERC-7683 fills become a paid product. |
| M-04 | Open (documented) | `scripts/` is outside the Foundry compile path and its settlement constructors are stale (4-arg vs the current 1-arg `EswapRouter`). They were updated only to add the mandatory `setTrustedHook` call; do not run them until the constructor drift is fixed. |

Regression coverage: `src/v4/test/AuditSelfFindingsRegression.t.sol` asserts that an attacker-chosen `params.key.hooks` reverts before any token moves (C-01) and that a third party naming a whitelisted solver is rejected unless the solver bonds the borrow in escrow (H-01). `EswapIntentSolverTest.t.sol` covers both the third-party rejection and the solver-as-caller case, and `EswapCoWSettlementTest.t.sol` covers the whitelisted-settlement exemption. `PermissionlessFusionUniswapXTest.t.sol` exercises the signed-fill path for H-02.

---

## C-01 — Critical: arbitrary `params.key.hooks` receives the collateral claim

**Location**

- `src/v4/EswapRouter.sol`: `_multiPoolOpen()` L918+, specifically the `IEswapHook(params.key.hooks).registerMarginOpen(...)` at L1052 and `manager.mint(address(params.key.hooks), ..., outputAmount)` at L1069 (native variant L1064); `_aggregatorSettle()` L1284+, mint at L1302.
- Reachable from every open entrypoint: `swapMultiPool` L445, `swapMultiPoolFor` L451, `swapMultiPoolForSolverFunded` L468, `swapMultiPoolForAggregator` L515, `swapWithIntent` L576, and the settlement wrappers (`EswapSettlement.fill`, `EswapCoWSettlement._fillOrder`, `EswapUniswapXSettlement.fill`, `EswapOneInchFusionSettlement.fill`).

**Precondition**

1. Any address that can call a router open entrypoint (all of them are public / permissionless-relayable).
2. Some solver with either `erc20BorrowEscrow[token] >= borrowAmount` **or** `registeredSolvers[solver] == true` plus a standing ERC-20 allowance to the router. `solverNotionalCap` defaults to `0` = unlimited, so it does not bind.
3. The attacker supplies only `marginAmount`.

**Root cause**

In the multi-pool and aggregator models the physical fill happens on `params.standardPoolKey`, while `params.key` is used **only** for currency ordering, `toId()`, and — critically — as the destination of the ERC-6909 collateral claim. The router validates only that the two *currencies* match (L968-972). It never checks that `params.key.hooks` is the Eswap hook, that `params.key` is an authorized pool, or even that it is an initialized pool.

`IEswapHook` declares all call sites with `void` return (`EswapRouter.sol` L20-35), so calls to an EOA or to an attacker contract that returns no data succeed. The hook-side gates that would normally reject the fill (`isAuthorizedPool`, `registerSolverDebt`) run **inside `params.key.hooks`**, i.e. inside attacker code.

`PoolManager.mint` (`lib/v4-core/src/PoolManager.sol` L320-328) does not check `to`:

```solidity
function mint(address to, uint256 id, uint256 amount) external onlyWhenUnlocked {
    Currency currency = CurrencyLibrary.fromId(id);
    _accountDelta(currency, -(amount.toInt128()), msg.sender);
    _mint(to, currency.toId(), amount);
}
```

**Attack sketch**

1. `params.key = PoolKey(realBase, realQuote, fee, tickSpacing, hooks = attacker)` — this pool does not need to exist.
2. `params.standardPoolKey` = the real deep WETH/USDC pool (same currencies).
3. `params.solver` = a registered solver with a router allowance (or any address with escrow covering the borrow).
4. `leverage = 9`, `amountSpecified = -margin`, `minAmountOut = 0`, `hookData = ""` ( `_defaultHookData` fills it in).
5. The router pulls `margin` from the caller and `borrow = 8 × margin` from the solver, swaps on the deep pool, then mints the **entire** output as an ERC-6909 claim owned by `attacker`.
6. Attacker calls `manager.unlock(...)`, and inside: `manager.burn(address(this), id, amount)` (L330) then `manager.take(currency, attacker, amount)` (L289). Tokens are now in the attacker's wallet.

The real hook has no `Position`, no `SolverDebt`, and no record of the fill. The solver's escrow is decremented, or its allowance is spent, with no repayment obligation recorded anywhere.

**Impact**

Direct theft of the full borrowed leg from every solver that bonds escrow or grants a standing allowance. This voids the central security claim in the readiness report — "escrow is capitalised, not credit; default is bounded by the bond." Here the bond is spent to a caller-chosen recipient with no corresponding claim on the protocol. Also destroys the `positionSolver` senior-claim registry for those fills.

**Recommendation**

Add one router-level guard, applied in **all** open paths (including `swapWithIntent` and all settlement wrappers):

```solidity
address public immutable hook; // set in constructor
...
if (params.key.hooks != hook) revert HookMismatch();
```

The router already has exactly this guard for the *close/liquidate* side (`_requireKeyHook`, L654-655) — it was simply never applied to opens. Additionally:

- Require `params.standardPoolKey.hooks == address(0)` (a "standard" pool).
- Resolve `params.key` from a governance registry keyed by the traded pair rather than accepting it from the caller, or at minimum call a view on the real hook to assert `isAuthorizedPool[params.key.toId()]`.
- Re-derive `output` from the verified `params.key`, not the caller's raw struct.

Until C-01 is fixed, **no external solver capital should be solicited**. Any fixed router requires a redeploy plus the 48h hook-timelock `setRouterAndMinCollateralUsd` round trip already documented for F-10.

---

## H-01 — High: `_multiPoolOpen` has no `thirdPartyDraw` consent gate

**Location:** `src/v4/EswapRouter.sol` L936-962 (authorization block inside `_multiPoolOpen`), versus the correct gate in `_swapCallback` at L783-790:

```solidity
bool thirdPartyDraw = refundRecipient != params.solver;
if (params.leverage > 1 && (!registeredSolvers[params.solver] || thirdPartyDraw)) {
    if (inputNative) revert SolverNotAuthorized();
    if (erc20BorrowEscrow[params.solver][Currency.unwrap(input)] < borrowAmount) revert SolverNotAuthorized();
}
```

**Precondition:** a solver registered via `setSolverWhitelist` that has granted the router a standing ERC-20 allowance, and whose escrow does not cover the requested borrow.

**Impact:** any trader (or whitelisted executor) can name that solver as `params.solver` and have the router `safeTransferFrom` the solver's wallet for the borrow leg. The code's own comment at L782-784 states that without this gate "any trader could pull a whitelisted solver's allowance up to its cap with no consent from that solver." The margin-funder gate on `swapMultiPoolForSolverFunded` protects the *margin* leg only; it does not protect `params.solver`.

This is a real risk-injection vector even with the real hook: the forced position can be opened at an attacker-chosen `minAmountOut`, and if it later goes bad the solver absorbs the shortfall after the insurance fund's `insuranceCoverageBps` share.

**Fix:** thread the effective funder/`refundRecipient` into `_multiPoolOpen` and mirror the single-pool gate verbatim. A governance-whitelisted settlement may stand in for the solver only because it has already enforced solver consent: `EswapCoWSettlement.fillOrder` requires `params.solver == msg.sender`, and `fillOrders` binds every batch entry to `msg.sender` before its self-call. Direct traders/executors get no such exemption and must bond the borrow. A signed `LendingIntent` authorizes the **trader's** margin, not the solver's wallet, so it only lifts the whitelist check for a solver that is itself the caller and never waives the escrow requirement for a third-party draw. Fix C-01 first — with an arbitrary `key.hooks` the attacker skips the real hook entirely and H-01 becomes a subset of C-01.

---

## H-02 — High: UniswapX / Fusion settlements pull margin from an arbitrary trader

**Location:** `src/v4/EswapUniswapXSettlement.sol` `fill()` (L44-85) and `src/v4/EswapOneInchFusionSettlement.sol` `fill()` (L48-90):

```solidity
IERC20(p.marginToken).safeTransferFrom(p.trader, address(this), p.margin);
```

`p.trader` is caller-supplied. There is no signature, no `msg.sender == p.trader` check, and no per-trader executor approval — unlike `EswapLeverageAdapter._open`, which fixed this exact class of bug as "AUDIT F-02".

**Precondition:** the victim has a standing allowance to one of these settlement contracts (which is exactly what a trader must grant for the advertised integration to work).

**Impact:** any caller can spend that allowance, choosing `key`, `standardPoolKey`, `leverage`, and `minAmountOut = 0`. The caller is the solver, so the borrow comes from its own escrow, but the victim's margin is swapped at attacker-chosen terms — e.g. through a pool the attacker created with the same currencies — and the resulting position is credited to the victim and occupies the victim's single position slot. This is an unconsented, price-manipulatable spend of the victim's margin.

**Fix:** require either `msg.sender == p.trader` or a signed order binding `(trader, marginToken, margin, leverage, key, standardPoolKey, minAmountOut, deadline)` with a consumed nonce, plus the per-trader executor-approval pattern from the adapter. Also validate `p.key.hooks` against the real hook (C-01).

---

## M-01 — Medium: single-step hook ownership transfer

`EswapMarginHookLogic.transferOwnership` (L819-823) sets `owner = newOwner` immediately. There is no `pendingOwner`/`acceptOwnership`. A mistyped address or a phishing-signed call irreversibly gives away the hook — and this is the exact function used in the Safe migration. Add two-step ownership, or at minimum simulate the transaction in the Safe UI before execution.

## M-02 — Medium: CoW margin financing is not repaid on-chain

`EswapCoWSettlement._fillOrder` falls back to pulling the margin from `params.solver` when the order owner has not approved this settlement, while crediting the position to the recovered owner. At close, the hook repays only the recorded solver debt (the borrow leg), so the solver's margin financing is recovered only through the off-chain CoW batch. The code acknowledges this as `CRIT-ACT-03`. Any solver integrating this route must be made explicitly aware that the margin leg is an unsecured claim on the CoW settlement layer.

## M-03 — Low: fabricated ERC-7683 fills

`EswapSettlement.fill` accepts any `orderId` and `originData` with no signature or proof of origin. The filler funds the notional, so this is not a direct theft, but it lets anyone inflate `totalPrincipalOwed[token]` and occupy arbitrary recipients' position slots. `claimRepayment`'s pro-rata-over-receipts formula limits the economic damage, but the "origin chain" framing is not enforced on chain.

## M-04 — Low: stale deployment scripts

`scripts/DeployBase.s.sol`, `DeployUnichain.s.sol`, `DeploySettlements.s.sol`, `DeployInventorySettlers.s.sol` call `new EswapUniswapXSettlement(IReactor(reactor), IERC20(input), IERC20(output), maxFill)` and the analogous 1inch constructor, but the current contracts take a single `EswapRouter` argument. `foundry.toml` sets `src = 'src'` and there is no `script/` directory, so `scripts/` is never compiled and `forge build`/`forge test` do not catch the drift. `scripts/v4/RedeployRouterLive.s.sol` also still ends with a direct `hook.setRouterAndMinCollateralUsd(...)`, which reverts `NotOwner` because the live hook is owned by its timelock. Do not run these scripts without updating them.

## M-05 — Low: CoW batch failures are silent

`EswapCoWSettlement.fillOrders` catches every per-order revert and only returns `(count, failed)`. The comment promises a `Failure` event; no such event exists. Operators cannot diagnose a failed fill. Emit the revert reason (or at least the order UID and selector) per failure.

## M-06 — Info: legacy price-feed registration

`PriceFeed.setPriceFeed(address,address)` (L139-141) derives decimals via `_feedDecimalsOrDefault` and does not call `_assertFeedDecimals`, unlike the three-argument overload. Use only the three-argument form in production, and keep `requireBounds = true` (one-sided bounds are rejected when enabled — verified correct).

---

## Verified correct (no finding)

- Fee math: `protocolReserve = boughtAmount * protocolFeeFor(trader) / 10000`; default `reserveFactor = 10 bps`, capped at 100 bps in `setConfig`. Per-address overrides work as documented.
- `beforeSwap` gating: empty `hookData` is restricted to `sender == address(this)`; margin mode requires `sender == router`; JIT mode decodes `(bool,address,uint256)`.
- `_rehypothecationPool` returns the Uniswap standard pool, so existing AMM flow is harvested; `_distributeRehypothecation` pays only `recovered - rehypPrincipal`, and `_unwindBand` caps recovered at principal — no double count.
- N-01..N-05 are genuinely fixed: stranded yield settles + mints; `_survivingCollateral` gate present; `claimPayout` honours `payoutRedirect`; dust hack removed from `claimRepayment`; `settlementWhitelist` gate present in `swapMultiPoolForSolverFunded`.
- ERC-6909 `transfer`/`transferFrom` reject collateral token IDs, so collateral claims cannot be transferred to brick a close.
- `sweepableResidue` floors at `totalCollateral + insuranceFund + insuranceStaked + protocolFees`; `sweepResidue` is capped.
- Liquidation math: `12000 - leverage*200`, floor 10500; circuit breaker adds 500 bps consistently between the hook view and `EswapMarginLib.isLiquidatable`.
- `EswapFlashVault.pull` is restricted to `solver`/`solverRouter` with an `outstanding` ceiling; `repay` decrements it.
- `EswapSettlement.claimRepayment` is CEI-ordered, pro-rata over receipts, and `_positionStillOpen` fails closed.
- `_aggregatorPrefill` clears the exchange-proxy approval unconditionally before reverting checks, rejects `route.value != 0`, and requires `inputConsumed == notional`.
- `EswapTimelock` queue/execute/cancel logic, 14-day grace window, and 1-hour minimum delay are internally consistent.

---

## Trust and operational findings (not code)

These are the ones that actually block partners. Seven review sessions — including this one — do not close them.

| # | Issue | Status |
|---|---|---|
| F-9 | Both timelocks' `admin` is the deployer EOA `0x5186…a566`. Hook timelock `0x9aA2…138e`, router timelock `0x6793…f541`. One key can queue/execute treasury, insurance, fee and whitelist changes; `emergencyPause` bypasses the delay. | **Open** |
| — | No named third-party audit report, no scope, no signature. | **Open** |
| — | No public bug bounty. | **Open** |
| — | Live proof is a single `$40.81` notional, 2× position. No 90-day incident-free TVL history. | **Open** |
| — | Published findings register exists, but its central "no fund-siphoning path" conclusion was wrong (C-01). It has been corrected in this pass; publishing this self-audit alongside it is what makes the register credible. | **Fixed in docs** |

---

## Gnosis Safe migration runbook

`EswapTimelock.admin` is `immutable` — the two live timelocks cannot be re-pointed at a Safe. You must deploy new timelocks and transfer contract ownership to them, each behind the old 48-hour delay.

**Signer policy:** 2-of-3 is the minimum credible setup. Use two founders plus one independent signer (an auditor, a partner, or a respected community member). A 3-of-5 with two external signers is better if you can find them. A 2-of-3 made up of three founders changes nothing about the single-point-of-failure story from a counterparty's perspective.

**Step 0 — before anything else:** fix C-01 / H-01 / H-02 and redeploy the router. Otherwise you are moving governance authority over a contract that is actively drainable.

1. Deploy the Safe on Base (chainId 8453), threshold 2-of-3. Record its address as `SAFE`.
2. Deploy two new timelocks:
   - `newHookTimelock  = new EswapTimelock(HOOK,   SAFE, 172800)`
   - `newRouterTimelock = new EswapTimelock(ROUTER, SAFE, 172800)`
   - Verify `admin() == SAFE`, `hook() == HOOK/ROUTER`, `delay() == 172800`. The constructor enforces `delay >= 1 hour`.
3. **Hook — the LIVE hook is pre-M-01 bytecode, so this is SINGLE-step.** `acceptOwnership()`/`pendingOwner()` do not exist on the deployed hook; the fallback rejects both selectors (`UnsupportedFeature`). Do **not** queue an accept against it.
   - `oldHookTimelock.queue(HOOK, abi.encodeWithSignature("transferOwnership(address)", newHookTimelock), eta1)` with `eta1 >= now + 172800`; after `eta1`, `oldHookTimelock.execute(HOOK, <same data>, eta1)`. Owner moves immediately (`owner() == newHookTimelock`). Simulate it in the Safe/Tenderly first — a typo here is unrecoverable.
   - Only if you deploy a **new** hook (built from this tree, with M-01) does the two-cycle flow apply: `transferOwnership` via the old timelock, then `acceptOwnership` via the new timelock (Safe tx), 2 × 48h. A hook redeploy also means re-authorising pools, `setStandardPoolKey`, `setBaseCurrency`, `setTokenDecimals` and re-pointing the router, so do not take it on casually.
4. **Router (Ownable2Step — two 48h cycles).** `acceptOwnership()` requires `msg.sender == pendingOwner`, i.e. it must be executed **by the new timelock**, whose `admin` is the Safe.
   - **Cycle 1 (old timelock, EOA admin):** `oldRouterTimelock.queue(ROUTER, abi.encodeWithSignature("transferOwnership(address)", newRouterTimelock), eta2)` → after `eta2`, `execute`. Now `ROUTER.pendingOwner() == newRouterTimelock`.
   - **Cycle 2 (new timelock, Safe admin):** Safe tx → `newRouterTimelock.queue(ROUTER, acceptOwnership(), eta3)` → after `eta3`, Safe tx → `newRouterTimelock.execute(ROUTER, acceptOwnership(), eta3)`.
   - Verify `ROUTER.owner() == newRouterTimelock` and `ROUTER.pendingOwner() == address(0)`.
   - The hook and router handovers are independent, so they run in parallel: **hook 2 days, router 4 days**.
   - `scripts/v4/DeployTimelock.s.sol` `handover()` does cycle 1 for both and auto-detects who administers the new timelocks: if the broadcaster does (testnet), it also queues the accepts and `executeAccepts(eta)` finishes them; if the Safe does (Base mainnet), it stops after cycle 1 and logs the Safe calldata. It calls `hook.pendingOwner()` for logging, which reverts on the live pre-M-01 hook — for the live hook use the raw `oldHookTimelock.queue(transferOwnership)` path above instead.
5. **Other admin-owned contracts** can move directly to the Safe (no timelock redeploy): `PriceFeed` uses two-step `setOwner`/`acceptOwner`; `EswapLiquidationKeeper`, `EswapFlashVault`, `EswapLeverageAdapter`, `EswapSettlement`, `EswapRouterExt` (Ownable2Step), and the two inventory settlements use standard `transferOwnership`.
6. **After the handover:** all hook/router admin actions go Safe → `new*Timelock.queue` → wait 48h → `execute`. Emergency pause now requires 2-of-3 signatures; the old EOA's `emergencyPause` calls will revert because the old timelocks are no longer owners. Old timelocks are inert and need no further action.
7. Publish the Safe address, the two new timelock addresses, and the transaction hashes in `MAINNET_PROOF.md`. This is the single highest trust-per-dollar action available to you and it costs only gas plus four days of calendar time.

If you redeploy the router in Step 0, its owner is the deployer at construction (`EswapRouter` is `Ownable2Step` with no owner argument), so immediately `transferOwnership(newRouterTimelock)` in the same broadcast and let `newRouterTimelock` accept after 48h. That is ONE cycle instead of two, and it also removes the old-timelock transfer entirely. Use the hook timelock's `setRouterAndMinCollateralUsd` round trip to point the hook at it. Do not forget the one-shot `router.setTrustedHook(HOOK)` **before** pointing the hook at the new router — otherwise every open reverts `HookMismatch`.

---

## Recommended sequence

```
1. Fix C-01, H-01, H-02 in source                  (engineering, no capital)
2. Fork PoC for C-01 on Base mainnet state          (proof of the finding)
3. Redeploy router + hook router-update round trip  (48h)
4. Deploy Safe + new timelocks, migrate ownership   (48–96h)
5. Publish this audit + findings register + Safe    (free)
6. Small own-capital positions, 30–90 days          (free)
7. Bug bounty ($5k)                                 (first real spend)
8. Audit contest ($5–15k) → named public report     (the credential)
9. THEN approach solvers / Enso / agents
```

Steps 1–6 require zero capital. The reason external protocols do not trust the code today is not the code quality — it is that steps 4, 5, and 6 have not happened yet. No amount of additional self-review substitutes for them.

## Limitations of this audit

- No fork/deployed-bytecode PoC was executed in this pass; C-01 is statically confirmed against the source and `PoolManager`, but a fork reproduction should be run before public disclosure.
- No fuzzing or invariant campaign, no gas benchmark rerun, no formal verification.
- No independent reviewer, no signature, no report a counterparty can accept. This document makes the code safer and the eventual paid audit cheaper; it does not make you trustworthy to a stranger holding escrow.
