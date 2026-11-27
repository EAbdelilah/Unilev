# Eswap B2B — Aggregator Submission Pack

**Chain:** Base Mainnet (chain ID `8453`)
**Canonical proof:** `scripts/v4/live/proofs/verify-8453-2026-11-14.json`
**Status:** submission-ready document with explicit placeholders. Read “What is NOT claimed” before sending.

This document is the human-readable source of truth for submitting Eswap to
aggregator intake forms (Odos, 1inch, ParaSwap, KyberSwap, Enso). The intended
machine-readable files live in `integrations/aggregators/`:

| File | Purpose | Current sync status |
|---|---|---|
| `integrations/aggregators/shared.ts` | Addresses, pool keys, pool IDs, selectors, ABIs, cost model | **STALE** — still describes the old deployment and must be synchronized before use |
| `integrations/aggregators/odos_registration.json` | Odos intake payload | Placeholder values must be resolved |
| `integrations/aggregators/oneinch_paraswap_kyber.json` | Unified 1inch / ParaSwap / KyberSwap spec | Placeholder values must be resolved |
| `integrations/aggregators/enso_shortcut.ts` | Enso shortcut builder + SDK projection | Review against the addresses below |

No `test/b2b_master_integration.test.ts` exists in this checkout. Do not claim
that harness ran; this pack is the authoritative address source until
`shared.ts` is updated and a replacement consistency check is added.

---

## 1. What you are integrating

Eswap is a **leveraged swap venue** on Uniswap v4. A trader posts USDC margin
and the protocol opens a 5x spot-margin long. The borrowed leg is supplied by a
solver and settled against the canonical v4 `PoolManager` using transient flash
accounting inside one `unlock`, so Eswap needs no liquidity pool of its own.

- The **accounting pool** (fee `3000`, tick spacing `60`, Eswap hook attached)
  registers and prices the position.
- The **settlement pool** (fee `500`, tick spacing `10`, no hooks) is the deep
  fill venue.

Supported Base pairs: `WETH/USDC` and `cbBTC/USDC`.

---

## 2. Contracts

All addresses below are the canonical Base mainnet deployment. Use them exactly;
do not substitute addresses from older scripts or SDK copies.

| Role | Address |
|---|---|
| Hook | `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` |
| Router | `0x5b226aE5158de86f1E616875dBab886870B9aAd9` |
| Adapter — intake entrypoint | `0xC622558e9145dbe0Bc37Db5311e70f3F9Fa8cc48` |
| Quoter — quoting only | `0xb1228De759119088D9aCEf20b80dD4ED93Dd2ba5` |
| LiquidationKeeper | `0xe755c37CFC66873f563128DC4aF1D5f27Aa90B2F` |
| PoolManager | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| Observed whitelisted solver | `0x3fc88b834aC96Fa4c65913a6D3d5523418f7F037` |

**Prefer the adapter over calling the router directly.** The router's direct
entrypoints enforce solver registration and escrow rules that the adapter wraps.

### Tokens

| Token | Address | Decimals |
|---|---|---|
| USDC | `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` | 6 |
| WETH | `0x4200000000000000000000000000000000000006` | 18 |
| cbBTC | `0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf` | 8 |

### Sourcify / explorer verification status

The proof file `scripts/v4/live/proofs/verify-8453-2026-11-14.json` records
Sourcify **`exact_match`** verification on Base for the hook, router, adapter,
quoter, keeper, and companion contracts. Bytecode/source matching is therefore a
fact that can be stated in intake forms.

**No external third-party audit firm report exists yet.** `docs/SECURITY_AUDIT_V4.md`
is an internal review only. Do not name an audit firm, imply a completed
external audit, or fill an “audit status” field with anything other than
“internal review only; no third-party audit report published”.

---

## 3. Entrypoints and selectors

### 3.1 Open a leveraged position

```solidity
exactInputSingleWithLeverage(
  address tokenIn,
  address tokenOut,
  uint24 fee,
  uint8 leverage,
  uint256 amountIn,      // MARGIN ONLY — not notional
  uint256 minAmountOut,
  address recipient      // receives the ERC-6909 collateral claim
)
```

Selector `0xb4d2ebae`. **Nonpayable.**

`amountIn` is the single most common intake error:

```
notional = margin × leverage
borrow   = margin × (leverage − 1)
```

Passing notional as `amountIn` requests roughly `leverage×` the intended exposure.

### 3.2 Open with an aggregator prefill leg

```solidity
exactInputSingleWithLeverageAggregator(
  address tokenIn, address tokenOut, uint24 fee, uint8 leverage,
  uint256 amountIn, uint256 minAmountOut, address recipient,
  (address exchangeProxy, address tokenIn, address tokenOut,
   uint256 sellAmount, uint256 value, bytes callData) route
)
```

Selector `0x062c4889`. **Nonpayable.** Use when a prefill venue cannot be reached
natively; otherwise prefer `0xb4d2ebae`.

### 3.3 Quote

```solidity
quoteExactInputSingleWithLeverage(
  address tokenIn, address tokenOut, uint24 fee, uint8 leverage, int256 amountIn
) → int128 amountOut
```

Selector `0x21294f6d`. **View.**

The router quote is a spot approximation with an execution discount. It is not
an executable fill. Size `minAmountOut` from observed depth and include the
settlement pool fee, the 10 bps protocol fee, and tick-walking impact.

---

## 4. Pool keys and pool IDs

Pool ID is `keccak256(abi.encode(currency0, currency1, fee, tickSpacing, hooks))`.
Currencies are sorted by address. Neither Base pair uses native ETH.

| Pool | currency0 | currency1 | fee | tickSpacing | hooks | Pool ID |
|---|---|---|---:|---:|---|---|
| WETH/USDC accounting | WETH | USDC | 3000 | 60 | canonical hook | `0x48ccea22cd56a363882769b3f3b8f056a91df05c17cd96c4429b62767ff8ade3` |
| WETH/USDC settlement | WETH | USDC | 500 | 10 | zero | `0x90333bb05c258fe0dddb2840ef66f1a05165aa7dac6815d24e807cc6ebd943a0` |
| cbBTC/USDC accounting | USDC | cbBTC | 3000 | 60 | canonical hook | `0x011bac74be6fed5f6eb7f75f9fad88662a32c935be6ac467870fb87e80d8e343` |
| cbBTC/USDC settlement | USDC | cbBTC | 500 | 10 | zero | `0x12d76c5c8ec8edffd3c143995b0aa43fe44a6d71eb9113796272909e54b8e078` |

Because `hooks` is hashed into the Pool ID, a wrong hook address silently
addresses a different pool. Always derive pool IDs from the canonical hook
address above.

### 4.1 Registry lookup orientation

The hook pool key is address-sorted:

- `WETH/USDC`: `currency0 = WETH`, `currency1 = USDC`; buying WETH with USDC is
  `zeroForOne = false`.
- `cbBTC/USDC`: `currency0 = USDC`, `currency1 = cbBTC`; buying cbBTC with USDC
  is `zeroForOne = true`.

A reversed lookup can return a zero struct without reverting. Treat an all-zero
result as “not registered”, not as a valid pool.

---

## 5. Integrations

### 5.1 Approval discipline

Approve **margin only**, to the **adapter**:

```solidity
tokenIn.approve(ADAPTER, margin);
```

Do not approve the borrow from the trader. The solver leg is pulled from the
solver and settled through the escrow/hook flow.

### 5.2 Odos / ParaSwap / 1inch / KyberSwap

`amountIn` is margin in every venue payload. Use the ERC-20 addresses in §2; do
not map either pair to native ETH. KyberSwap needs reserve-free pool metadata
because Eswap exposes transient v4 deltas, not reserve getters.

**KyberSwap Base support is `VERIFY_AT_INTAKE`.** Confirm support with Kyber
directly before submitting a route; do not assume parity with Ethereum.

### 5.3 Enso

`integrations/aggregators/enso_shortcut.ts` builds the descriptor and a
plain-object projection for `@ensofinance/sdk`. `valueBps` is a routing input;
set it from measured edge rather than allowing the SDK to fabricate one.

---

## 6. Costs

| Component | bps | Notes |
|---|---:|---|
| Protocol fee | 10 | Default hook tier on the bought amount; per-address overrides are possible |
| Settlement pool fee | 5 | Physical leg, paid to the pool |
| Flash premium | 0 | Solver escrow/transient accounting, not a traditional flash loan |
| **Round trip** | **report as measured** | Re-measure with a live `estimateGas` and observed fill data |

Do not quote a fixed gas number or a fixed round-trip bps figure without a fresh
measurement.

---

## 7. Gas — ignore the intake template's 110k

A leveraged open/close is not a drop-in fee-tier swap: it opens a v4 position,
records the collateral claim, registers solver debt, then unwinds and settles
the ledger. The 110k overhead suggested by some intake templates is far too low.

Measure with a live `estimateGas` on Base before quoting a production number.

---

## 8. Events

Use the exact current hook declarations from `src/v4/EswapMarginHook.sol`:

```solidity
event MultiPoolMarginOpened(bytes32 indexed poolId, address indexed trader, uint8 leverage, uint256 marginAmount, uint256 boughtAmount);
event AddressProtocolFeeSet(address indexed account, uint256 bps);
event ConfigSet(ConfigParams params);
```

`MultiPoolMarginOpened` is the source of truth for opened volume and fee accrual:
the hook computes `(boughtAmount * protocolFeeFor(trader)) / 10000` and credits
it to `protocolFees[boughtCurrency]`.

Do not use event signatures or `topic0` values copied from older deployments.

---

## 9. Limits and risk

| Parameter | Value |
|---|---|
| Min leverage | 2 |
| Default max leverage (live hook) | 5 |
| Min margin | Read live; sub-cent positions may revert with `CollateralTooLow()` |

Read the live minimum and per-pool leverage caps. Do not assume sub-cent
positions clear the floor.

### Common revert selectors

| Selector | Error |
|---|---|
| `0xb67e07e5` | `CollateralTooLow()` |
| `0x292cdffd` | `SolverNotRegistered(address)` |
| `0x90781743` | `InsufficientBorrowEscrow(uint256,uint256)` |
| `0x5090d6c6` | `AlreadyUnlocked()` |

---

## 10. Solver disclosure — required by intake forms

A leveraged open cannot fill without a named solver funding the borrowed leg.
Disclose the solver address from §2 and confirm its current registration with a
live read before submitting.

On close, the solver is repaid principal plus accumulated yield. Verify repayment
from hook state rather than asserting it.

### What is NOT claimed

1. **Solver capital is not guaranteed by the smart contract.** On an unwind that
   proceeds less than the debt, the insurance fund is drawn first and any
   remainder is recorded as bad debt rather than reverting. This is payment
   priority, not a guarantee.
2. **Keeper coverage is not assumed.** The keeper is deployed and Sourcify
   verified; check `watchesLength()` live before claiming automated liquidation
   coverage.
3. **No APY figure is offered.** Yield depends on the band and price path between
   open and close.
4. **No fixed gas figure is quoted** (see §7).
5. **No third-party audit is claimed.** Bytecode/source verification is not an
   audit (see §2).

---

## 11. Verification log

Evidence: `scripts/v4/live/proofs/verify-8453-2026-11-14.json` (generated
`2026-11-14T11:08:18.841Z`, chain ID `8453`, solc `0.8.27`, optimizer runs `1`).
The proof records Sourcify `exact_match` for the canonical hook, router, adapter,
quoter, keeper, and companion contracts.

Before submitting, confirm:

- [ ] All addresses in the intake form come from §2 of this document
- [ ] Sourcify `exact_match` links point to the canonical addresses in §2
- [ ] Audit status says “internal review only; no third-party audit report published”
- [ ] `integrations/aggregators/shared.ts` has been synchronized to Base, or the intake payload is built directly from this document
- [ ] Event signatures and pool IDs are re-derived from the canonical hook address
- [ ] Gas is re-measured with a live `estimateGas`
- [ ] KyberSwap Base support is confirmed directly with Kyber (`VERIFY_AT_INTAKE`)
- [ ] `REPLACEMENTS` in the JSON intake files are fully resolved
- [ ] Project website and contact email are filled in
- [ ] **No private keys or RPC credentials are included in submitted material**

---

## 12. Package contents

```
docs/b2b/
  AGGREGATOR_SUBMISSION_PACK.md   this document (authoritative address source)

integrations/aggregators/
  shared.ts                       currently stale — must be synced to Base
  odos_registration.json          Odos intake payload
  oneinch_paraswap_kyber.json     1inch / ParaSwap / KyberSwap spec
  enso_shortcut.ts                Enso descriptor + SDK projection

scripts/v4/live/proofs/
  verify-8453-2026-11-14.json     Sourcify exact_match evidence
```

Settlement contracts used by the solver/cross-chain modules may still be
placeholders. Keep that distinction visible; do not present placeholder
addresses as deployed integrations.
