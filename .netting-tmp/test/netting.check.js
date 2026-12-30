"use strict";
Object.defineProperty(exports, "__esModule", { value: true });
/**
 * Netting self-check (no network). Exits non-zero on any failure.
 *
 * Run:
 *   node agent-integrations/core/node_modules/typescript/bin/tsc \
 *     scripts/lib/netting.ts scripts/test/netting.check.ts \
 *     --outDir .netting-tmp --module commonjs --target es2020 \
 *     --moduleResolution node --esModuleInterop --skipLibCheck --rootDir scripts
 *   NODE_PATH=agent-integrations/core/node_modules node .netting-tmp/test/netting.check.js
 */
const netting_js_1 = require("../lib/netting.js");
let failures = 0;
function check(label, ok, detail = "") {
    console.log(`  ${ok ? "PASS" : "FAIL"} ${label}${detail ? `  (${detail})` : ""}`);
    if (!ok)
        failures++;
}
const A = "0x00000000000000000000000000000000000000aa";
const B = "0x00000000000000000000000000000000000000bb";
const CHAIN = 8453;
const RELAY = "0x00000000000000000000000000000000000000ee";
let nonce = 0;
function intent(sell, buy, amount, expiry = 9999999999, leverage = 3) {
    nonce++;
    return {
        id: `0x${nonce.toString(16).padStart(64, "0")}`,
        owner: "0x00000000000000000000000000000000000000cc",
        sellToken: sell,
        buyToken: buy,
        sellAmount: BigInt(amount),
        leverage,
        expiresAt: expiry,
    };
}
const opts = { chainId: CHAIN, relayAddress: RELAY, nowSec: 1000, windowMs: 1500, maxResidualBps: 2000 };
// 1. Pair key is order-independent.
check("pairKey is order-independent", (0, netting_js_1.pairKey)(A, B) === (0, netting_js_1.pairKey)(B, A));
// 2. Full opposing match nets completely.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100"), intent(B, A, "100")], opts);
    check("full match produces one batch", r.batches.length === 1);
    check("full match amount", r.batches[0]?.matchedAmount === 100n);
    check("full match leaves no residual", r.residuals.length === 0);
    check("full match leaves nothing unmatched", r.unmatched.length === 0);
}
// 3. Partial match leaves skew with a fallback and caps it.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100"), intent(B, A, "40")], opts);
    check("partial match nets the minimum", r.batches[0]?.matchedAmount === 40n);
    check("partial leaves one residual", r.residuals.length === 1);
    check("residual is on the larger side", r.residuals[0]?.side === "A" && r.residuals[0]?.amount === 60n);
    check("residual above appetite is flagged", r.residuals[0]?.exceedsCap === true);
    check("residual fallback is escrow", r.residuals[0]?.fallback === "erc20BorrowEscrow");
}
// 4. Residual within appetite is not flagged.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100"), intent(B, A, "95")], opts);
    check("small residual is within appetite", r.residuals[0]?.exceedsCap === false, String(r.residuals[0]?.amount));
}
// 5. Same-direction intents never net.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100"), intent(A, B, "50")], opts);
    check("same direction produces no batch", r.batches.length === 0);
    check("same direction stays unmatched", r.unmatched.length === 2);
}
// 6. Expired intents are ignored.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100", 999), intent(B, A, "100")], opts);
    check("expired intent is filtered", r.batches.length === 0 && r.unmatched.length === 1);
}
// 7. Multi-leg matching: 100 + 50 against 120.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "100"), intent(A, B, "50"), intent(B, A, "120")], opts);
    check("multi-leg batches", r.batches.length === 2, String(r.batches.length));
    check("multi-leg total matched", r.batches.reduce((acc, b) => acc + b.matchedAmount, 0n) === 120n);
    check("multi-leg residual", r.residuals[0]?.amount === 30n && r.residuals[0]?.side === "A");
}
// 8. Determinism: shuffled input yields identical batches.
{
    const a = intent(A, B, "100");
    const b = intent(B, A, "60");
    const c = intent(A, B, "40");
    const d = intent(B, A, "30");
    const one = (0, netting_js_1.netIntents)([a, b, c, d], opts);
    const two = (0, netting_js_1.netIntents)([d, c, b, a], opts);
    const digests = (x) => x.batches.map((bt) => bt.digest).join(",");
    check("matching is deterministic", digests(one) === digests(two));
}
// 9. Window arithmetic enforces the 1-3s batching window.
{
    check("window floors to the 1.5s grid", (0, netting_js_1.windowStartMs)(4400, 1500) === 3000);
    let threw = false;
    try {
        (0, netting_js_1.windowStartMs)(1000, 500);
    }
    catch {
        threw = true;
    }
    check("sub-second window rejected", threw);
    threw = false;
    try {
        (0, netting_js_1.windowStartMs)(1000, 5000);
    }
    catch {
        threw = true;
    }
    check("multi-second window rejected", threw);
}
// 10. The EIP-712 digest binds both legs, the amount and the window.
{
    const legA = `0x${"11".repeat(32)}`;
    const legB = `0x${"22".repeat(32)}`;
    const d1 = (0, netting_js_1.batchDigest)(CHAIN, RELAY, legA, legB, 100n, 3000);
    const d2 = (0, netting_js_1.batchDigest)(CHAIN, RELAY, legA, legB, 100n, 4500);
    const d3 = (0, netting_js_1.batchDigest)(CHAIN, RELAY, legA, legB, 101n, 3000);
    const d4 = (0, netting_js_1.batchDigest)(CHAIN, RELAY, legB, legA, 100n, 3000);
    check("digest changes with window", d1 !== d2);
    check("digest changes with amount", d1 !== d3);
    check("digest changes with leg order", d1 !== d4);
    check("digest is stable", d1 === (0, netting_js_1.batchDigest)(CHAIN, RELAY, legA, legB, 100n, 3000));
}
// 11. Relay fee/rebate accounting (charged to solver, rebated to flow owners).
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "1000000"), intent(B, A, "1000000")], {
        ...opts,
        nettingFeeBps: 5,
        nettingRebateBps: 2,
    });
    check("fee accrues on matched volume", r.fees.grossFees === 500n, String(r.fees.grossFees));
    check("rebate accrues on matched volume", r.fees.rebates === 200n, String(r.fees.rebates));
    check("net relay revenue is fee minus rebate", r.fees.netRevenue === 300n, String(r.fees.netRevenue));
    check("batch carries fee and rebate", r.batches[0]?.feeAmount === 500n && r.batches[0]?.rebateAmount === 200n);
    check("rebate split across both flow owners", r.rebates.length === 1 && r.rebates[0]?.amount === 200n, r.rebates.map((x) => `${x.owner}:${x.amount}`).join(","));
}
// 12. Fee/rebate defaults are off, and invalid config is rejected.
{
    const r = (0, netting_js_1.netIntents)([intent(A, B, "1000000"), intent(B, A, "1000000")], opts);
    check("default netting is free", r.fees.grossFees === 0n && r.fees.rebates === 0n && r.fees.netRevenue === 0n);
    let threw = false;
    try {
        (0, netting_js_1.netIntents)([intent(A, B, "100")], { ...opts, nettingFeeBps: 5, nettingRebateBps: 6 });
    }
    catch {
        threw = true;
    }
    check("rebate above fee rejected", threw);
    threw = false;
    try {
        (0, netting_js_1.netIntents)([intent(A, B, "100")], { ...opts, nettingFeeBps: 101 });
    }
    catch {
        threw = true;
    }
    check("fee above 100 bps rejected", threw);
}
if (failures > 0) {
    console.error(`\n${failures} netting check(s) failed`);
    process.exit(1);
}
console.log("\nall netting checks passed");
