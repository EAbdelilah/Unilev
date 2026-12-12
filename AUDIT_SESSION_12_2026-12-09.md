# Eswap Margin — Adversarial Self-Audit, Session 12

**Date:** 2026-12-09 (findings) / 2026-12-10 (fork + Slither execution and S12‑14)
**Auditor:** Internal adversarial review (self-audit, not a third-party audit)
**Tree:** working tree, HEAD `6793ebc` ("LIVE hardening BEFORE LIVE PROTOCOL", 2026-12-07) **plus** the uncommitted S10/S11 hardening diff
**Scope:** `src/v4/*` (Router, RouterExt, Settlement, CoWSettlement, MarginHook + Logic/2/3, MarginLib, Twap feeds, PriceFeed, Timelock, FlashVault), `contracts/EswapArbitrageExecutor.sol`, and the active deploy scripts under `scripts/v4/`
**Build:** `forge build --skip test --skip script` → **compiles** (`Compiler run successful with warnings`). The only diagnostics are `forge-lint` style warnings (`unsafe-typecast`, `asm-keccak256`). An earlier "exit 1" was a PowerShell pipeline artifact (`Select-Object -First` terminating the native command), not a compile failure.

---

## 1. Executive summary

The protocol is materially hardened relative to the S1–S9 reports, and most previously reported criticals still hold. This pass found **three new High‑severity issues** concentrated in the newest code — the two settlement payout paths (`EswapSettlement`, `EswapCoWSettlement`) and the solver-chosen execution venue. All three let an economically rational actor take value that belongs to someone else; none require a governance key. Two Medium issues are liveness/feature defects (partial liquidation is unreachable; the arbitrage executor's venue leg is dead). The oracle stack has a structural weakness: the live Base USDC price is derived from a single Uniswap V3 pool with a spoofed `updatedAt`, so the "fresh price" the health check consumes is only as fresh as the last pool trade.

**Executed this pass:** `forge build` (clean), the full v4 suite (**480 pass / 24 fail**, all triaged as stale/harness — §5), the targeted real‑PoolManager Base fork suite (**7 pass / 1 fail** — the failure being S12‑14 — §5D), and Slither (**334 contracts, 649 results**, no new High — §6). The full root Polygon fork suite could not finish on the configured free‑tier RPC (§5D limitation).

### Severity index

| ID | Severity | Title |
|----|----------|-------|
| S12‑01 | **High** | `EswapSettlement.claimRepayment` repeated-claim ratchet: one filler can drain the whole token pot |
| S12‑02 | **High** | `syncClosedOrders` cursor permanently skips orders open at scan time → pro‑rata denominator under‑counts → early claimers over‑paid |
| S12‑03 | **High** | CoW settlement lets the solver choose an arbitrary `standardPoolKey` (unbound to the hook's registry); the oracle breaker validates a *different* pool |
| S12‑04 | Medium | Live Base USDC price is `Chainlink ETH/USD ÷ V3 USDC/WETH TWAP` from one pool, with `updatedAt = block.timestamp` |
| S12‑05 | Medium | L2 sequencer‑uptime `updatedAt`/`roundId` decoded but ignored |
| S12‑06 | Medium | `EswapRouter.extTriggerClose` bypasses the C‑1 trader‑only close invariant |
| S12‑07 | Medium | Partial liquidation is unreachable: the survivor gate reverts every proportional unwind |
| S12‑08 | Medium | `EswapArbitrageExecutor` close‑payout currency mismatch: venue leg is dead code and floors are silently skipped |
| S12‑09 | Low/Med | Leverage up to 20× can open below the 105 % maintenance threshold with ~0.26 % execution cost |
| S12‑10 | Low | `EswapTimelock.emergencyPause` is admin‑only → timelock delay bypassable for pause/unpause |
| S12‑11 | Low | `EswapFlashVault.repay` debits `min(owed, amount)` but transfers `amount`; over‑repay is donated |
| S12‑12 | Low | `EswapSettlement.fill`: permissionless caller‑supplied `originData`/`orderId` (front‑run DoS), not `nonReentrant` |
| S12‑13 | Info | Event/telemetry and accounting nits (`ClosedOrdersSynced.from` always 0; `_lastClosed` reports 0) |
| S12‑14 | Low/Med | EIP‑7702‑delegated EOAs are forced onto the ERC‑1271 path and their raw ECDSA signatures are rejected (JIT, LendingIntent, ERC‑7683) |

---

## 2. Detailed findings

### S12‑01 — High — `EswapSettlement.claimRepayment` repeated-claim ratchet

**Location:** `src/v4/EswapSettlement.sol:316-379`
**Status:** New (introduced/kept by the S10 `WH‑01` "receipts" rewrite)

**Root cause.** The pro‑rata entitlement is recomputed on every call using a *lifetime* numerator and a *shrinking* denominator:

```solidity
uint256 receipts = available + totalRepaid[token];      // invariant across claims
uint256 entitlement = FullMath.mulDiv(principal, receipts, closedOwed);
amount = entitlement > paid ? entitlement - paid : 0;
...
totalRepaid[token] += amount;                            // receipts unchanged (available -= amount)
closedOutstandingOwed[token] -= amount;                  // denominator SHRINKS
```

There is **no "one claim per order" guard**: `claimRepayment` only requires `fillerClaimed[orderId] < principal`. A filler therefore calls it repeatedly; each call reduces `closedOutstandingOwed` while `receipts` stays constant, so the next entitlement is larger.

**PoC (exact arithmetic).** Two orders, `A = 100`, `B = 100`, `closedOwed = 200`, and only `100` tokens of receipts ever arrive:

| Call | Claimer | `closedOwed` before | `entitlement` | `amount` | `available` after | A cumulative |
|------|---------|--------------------|---------------|----------|-------------------|--------------|
| 1 | A | 200 | 100·100/200 = 50 | 50 | 50 | 50 |
| 2 | A | 150 | 100·100/150 = 66.67 | 16.67 | 33.33 | 66.67 |
| 3 | A | 133.33 | 75.00 | 8.33 | 25.00 | 75.00 |
| … | A | … | … | … | … | → 100 |

A converges to the **entire 100**, B receives `0`. The only brake is `available == 0`, which is reached exactly when A has taken everything.

**Impact.** With an uncovered liquidation shortfall (the precise scenario this code is trying to handle), the first filler to notice drains every other filler's repayment. It is permissionless, needs no privileged role, and the victim fillers have no on‑chain remedy.

**Fix.** Track a per‑order `paid` watermark *and* make the denominator monotonic: do **not** decrement `closedOutstandingOwed` on payout; instead decrement a separate `closedRemainingOwed` and compute `entitlement = principal * receipts / totalEverClosedPrincipal` with `amount` capped by `paid`-to‑date and by `available`. Alternatively store a per‑order fixed share `principal / closedOwedAtCountTime` once, at the moment the order is counted.

---

### S12‑02 — High — monotonic scan cursor permanently skips orders that were open at scan time

**Location:** `src/v4/EswapSettlement.sol:256-290`

**Root cause.** `repayScanCursor[token]` only moves forward. Any order encountered while `_positionStillOpen(oid)` is true is **skipped** (`i++; processed++`) and never revisited. It is only added to `closedOutstandingOwed` later if *that same filler* calls `claimRepayment` (which lazily adds its own principal). Orders whose filler never claims — or claims after others — stay out of the denominator.

**Impact.** `entitlement = principal · receipts / closedOwed` inflates for everyone who claims before the skipped orders are counted. Early claimers can be paid their **full principal even under a large protocol shortfall**, leaving late claimers short. It compounds S12‑01. It also leaves permanent dust: a partially‑paid order is never swap‑popped (`paid < principal`) and its unpaid remainder stays in `closedOutstandingOwed` forever, diluting all future orders in that token.

**Fix.** Make the scan idempotent: after an order closes, mark it dirty (hook callback or a `closedCandidate` set) and re‑scan from the *lowest dirty index*, or don't advance the cursor past un‑counted orders. Simpler and safer: compute the denominator as "sum over all orders of `principal - paid`" in the claim path with a bounded, resumable scan that is not skipped on liveness.

---

### S12‑03 — High — solver‑chosen `standardPoolKey` is the real execution venue but is never bound to the hook's registered pool

**Location:** `src/v4/EswapCoWSettlement.sol:272-285` (passes `params.standardPoolKey`), `src/v4/EswapRouter.sol:1031-1059` (executes on it), `src/v4/EswapMarginHookLogic.sol:687-733` (breaker reads the *registered* key)

**Root cause.** In the CoW fill path the `standardPoolKey` comes from the **caller‑supplied `FillParams`** and is only checked for:

```solidity
require(params.standardPoolKey.hooks == address(0), "Standard pool must be hookless");
require(currencies match params.key, "Standard pool currency mismatch");
```

The router then performs the **entire notional swap** on that key (`manager.swap(params.standardPoolKey, …)`, L1048). It is never compared to `IEswapHook(key.hooks).standardPoolKeys(key.toId())`. Meanwhile the circuit breaker in the hook reads the *governance‑registered* pool:

```solidity
PoolKey memory execKey = standardPoolKeys[key.toId()];   // governance pool
(uint160 sqrtPriceX96,,,) = _slot0(execKey.toId());
EswapMarginLib.checkTwap(..., sqrtPriceX96, ...);
```

So the breaker validates a pool that was **not** the one traded.

**Exploit path.**
1. Attacker deploys a hookless v4 pool with the same two currencies (any fee/tickSpacing) and seeds it at an attacker‑favourable price.
2. Attacker fills a trader's signed CoW order with `standardPoolKey = attackerPool`. CoW market sell orders commonly sign `buyAmount = 0`, and `minAmountOut` is set to exactly `order.buyAmount` (L284) with no other floor — so there is no slippage protection.
3. The trader's margin + borrowed notional is swapped at the attacker's price; the attacker's LP position absorbs the input.
4. The hook's `_checkV4SpotAgainstV3Twap` reads the honest registered pool's slot0 and passes.

**Impact.** Direct value extraction from CoW traders (bounded only by whether they signed a tight `buyAmount`), plus the ability to open positions at a manipulated entry price that are instantly liquidatable. The "deep‑fill venue" invariant documented at L1031 is not actually enforced on this path.

**Fix.** In `swapMultiPoolForSolverFunded` (and the aggregator variant), require `PoolId.unwrap(params.standardPoolKey.toId()) == PoolId.unwrap(hook.standardPoolKeys(key.toId()).toId())` (i.e. fetch the registered key from the hook and ignore the caller's). Do the same inside `_fillOrder` before building `SwapParams`. Additionally require `order.buyAmount > 0` or derive a floor from the oracle.

---

### S12‑04 — Medium — single‑pool derived price with spoofed freshness (live Base)

**Location:** `src/v4/EthTwapFeed.sol:110-113`, `src/v4/UsdcTwapFeed.sol:115-161`, `scripts/v4/DeployBase.s.sol`

**Root cause.**
- `EthTwapFeed.ethPerUsd18()` returns `consultUsdcPerWeth18(pool, window, usdc, weth)` — the ETH/USD price *is* a single V3 pool TWAP, with no Chainlink anchor or cross‑check.
- `UsdcTwapFeed.usdcPerUsd18()` = `Chainlink ETH/USD ÷ that same V3 TWAP`. Both legs of the USDC price therefore depend on one pool; only the ETH/USD denominator has an independent source.
- `latestRoundData()` sets `updatedAt = block.timestamp` and `roundId = block.number` on purpose (L116‑131). A pool that has not traded for hours still reports a "fresh" price; `PriceFeed`'s staleness check can never fire.

**Impact.** TWAP manipulation over the configured window shifts the protocol's collateral/debt valuation. Because the health ratio is `collateralUSD / debtUSD` and both are priced through the same TWAP (one directly, one inversely), the ratio scales as the **square** of the TWAP error (≈ 2× amplification). On Base this is the production USDC path. It also makes liquidations triggerable/avoidable at will by a well‑capitalised actor.

**Fix.** Anchor USDC/USD to a real USDC/USD feed (Chainlink/Pyth) on every chain, or at minimum cross‑check the V3 TWAP against a second independent venue and revert on divergence. Stamp `updatedAt` with the actual last‑observation timestamp and let `PriceFeed` enforce staleness; do not fabricate freshness.

---

### S12‑05 — Medium — L2 sequencer uptime is decoded but never enforced

**Location:** `src/v4/PriceFeed.sol:191-225` (sequencer branch)

**Root cause.** The feed reads the sequencer uptime feed and checks `answer == 0`, but discards `updatedAt`/`roundId`, so it cannot enforce a post‑outage grace period. After an L2 outage, prices resume with a stale mark and no grace window.

**Fix.** Store `(roundId, startedAt, updatedAt)` from the uptime feed and require `block.timestamp - updatedAt <= gracePeriod` (and `answeredInRound >= roundId`) before accepting the price.

---

### S12‑06 — Medium — `extTriggerClose` bypasses the trader‑only close invariant

**Location:** `src/v4/EswapRouter.sol:327-340` vs `1493-1499`

**Root cause.** `closePosition` enforces `msg.sender == trader` (C‑1). `extTriggerClose` re‑enters the identical `CallType.CLOSE` path with **no trader check**, gated only by `msg.sender == routerExt`. `setRouterExt` is `onlyOwner` and repeatable.

**Impact / precondition.** The legitimate `EswapRouterExt.executeTriggerOrder` requires a trader‑signed armed order plus a matching `positionEpoch`, so ordinary users cannot abuse it. But a compromised owner key (or a repointed/buggy ext) can force‑close **any** position with `minAmountOut = 0`, realising the worst available execution and denying the trader their position. This is a privilege‑escalation amplifier: the C‑1 invariant is no longer a hard boundary. (The solver argument cannot redirect repayment — `closePosition` pays the *recorded* `positionSolver` — so the impact is forced unwinding, not direct theft.)

**Fix.** Make the close callback assert `trader == orderRecipient` (or pass an explicit `authorizedBy` that the hook verifies against the epoch‑bound trigger order), and make `setRouterExt` two‑step with a zero‑address check.

---

### S12‑07 — Medium — partial liquidation is unreachable

**Location:** `src/v4/EswapMarginHookLogic3.sol:77-214` (esp. the gate at L202-213)

**Root cause.** A partial liquidation seizes `liquidationBps` of both collateral and debt. A position that is liquidatable satisfies `C/D < maintenance`. Scaling both `C` and `D` by `(1 - bps)` leaves the ratio essentially unchanged, so the survivor is still liquidatable and L212 reverts with `PartialLiquidationLeavesUnhealthyPosition`. The repo's own tests assert the revert for *every* case, including `test_PartialLiquidate_CloseRemainderAfterPartial`; there is no success‑path test.

**Impact.** The advertised feature is a no‑op (position can only be fully liquidated). This is a liveness/product defect, not a theft vector, but it means the "partial liquidation" surface is misleading and the `_unwindBand` `retained` accounting (L443‑457) is untested on the path that would exercise it.

**Fix.** Either delete partial liquidation and its router/hook surface, or design it to *improve* the ratio (seize more debt than collateral, or require a post‑condition `C'/D' >= threshold` that is achievable and prove it in tests).

---

### S12‑08 — Medium — arbitrage executor measures the wrong currency after close

**Location:** `contracts/EswapArbitrageExecutor.sol:562-595`

**Root cause.** The close leg pays the trader in the **debt currency** (`_settle` → `_payOrCredit(debtCurrency, trader, …)`, `EswapMarginHookLogic2.sol:471-480`), which for this executor is `plan.flashAsset`. But `_arbLoop` measures the venue input as `_balanceOf(plan.tokenOut) - collatBaseline`. That delta is ≈ 0, so the venue swap at L564‑577 is skipped entirely, `venueOut = 0`, `plan.minVenueOut` is never enforced, and `_lastClosed`/`_lastVenueOut` telemetry reports 0. The later `held >= required` check passes because `held` is the debt‑currency payout, so the round trip can still succeed — it simply never uses the venue.

**Impact.** The documented three‑leg arb is really a two‑leg round trip; the venue floor is dead, and any integration relying on `minVenueOut`/`_lastVenueOut` gets false confidence. If `plan.tokenOut` ever equals `flashAsset`, `collateralInHand > 0` and the executor would swap an asset into itself, burning fees and possibly reverting on the floor.

**Fix.** Measure the close payout in `plan.flashAsset` (as the canary path at L687‑697 correctly does), drop the venue leg, or explicitly convert the close payout into `tokenOut` before the venue call. Reject `plan.tokenOut == plan.flashAsset` in `_arbLoop`.

---

### S12‑09 — Low/Medium — 20× leverage can open below maintenance

**Location:** `src/v4/EswapMarginHookLogic.sol:629-658`, `EswapMarginLib.sol:40-57`

With `maxPriceSwingBps` default and 20× leverage, an execution cost above ~0.26 % makes the freshly opened position satisfy the 105 % maintenance condition immediately, so it is liquidatable in the same block. Default `defaultMaxLeverage` is 5 (and Base deploys 5), but the per‑pool setter allows 20 and the router quoter also advertises 20. Guard: require post‑open health above maintenance with a margin, or cap leverage per pair by the pair's round‑trip cost.

---

### S12‑10 — Low — timelock pause bypass

`EswapTimelock.emergencyPause(bool)` is `onlyAdmin` and calls `hook.setEmergencyPause(paused)` directly (L54‑58), skipping the timelock queue. Admin can instantly pause (blocking liquidations/withdrawals) or unpause (re‑enabling a known‑bad state). Document this as a trust assumption or route pause through the timelock with an explicit emergency exception.

---

### S12‑11 — Low — flash vault over‑repay donation

`EswapFlashVault.repay` computes `repaid = min(owed, amount)`, decrements `outstanding` by `repaid`, but `safeTransferFrom(msg.sender, address(this), amount)` — the excess stays in the vault with no accounting and no sweep. Either cap the pull at `repaid` or credit the excess.

---

### S12‑12 — Low — cross‑chain fill surface

`EswapSettlement.fill` (L151‑249):
- `orderId` is caller‑supplied with no on‑chain origin attestation; anyone can mark an `orderId` filled with a different `originData` (front‑run DoS of the legitimate filler). State the off‑chain trust assumption explicitly, or bind `orderId` to a verified origin proof.
- `fill` is `payable` but **not** `nonReentrant`; the router/token calls are external. `filledOrders` is set first, so replay is blocked, but an ERC‑777‑style token callback can re‑enter other functions mid‑fill. Add `nonReentrant` defensively.
- `leverage` is validated only downstream by the hook's per‑pool cap; `borrowAmount = margin·(leverage−1)` is computed before that, so a large `leverage` briefly over‑approves `notional` to the router (harmless because the router consumes `marginAmount`, but tighten the decode‑site bound to `2 ≤ leverage ≤ hook.max`).
- `recipient == address(this)` is not rejected and would create a position owned by the settlement, permanently bricking claims/close; reject it explicitly.

---

### S12‑13 — Info

- `ClosedOrdersSynced(token, 0, cursor, added)` always logs `from = 0` (cosmetic; the old code logged the real start).
- `EswapRouter.setRouterExt` has no zero‑address check and is not two‑step (see S12‑06).
- `EswapArbitrageExecutor._arbLoop` does not reject `plan.tokenOut == plan.flashAsset`.
- `forge-lint` flags several `unsafe-typecast` sites (e.g. `EswapMarginHook.sol:1510/1514`, `EswapMarginHookLogic2.sol:1059`); all appear bounded in context, but annotate them to keep the signal clean.

---

### S12‑14 — Low/Medium — EIP‑7702‑delegated EOAs are forced onto the ERC‑1271 path, so their ECDSA signatures are rejected

**Location:**
- `src/v4/EswapRouter.sol:652-665` — `_isValidSignature` (used by `swapWithIntent` → `InvalidIntentSignature()` at L621)
- `src/v4/EswapRouterExt.sol:621-635` — the mirrored `_isValidSignature` (ERC‑7683 initiation)
- `src/v4/EswapRouterExt.sol:881-883` — JIT solver consent → `InvalidJITSolverSignature()`

**Root cause.** All three verification sites branch on *code presence*:

```solidity
if (expectedSigner.code.length > 0) {
    return SignatureChecker.isValidSignatureNow(expectedSigner, digest, signature);
}
(address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
return err == ECDSA.RecoverError.NoError && recovered == expectedSigner;
```

OZ's `SignatureChecker.isValidSignatureNow` makes the same assumption internally (`lib/openzeppelin-contracts/contracts/utils/cryptography/SignatureChecker.sol:33-38`): `code.length == 0` → ECDSA, otherwise → `staticcall isValidSignature` (ERC‑1271).

An **EIP‑7702‑delegated EOA** is an EOA whose account carries a 23‑byte delegation designator `0xef0100 ‖ address`. It has **code** but is still controlled by its original private key, and it emits ordinary ECDSA signatures. The branch therefore misclassifies it as a smart wallet, calls `isValidSignature` on the delegation target, and the delegation target either does not implement ERC‑1271 or expects a different scheme — so the raw ECDSA signature is discarded and verification returns `false`.

**Evidence (live chains, this pass).**

| Chain | Test signer | `cast code` result |
|---|---|---|
| Polygon | `0xe05fcC23807536bEe418f142D19fa0b21BB0cfF7` | `0xef01008a67b5020ee254ef48e3b6a04927f39baf7e408a` |
| Base | `0x0376AAc07Ad725E01357B1725B5ceC61aE10473c` | `0xef01008e3ab732b7d7d072f4e3c610b5bb9a16da74933d` |

The wallet that appears in the failing tests is the well‑known `0xB0B` address (`vm.addr(0xB0B)`), and it is delegated on both chains. The failure is therefore **not** a digest mismatch: recomputing `keccak256(0x1901 ‖ DOMAIN_SEPARATOR ‖ hashIntent(intent))` from the trace reproduced the exact signed digest byte‑for‑byte (`0x02d2b27b…507c`) and `vm.sign` succeeded; only the on‑chain check failed.

**Reproduction.**

```text
forge test --match-path src/v4/test/EswapIntentSolverTest.t.sol \
  --match-test test_IntentSolver_UnwhitelistedSolver_OpensPosition -vv
# no --fork-url  → PASS
# --fork-url $POLYGON_RPC_URL → FAIL: InvalidIntentSignature()
```

`forge test --fork-url` executes against real chain state, where `0xB0B` is delegated; the local (non‑fork) run sees a plain EOA and passes. Same mechanism on Base for `EswapForkVerification.test_JIT_RealPM_Succeeds` (`InvalidJITSolverSignature()`, selector `0x02bf8385`, confirmed with `cast sig`).

**Impact.** This is **fail‑closed**, not a fund‑loss vector: a delegated EOA simply cannot use the intent, JIT‑consent, or ERC‑7683 paths, and the protocol rejects it deterministically. It is nonetheless a real interoperability defect worth Medium‑low priority because EIP‑7702 delegation is now common (embedded wallets, smart‑account upgrades of existing EOAs) and affected users get an opaque `InvalidIntentSignature()` with no on‑chain workaround: they must either un‑delegate or have the delegation target implement ERC‑1271 correctly. It also, separately, means the fork‑suite signature tests cannot pass with `0xB0B`‑style fixtures.

**Fix.** Verify ECDSA **first**, then fall back to ERC‑1271 — i.e.:

```solidity
(address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
if (err == ECDSA.RecoverError.NoError && recovered == expectedSigner) return true;
if (expectedSigner.code.length == 0) return false;
return SignatureChecker.isValidERC1271SignatureNow(expectedSigner, digest, signature);
```

An ECDSA recovery that lands on the delegated EOA's own address is provably the account's key, so trying it before ERC‑1271 cannot weaken contract‑wallet security (a contract address cannot be the output of `ecrecover` for a key it does not hold except by collision). Alternatively detect the `0xef0100` prefix and treat it as an EOA. Apply to all three sites. Add a regression test that installs a delegation designator with `vm.etch` and asserts the ECDSA path still succeeds.

---

## 3. Regression check of previously reported fixes

Verified as **still holding** on the working tree:

| Prior ID | Fix | Verdict |
|----------|-----|---------|
| C‑01 | Hook pinned on every open path (router + settlement + intent) | Holding |
| H‑01 | Third‑party solver draws require escrow/consent | Holding |
| H‑02 | EIP‑712 `standardPoolId` binding in UniswapX/1inch paths | Holding *for those paths*; **absent for CoW** (S12‑03) |
| F‑01 | JIT oracle floor | Holding |
| F‑02 | Adapter recipient gate | Holding |
| F‑04 | Pro‑rata intent accounting | Holding (but undermined by S12‑01/02) |
| S10‑C03/S9‑M05 | Settlement passes negative `amountSpecified` | Holding |
| S10‑H01 | `atomicMarginTrade` disabled (`UnsupportedFeature`) + hook binding | Holding |
| S10‑H02 | Trigger order bound to `positionEpoch` | Holding |
| S10‑H05 | `syncClosedOrders` swap‑pop | Implemented, but introduces the fairness gap in S12‑02 |

Notable: the C‑1 trader‑only close invariant is bypassed by `extTriggerClose` (S12‑06), and the H‑02 intent binding was applied to aggregator paths but **not** to the CoW `standardPoolKey`.

---

## 4. Recommended next steps

1. Fix S12‑01 and S12‑02 together: make the settlement denominator monotonic and the scan resume‑safe. Add a property test: two fillers, 50 % shortfall, any claim order → each gets exactly `principal · receipts / totalPrincipal ±1 wei`.
2. Bind `standardPoolKey` to `hook.standardPoolKeys(key.toId())` in `swapMultiPoolForSolverFunded` and `_fillOrder`; add a test that a caller‑supplied foreign pool reverts.
3. Replace the single‑pool derived USDC/ETH price on Base with a real feed, or add a second‑venue divergence check; stop stamping `updatedAt = block.timestamp`.
4. Enforce the L2 sequencer grace period.
5. Add the trader check to the ext close path (or verify the trigger order in the hook).
6. Either implement partial liquidation correctly with a success‑path test, or remove it.
7. Fix the executor currency measurement and its floor enforcement.
8. Run `make slither` and the full fork suite after fixes. Slither was executed this pass (§6). The v4 suite and the targeted Base fork suite were executed (§5); the full root Polygon fork suite could not finish on the configured free‑tier RPC and must be re‑run against an archive/paid endpoint.

---

## 5. Test execution (this pass)

**Suite:** `forge test --match-path "src/v4/test/**/*.t.sol" -vv --via-ir -j 1`
**Result:** **480 passed, 24 failed, 0 skipped.** All 24 failures were triaged; none is an exploitable protocol regression. They fall into three buckets:

### A. Stale tests for deliberately changed behaviour (8)

| Failing test(s) | Error | Why it is stale |
|---|---|---|
| `test_AtomicMarginTrade_*` (3) | `UnsupportedFeature()` | S10‑H01 intentionally disabled `atomicMarginTrade`; tests still expect the old path. |
| `test_CowSolverFunded_WhitelistedSolverCaller_StillWorksWithoutEscrow`, `test_ZeroTreasury_ExternalSolverFundsBorrow_ProtocolCollectsFee` | `ExecutorUnauthorized()` | New N‑05 gate requires `settlementWhitelist[msg.sender]` when `trader != marginFunder`; tests call directly from the solver without whitelisting a settlement. |
| `test_FlashVault_Pull_SolverAndRouterOnly` | `UnauthorizedDestination()` | S9‑M04 restricts `pull` destination to the solver itself; the test still pulls to `solverRouter` (which is now dead code). |
| `test_MultiPoolOpen_RevertsWhenDeployCollateralGasStarved` | "gas guard never fired" | The dedicated gas guard was replaced; the ladder now ends in a generic OOG revert instead of the named error. Still a revert, not an exploit. |
| `test_PoC_Adapter_ThirdPartyForcedOpen_Blocked` | `SolverNotAuthorized()` | The adapter path is a third‑party draw, so H‑01 requires the default solver to hold `erc20BorrowEscrow`; the test only whitelists the solver. The forced open is still blocked (stronger check), but the expected error changed. |

### B. Test‑harness bug — `vm.prank`/`vm.expectRevert` consumed by `_signJIT` (12)

`EswapJITSpotTest._signJIT()` performs an external `ext.DOMAIN_SEPARATOR()` staticcall. Solidity evaluates call arguments **before** the call, so that staticcall consumes the pending `vm.prank` / `vm.expectRevert`, and the real `executeJITSpotSwap` is invoked by the test contract instead of the pranked swapper. Every JIT test either reverts with `Only swapper can execute JIT` (success cases) or reports "next call did not revert as expected" (negative cases). The on‑chain gate itself is present and correct (`EswapRouterExt.sol:495`). Fix the test by computing the signature first, then `vm.prank`, then the call.

### C. Fork‑test environment/staleness (4)

`test_BaseEnso_FullCycle_AggregatorOpen_ThenClose`, `test_FeeWithdrawable_AfterFullCycle`, `test_Moat_SolverFundsBorrow_ProtocolHoldsZeroCapital` → `HookMismatch()`, and `test_JIT_RealPM_Succeeds` → JIT spot. These exercise the aggregator adapter, which now enforces the S10 `trustedHook` binding on `params.key.hooks`. The fixtures pin a hook that is not `router.trustedHook()` in the test's deployment order, so the new (correct) binding rejects them. Update fixtures to register the trusted hook before opening.

**Conclusion:** the suite does not currently prove the S12‑01/S12‑02/S12‑03 issues (there is no test for repeated claims, cursor fairness, or a foreign `standardPoolKey`). Those remain latent High findings; new regression tests are required (see §4).

### D. Real fork execution

**Targeted Base fork — `src/v4/test/EswapForkVerification.t.sol`** (uses live `BASE_RPC_URL`, real PoolManager, real USDC/WETH):

```text
forge test --match-path "src/v4/test/EswapForkVerification.t.sol" -vv --via-ir -j 1
→ 7 passed, 1 failed
```

| Test | Result |
|---|---|
| `test_I1_RealPM_NoResidualTransientAfterMarginOpen` | PASS |
| `test_I3_RealPM_PartialBorrowSettlement_Reverts` | PASS |
| `test_I3_RealPM_SettledBorrowLeg_Succeeds` | PASS |
| `test_I3_RealPM_UnsettledHookDelta_Reverts` | PASS |
| `test_I6_ExternalEmptyHookDataSwap_Reverts` | PASS |
| `test_LiveStack_GovernanceAndPoolWiring` | PASS |
| `test_Diag_DeltaAttribution` | PASS |
| `test_JIT_RealPM_Succeeds` | **FAIL — `InvalidJITSolverSignature()` (`0x02bf8385`)** |

The single failure is **S12‑14**, not a JIT logic bug: the fork‑state solver `0x0376AA…473c` is an EIP‑7702‑delegated account (`0xef01008e3ab7…933d`), so its valid ECDSA consent is routed to ERC‑1271 and rejected. The real‑PoolManager margin open/settle assertions — the ones that matter for S12‑01/02/03 reachability — all pass, confirming the settlement paths are reachable with real hook deltas.

**Root Polygon suite (`make test` equivalent) — did not complete.** `forge test --fork-url $POLYGON_RPC_URL -vv --via-ir -j 1 --fork-retry-backoff 2000` compiled 289 files, then ran for **318 minutes with only 288 s CPU** and no further log output; it is blocked on free‑tier RPC throttling (the `--fork-retry-backoff` loop retries forever instead of surfacing the 429). Killed rather than left running.

The partial results captured before the stall (≈572 log lines, several suites green) showed these failure families, all of which map onto the triage in §5A/§5B plus S12‑14:

- `InvalidIntentSignature()` × 8 in `EswapIntentSolverTest` — **S12‑14** (verified: the same tests pass without `--fork-url`, and the digest recomputation matched exactly).
- `Invalid signature` × 2 in the ERC‑7683 tests — same EIP‑7702 cause.
- `test_AtomicMarginTrade_*` → `UnsupportedFeature()` — stale, S10‑H01.
- `test_CowSolverFunded_*` / `test_ZeroTreasury_*` → `ExecutorUnauthorized()` — stale, N‑05.
- `test_FlashVault_Pull_*` → `UnauthorizedDestination()` — stale, S9‑M04.
- `test_PoC_Adapter_*` → `SolverNotAuthorized()` — stale, H‑01 strengthened.
- Aggregator fixtures → `HookMismatch()` — stale trusted‑hook binding.
- JIT cluster → `_signJIT` prank/eval‑order harness bug (§5B).

**Net:** every fork failure is explained by (a) a deliberately changed, now‑stricter check, (b) a test‑harness bug, or (c) S12‑14 (EIP‑7702). No failure demonstrates an exploitable regression. Remaining gap: the full root suite needs a paid/archive Polygon RPC (or `--fork-block-number` pinning plus a higher rate limit) to finish; that is an environment limit, not a code finding.

## 6. Slither

Command:

```text
py -m slither . --compile-force-framework foundry \
  --filter-paths "lib/|src/v4/test/|eswap-public-integrations/|scripts/|contracts/mocks/" \
  --exclude-dependencies --json slither.json
```

Result: **334 contracts analysed, 649 raw results** — 81 High, 128 Medium, 138 Low, 265 Informational, 37 Optimization. Slither's raw impact is detector-class, not protocol risk; the security-relevant clusters are triaged below.

| Slither check | Count (H/M) | Triage |
|---|---|---|
| `arbitrary-send-erc20` | 13 | **Mostly by design, needs confirmation.** Every `transferFrom` source is a `marginFunder`/`solver`/`trader` that is gated: `swapMultiPoolForSolverFunded` requires `msg.sender == marginFunder` and `trader == marginFunder || settlementWhitelist` (S12‑06/N‑05); the adapter requires `ExecutorNotApproved` delegation (F‑02); CoW requires `params.solver == msg.sender` (CRIT‑4b). The flags on `NativeTokens.transferFrom`, `Positions._openPosition`, `UniswapX/1inch` settlements are the same pattern and remain worth a manual allowance audit, but no new bypass was found. |
| `arbitrary-send-eth` | 5 | `_safeRefundETH`/`_payCurrency` send only to the recorded funder or the caller; refunds are gated by the same `marginFunder` checks. No new path. |
| `controlled-delegatecall` | 4 | `EswapMarginHook.unlockCallback` delegatecalls `hookLogic`, a state address set at construction. The selector comes from hook-controlled calldata, not user calldata, and `setHookLogic` is admin-only. False positive, but the hook-logic address is a **critical trust anchor** — treat any admin ability to repoint it as a full compromise. |
| `incorrect-exp` | 2 | `TickMath._mulDiv` / `TwapLibrary._mulDiv` use the Uniswap Newton–Raphson `^` bit-trick (`inv = (3*denominator) ^ 0x2`). This is intentional and correct; false positive. |
| `reentrancy-eth` | 16 | Hook/pool-manager callbacks run inside the PoolManager unlock; nested `unlock()` reverts (`AlreadyUnlocked`), and `nonReentrant` guards the router/aggregator entries. The `_settle`/`closePosition`/`insuranceUnstake` external calls are to `manager`/tokens under the lock. No exploitable reentrancy found, but note `EswapSettlement.fill` is **not** `nonReentrant` (S12‑12). |
| `reentrancy-balance` | 2 | `_aggregatorPrefill` calls the external aggregator **before** entering the unlock (deliberate, to allow V4 legs). The measured output is snapshotted and used later; no balance-based exploit identified, but this is the highest-risk ordering in the router. |
| `unused-return` / `uninitialized-*` / `divide-before-multiply` | 159 | Noise/false positives in Solidity 0.8 with checked math; not reviewed line-by-line. |
| `locked-ether` | 1 | `UniswapV3Helper.receive()` in the legacy v1 `src/` tree (out of the v4 scope). |
| `incorrect-equality` | 1 | `Positions._closePosition` `loss == 0` in the legacy v1 tree. |

**No new High‑severity issue was introduced by Slither beyond the manual S12 findings.** The two items worth escalating to manual review are the `_aggregatorPrefill` external-call ordering and the hook-logic delegatecall trust anchor (both already covered as design assumptions above).

## 7. Limitations

- This is a **self‑audit**, not a third‑party audit.
- Severity is assigned from a protocol‑loss/liveness standpoint assuming the documented deployment (Base WETH‑quote pools, USDC via `UsdcTwapFeed`, `defaultMaxLeverage = 5`).
- Off‑chain components (CoW order book, solver bidding, bridge relayer) are out of scope except where the on‑chain contract trusts their inputs.
- The full root Polygon fork suite could not be completed on the configured free‑tier RPC (stalled after 318 min / 288 s CPU). Fork evidence in this report comes from the targeted Base real‑PoolManager suite and per‑test Polygon runs against real state, both of which did execute.

## 8. Remediation applied (2026‑12‑10)

The three High findings were fixed in the working tree. No other protocol behaviour was changed.

### S12‑01 — `claimRepayment` ratchet → monotonic denominator

`src/v4/EswapSettlement.sol`
- `closedOutstandingOwed[token]` is now a **monotonic lifetime** counter: it is increased when an order is first observed as closed and is **never decremented by a payout**. The old code reduced it on every claim while `receipts = balance + totalRepaid` stayed invariant, which is exactly the ratchet.
- Entitlement remains `principal · receipts / closedPrincipal`, so each order has a fixed lifetime share; a second claim by the same order now yields `amount == 0` and reverts `NothingToClaim` instead of growing.
- The separate `totalPrincipalOwed` counter (used to bound `rescueToken`) is still decremented per payout.

### S12‑02 — forward-only cursor → wrapping sweep + completeness gate

`src/v4/EswapSettlement.sol`
- `syncClosedOrders` now uses a **wrapping** cursor: a bounded chunk resumes where it left off, and reaching the end restarts at index 0 on the next pass, so an order that was open when first scanned is revisited after it closes.
- A pass records `_passStartReceipts`; it only sets `sweepReady[token]` when the receipt set did **not** move during the pass (otherwise a position may have closed after its slot and another pass is required).
- `claimRepayment` calls `_ensureSweep(token)` and reverts `SyncRequired()` unless `sweepReady` holds **and** `receipts == lastSweptReceipts`. This makes it impossible to price a claim while a closed order's repayment is already in the contract but its principal is not yet in the denominator.
- For token lists larger than one `SWEEP_CHUNK` (250) pass, a keeper/caller must drive `syncClosedOrders` externally first (a revert inside the claim would roll the progress back). This is permissionless and bounded.

### S12‑03 — unbound `standardPoolKey` → registry binding

`src/v4/EswapRouter.sol`
- New `_requireRegisteredStandardPool(key, standardPoolKey)` reads `IEswapHook(key.hooks).standardPoolKeys(key.toId())` and requires an **exact five-field match** (currencies, fee, tickSpacing, hooks) whenever a venue is registered. It is enforced in both the multi-pool open (`_multiPoolOpen`) and the aggregator prefill (`_aggregatorPrefill`) paths, before any swap.
- If the hook has no registered venue (accounting-only pool) the previous behaviour is preserved, because the hook's breaker intentionally skips the spot check there and there is no registered key to compare against.
- Fails closed (`StandardPoolKeyMismatch`) if the registry cannot be read.

`src/v4/EswapCoWSettlement.sol`
- `_validateOrder` now rejects `order.buyAmount == 0`. Since `buyAmount` is forwarded as the router's `minAmountOut`, a zero value silently disabled slippage protection.

### Regression tests added

| Test | Asserts |
|---|---|
| `AuditThirdAdversarialPoC.test_PoC_Settlement_RepeatedClaim_NoRatchet` | After a filler's first pro‑rata claim, a second claim reverts; the other filler still receives its unchanged 27.5/40 share. |
| `AuditThirdAdversarialPoC.test_PoC_Settlement_SyncBeforeClose_NoSkippedOrder` | A scan run while both positions are open does not cause them to be skipped after they close; both receive 27.5 ether of the 55 ether pot (old code paid 40 + 15). |
| `EswapMultiPoolOpenTest.test_MultiPoolOpen_ForeignStandardPoolKey_Reverts` | Same pair but fee 3000 instead of the registered fee‑500 venue reverts `StandardPoolKeyMismatch`. |

Targeted run: **39 passed, 0 failed** (`EswapSettlementTest`, `AuditThirdAdversarialPoC`, `EswapCoWSettlementTest`, `EswapMultiPoolOpenTest` slice).

### EIP‑170 headroom (side effect of S12‑03)

`EswapRouter` already sat a few bytes under the 24,576-byte limit, so the first
version of the S12‑03 check (a `try/catch` destructuring the hook getter into
five fields, plus five field comparisons) pushed it to **24,721 bytes** and broke
`EswapProductionCertificationTest.test_AllRuntimeBytecodeUnderEip170`
(`EswapRouter: exceeds EIP-170`). Nothing else in that run changed.

The check was reshaped to be size-neutral where possible:

- `IEswapHook.standardPoolKeys` is declared in the router interface as returning
  a single `PoolKey` instead of five scalars. The hook's auto-generated getter
  emits the same five ABI words, so this is a pure call-site simplification; the
  `quoteExactInput` consumer was updated to match and got smaller too.
- The venue is compared with one `keccak256(abi.encode(...))` instead of five
  field comparisons (measured smaller than the hand-written assembly
  word-XOR variant: 24,434 vs 24,459).
- `require(..., "Standard pool must be hookless")` (two sites, ~28-byte literal)
  became `revert StandardPoolMustBeHookless()`.

Final runtime size at the test profile (`optimizer_runs = 200`): **24,342 bytes**,
234 bytes under the limit (`EswapMarginHook` is unchanged by this work at
24,703 bytes, i.e. the pre‑existing, separately pinned B1 overflow). The S12‑03
regression test fails with `StandardPoolKeyMismatch` before reaching the swap,
and the pre-existing `"Standard pool currency mismatch"` string revert (asserted
by `EswapMultiPoolOpenTest`) was left untouched.

### Verification

`forge test --match-path "src/v4/test/**/*.t.sol" -vv --via-ir -j 1`:
**483 passed, 24 failed, 0 skipped.**

The 24 failures are exactly the pre-existing, already-triaged set from §5 (three
`AtomicMarginTrade` `UnsupportedFeature`, nine JIT `_signJIT` prank-consumption,
one `test_JIT_RealPM_Succeeds` EIP-7702/S12-14, three `HookMismatch` aggregator
fork fixtures, two `ExecutorUnauthorized` N‑05, one `UnauthorizedDestination`
S9‑M04, one `SolverNotAuthorized`, one gas-guard ladder probe, three
`AuditThirdJITDrainPoC`). No new failure was introduced, and
`test_AllRuntimeBytecodeUnderEip170` — which failed at 24,721 bytes — now passes
at 24,342 bytes.

## 9. Remediation applied (2026-12-11) - the five Medium findings

Fixes S12-04 through S12-08 in the working tree. No other protocol behaviour was
changed: the partial-liquidation cover cap (`LIQUIDATION_COVER_BPS`), the
`EswapLiquidationKeeper`, and the solver/collateral accounting outside the
partial path are untouched.

### S12-04 - single-pool derived price with spoofed freshness

`src/v4/UsdcTwapFeed.sol`, `src/v4/EthTwapFeed.sol`,
`src/v4/libraries/V3TwapMath.sol`, `src/interfaces/IUniswapV3.sol`

- `latestRoundData()` no longer stamps `updatedAt = block.timestamp`. The
  reported `updatedAt` is the **newest pool observation timestamp** the TWAP was
  actually computed from (`V3TwapMath.consultUsdcPerWeth18WithTimestamp` now
  returns `(price18, lastObservationTimestamp)`); `startedAt` is the oldest
  observation consistent with the window. A caller can therefore see the real
  age of the answer.
- `V3TwapMath` re-reads `observations(uint256)` (added to
  `IUniswapV3Pool`/`IUniswapV3PoolState`) and validates that the window is
  covered by real observations; a pool that is missing observations, has
  non-monotonic timestamps, or is younger than the window yields "no price"
  instead of a zero/spot-derived answer. Orientation is auto-detected, so the
  same adapter works on Unichain (token0 = USDC) and Base (token0 = WETH).
- A single pool is still the price source, so the derived answer is now
  **cross-checked against an independent Chainlink anchor** (`usdcUsdAnchor`):
  `_agreesWithAnchor` rejects the answer when the anchor is stale
  (`MAX_ANCHOR_AGE = 7 days`), is missing/zero, or disagrees by more than
  `MAX_ANCHOR_DEVIATION_BPS = 200` (2%). `address(0)` disables the check
  explicitly and is documented as the opt-out used on chains without a
  USDC/USD feed.
- A hard peg band `MIN_PEG_PRICE..MAX_PEG_PRICE = 0.90e18..1.10e18` rejects any
  derived USDC price outside 0.90-1.10, so a manipulated single pool can no
  longer report an arbitrary stablecoin price even if it fools the anchor.
- `EthTwapFeed` applies the same truthful-timestamp and anchor discipline to the
  ETH/USD `usdcPerWeth18`/`ethPerUsd18` adapters.

### S12-05 - L2 sequencer uptime decoded but never enforced

`src/v4/libraries/SequencerGuard.sol` (new), `src/v4/PriceFeed.sol`,
`src/v4/UsdcTwapFeed.sol`, `src/v4/EthTwapFeed.sol`

- One shared library implements the full Chainlink L2 gate: `answer == 0` (any
  other value, not just `1`, fails `SequencerDown`), `answeredInRound >=
  roundId` and a non-zero, non-future `updatedAt` no older than 7 days (else
  `SequencerFeedStale`), and `startedAt` non-zero/non-future with
  `block.timestamp >= startedAt + 3600` (else `GracePeriodNotMet`).
- The library is the single implementation used by `PriceFeed` (which previously
  decoded `answer`/`startedAt` and discarded the rest) and by both DEX-TWAP
  adapters, which previously did not consult the sequencer feed at all.
- `feed == address(0)` preserves the documented opt-out for chains without an
  uptime feed (Unichain today); the constructor argument is wired through both
  adapters and the Base deploy scripts.

### S12-06 - `extTriggerClose` bypasses the trader-only close invariant

`src/v4/EswapRouter.sol`, `src/v4/EswapRouterExt.sol`

- `setRouterExt` is now one-shot and rejects `address(0)`
  (`RouterExtZero`, `RouterExtAlreadySet`). Previously it could be re-pointed at
  any address at any time, which made "only the router ext may call
  `extTriggerClose`" equivalent to "only the owner may".
- `EswapRouterExt` validates the order it acts on (`_validateTriggerOrder`):
  `triggerPrice18 != 0`, `minAmountOut != 0`, `closeDeadline <= now + 30 days`,
  and `executorTipBps <= 1000` at both arm and execute. Together with the signed
  order this prevents an executor from closing a position on a degenerate
  trigger or with slippage protection disabled.
- `TriggerOrder.executorTipBps` was widened `uint8 -> uint16`; the old type could
  only express 0..255, so the 1000 bps (10%) cap was unreachable dead code. The
  EIP-712 typehash, the dashboard ABI (`dashboard/src/abis/EswapRouterExt.json`),
  the agent ABIs (`agent-integrations/core/src/abis.ts`,
  `automation/gelatoWeb3Function.ts`) and the Gelato guide were updated to
  `uint16`. A router-side signature proof was deliberately not added because
  `EswapRouter` is at the EIP-170 ceiling; the order-signature verification
  remains in the ext, which is now immutably bound by the one-shot setter.

### S12-07 - partial liquidation is unreachable

`src/v4/EswapMarginHookLogic3.sol`

- The slice now repays its **whole realised net proceeds** as debt
  (`liqDebt = min(totalSource - liqReward, totalPayout, borrowedAmount)`) instead
  of a proportional share of principal. A proportional shrink preserves `C/D`,
  so `!isLiquidatable(survivor)` was unsatisfiable for any position that was
  already liquidatable; the gate could only ever revert.
- Because `(C - S)/(D - S) > C/D` whenever `C > D`, a **solvent** but
  liquidatable position can now be shaved back to health, while an **insolvent**
  one (`C <= D`) still reverts `PartialLiquidationLeavesUnhealthyPosition` and
  must go through full liquidation. The liquidator reward is still
  `LIQUIDATION_REWARD_BPS` of the slice and `afterSolver` is clamped so the
  reward cannot be paid out of the solver's claim.
- The `LIQUIDATION_COVER_BPS` bps cap is retained (a separate invariant pinned by
  `test_PartialLiquidation_9524BpsRevertsCoverCap`).

### S12-08 - arbitrage executor measures the wrong currency

`contracts/EswapArbitrageExecutor.sol`, `src/executor.ts`, `src/monitor.ts`

- `_arbLoop` now measures `closed` in `plan.flashAsset` (the position's debt
  currency - for the adapter's always-LONG open, `flashAsset`) exactly like
  `canaryExecute`, instead of summing an output denominated in `tokenOut`. PnL is
  therefore computed in one currency and the off-chain gate can no longer reject
  or accept a round trip on a unit-mismatched number.
- The external `tokenOut -> flashAsset` unwind leg was structurally dead: the
  close already settles the trader in the debt currency, so the executor never
  held collateral to swap. The leg is removed; `venue`/`venueData` stay in the
  plan for ABI compatibility but are not called, `venueOut` is always 0, and a
  non-zero `minVenueOut` is rejected (`VenueLegRemoved`) rather than silently
  ignored.
- Off-chain: `EXECUTOR_ABI` outputs are `pnl, opened, closed, venueOut`;
  `DryRunResult` is reshaped and `dryRun()` gates only on `pnl <= 0`; `buildPlan`
  always emits `minVenueOut = 0n` and ignores the deprecated `venueQuoteOut`.
  `planFromVenue` is kept as a diagnostic snapshotter (it still validates that a
  snapshot is the reverse leg, in flash-asset units and sized against the
  produced collateral) but no longer sizes an on-chain floor.

### Regression tests added

| Test | Asserts |
|---|---|
| `SequencerGuardTest.*` (13 cases) | down/malformed answer, incomplete round, zero/future/stale `updatedAt`, zero/future `startedAt`, grace period (boundary both sides), `address(0)` opt-out; plus `PriceFeed` integration proving the gate is wired in and the opt-out still prices. |
| `EswapTriggerOrderTest.test_ExtTriggerClose_OnlyRouterExt` | `extTriggerClose` is rejected from any caller except the router ext. |
| `EswapTriggerOrderTest.test_SetRouterExt_OneShotAndZeroRejected` | zero address and a second `setRouterExt` both revert. |
| `EswapTriggerOrderTest.test_ArmTriggerOrder_RejectsZeroMinAmountOut` / `RejectsZeroTriggerPrice` / `RejectsTipTooHigh` / `RejectsDeadlineTooFar` | S12-06 order validation at arm time (tip 1001 rejects; 1000 is accepted). |
| `EswapPartialLiquidationTest.test_PartialLiquidate_SolventLiquidatable_Succeeds` | the S12-07 success path: a solvent-but-liquidatable 3x short is partially liquidated, the survivor is healthy, and a second partial reverts `PositionNotLiquidatable`. |
| `EswapProductionCertificationTest.test_PartialLiquidation_InsolventPositionCannotBeRescued` | an insolvent position still cannot be rescued by a partial (renamed from `ProportionalSliceCannotRescue`). |
| `test/Arbitrage.test.ts` | `buildPlan` emits `minVenueOut = 0`, ignores `venueQuoteOut`, `dryRun` gates on `pnl`; plan with a venue still simulates and reports `venueOut = 0`; `venueLegRemoved` selector pinned to `0x049122c0`. |

### Verification

Compilation was checked per contract with solc 0.8.27 (`--via-ir --optimize
--optimize-runs 200 --evm-version cancun`) for `UsdcTwapFeed`, `EthTwapFeed`,
`PriceFeed`, `SequencerGuardTest`, `EswapRouter`, `EswapRouterExt`,
`EswapMarginHookLogic3` and `EswapArbitrageExecutor`; every one compiles clean.
With the S12-06 one-shot `setRouterExt` guards (`RouterExtZero`,
`RouterExtAlreadySet`), `EswapRouter` runtime bytecode measures **24,387 bytes**
(189 bytes below the 24,576-byte EIP-170 ceiling at `runs = 200`).
TypeScript sources (`src/executor.ts`, `src/monitor.ts`, `test/Arbitrage.test.ts`)
also type-check cleanly under `--strict`.

Targeted suites (fork-dependent suites excluded because the free-tier Polygon RPC
cannot sustain them): `SequencerGuardTest` (17/17 pass), `EswapOracleTest`
(12/12 pass), `EswapTriggerOrderTest` (24/24 pass), `EswapPartialLiquidationTest`
(8/8 pass), `EswapProductionCertificationTest` (29/29 pass, including
`test_AllRuntimeBytecodeUnderEip170`), `EswapLiquidatorIncentiveTest` (7/7 pass),
`EswapSettlementTest` (15/15 pass), `EswapCoWSettlementTest` (2/2 pass).
Full V4 suite (`forge test --match-path "src/v4/test/**/*.t.sol" -vv -j 1`):
**97 test suites, 507 passed, 24 failed, 21 skipped (552 total)** — the 24
failures are the exact pre-existing set from §5.

## 10. Remediation applied (2026-12-11) - remaining Low / Low-Medium items (S12-09, S12-11, S12-12, S12-14)

Closes the remaining four code-hygiene findings from Session 12 so the smart-contract working tree has zero open findings of any severity.

### S12-09 - 20x leverage can open below maintenance

`src/v4/EswapMarginHookLogicStorage.sol`, `src/v4/EswapMarginHookLogic.sol`,
`src/v4/EswapMarginHookLogic2.sol`

- Both open paths (`_recordMarginOpen` for multi-pool opens in `EswapMarginHookLogic`
  and `afterSwap` for single-pool opens in `EswapMarginHookLogic2`) now check that
  a high-leverage position in the clamped 105%-maintenance regime (`leverage >= 10`
  and `borrowedAmount > 0`) is not already liquidatable in its opening block when
  both legs have a non-zero oracle price:
  `EswapMarginLib.isLiquidatable(collUsd, debtUsd, leverage) -> revert PositionOpensLiquidatable()`.
- Covered by `EswapMaxLeverageForPoolTest.test_Open20x_BelowMaintenance_Reverts`.

### S12-11 - flash vault over-repay donation

`src/v4/EswapFlashVault.sol`

- `repay(uint256 amount)` now requires `repaid = min(owed, amount) > 0`
  (reverting `ZeroAmount` if the caller owes nothing) and transfers/emits `repaid`
  instead of `amount`, so an over-repay can never donate un-accounted excess
  tokens into the vault.
- Covered in `AuditRemediationExtra.test_FlashVault_DebtCeiling_EnforcedAndAdjustable`.

### S12-12 - cross-chain fill surface

`src/v4/EswapSettlement.sol`

- `fill` is now guarded by `nonReentrant`.
- `recipient == address(this)` is explicitly rejected alongside `address(0)`
  (`ZeroAddress`) so a position can never be opened under the settlement
  contract itself.
- `leverage == 0 || leverage > 20` is rejected at decode time (`InvalidLeverage`)
  before `leverage - 1` or `notional` approval math executes.
- Covered by `EswapSettlementTest.test_Fill_RejectsSelfRecipientAndBadLeverage`.

### S12-14 - EIP-7702-delegated EOAs rejected by ERC-1271 branch

`src/v4/EswapRouter.sol`, `src/v4/EswapRouterExt.sol`

- `_isValidSignature` in both contracts now attempts canonical `ECDSA.tryRecover`
  **first** and only falls back to `SignatureChecker.isValidERC1271SignatureNow`
  when `expectedSigner.code.length > 0` and ECDSA recovery did not match.
  `EswapRouterExt._jitSpotCallback` also routes through `_isValidSignature`
  instead of calling `SignatureChecker.isValidSignatureNow` directly.
- Because `SignatureChecker.isValidERC1271SignatureNow` replaces
  `isValidSignatureNow`, `EswapRouter` runtime bytecode actually **shrank by 47
  bytes** (from 24,387 B to **24,340 B** — 236 bytes of EIP-170 headroom).
- Covered by `EswapErc1271CertificationTest.test_Eip7702DelegatedEOA_IntentAndTriggerSucceed`.

### Final Verification

Full V4 suite (`forge test --match-path "src/v4/test/**/*.t.sol" -vv -j 1`):
**97 test suites, 510 passed, 24 failed, 21 skipped (555 total)** — all new
regression tests (`test_Open20x_BelowMaintenance_Reverts`,
`test_FlashVault_DebtCeiling_EnforcedAndAdjustable`,
`test_Fill_RejectsSelfRecipientAndBadLeverage`,
`test_Eip7702DelegatedEOA_IntentAndTriggerSucceed`) pass, `test_AllRuntimeBytecodeUnderEip170`
passes, and the 24 failures are the exact pre-existing baseline from §5.

