# Risk Disclosure (Template)

> Template only. Not legal advice. Have qualified counsel review before publication.

## Summary
Eswap is experimental smart-contract software. Using it can result in partial or total loss of funds.

## Key Risks
- **Smart contract risk:** bugs, exploits, or design flaws may cause loss of funds.
- **Oracle risk:** price feeds/TWAP can be stale, manipulated, or unavailable, affecting opens/closes/liquidations.
- **Liquidation risk:** leveraged positions can be liquidated quickly; liquidation may not prevent bad debt in extreme conditions.
- **Liquidity/MEV risk:** swaps may suffer slippage, sandwiching, failed execution, or unfavorable pricing.
- **Admin/governance risk:** privileged roles can change parameters or pause components; verify current owner/timelock on-chain.
- **Token risk:** non-standard ERC20s (fee-on-transfer/rebasing/blacklistable) may behave unexpectedly.
- **Bridge/network risk:** RPC outages, chain reorgs, congestion, and gas spikes can delay transactions/keepers.

## No Guarantees
- No guarantee of uptime, profitability, liquidity, oracle correctness, or successful liquidation.
- "0% interest" does not mean zero risk or zero cost (fees, slippage, liquidation, gas still apply).

## User Responsibilities
- Verify contract addresses on the official deployment page.
- Use only funds you can afford to lose.
- Understand leverage and liquidation mechanics before trading.

## Legal
Use may be restricted in some jurisdictions. Terms of Use apply.
