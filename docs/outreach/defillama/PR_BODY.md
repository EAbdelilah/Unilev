# PR title

`Add Eswap (Base) — leveraged v4 swaps fees and volume`

# PR description

Adds a `SimpleAdapter` (version 2) for **Eswap** on **Base mainnet**. Eswap is a
leveraged swap venue built on Uniswap v4 hooks: traders post USDC margin, open
5x spot-margin longs, and the hook emits `MultiPoolMarginOpened` on every open.

The adapter reads three exact hook event signatures:

```solidity
event MultiPoolMarginOpened(bytes32 indexed poolId, address indexed trader, uint8 leverage, uint256 marginAmount, uint256 boughtAmount);
event AddressProtocolFeeSet(address indexed account, uint256 bps);
event ConfigSet(ConfigParams params);
```

- `dailyVolume` = USD value of `boughtAmount` across `MultiPoolMarginOpened`.
- `dailyFees` = `boughtAmount × effectiveFeeBps / 10_000`, converted to USD at
  the historical Base token price. This mirrors `EswapMarginHookLogic.sol`,
  which credits `protocolFees[boughtCurrency] += protocolReserve`.
- `dailyRevenue` = the same amount, because protocol fees are retained by the
  protocol rather than paid out to LPs or solvers.

## Fee tier

The hook's `reserveFactor` defaults to **10 bps (0.10%)**, charged on the
**bought token amount**, not on margin. The adapter replays `ConfigSet` for
global changes and `AddressProtocolFeeSet` for per-trader overrides, treating
`bps = 0` as "fall back to the global tier" exactly as `protocolFeeFor()` does.

## Deployment

Hook: `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` (Base, chain ID 8453).
Only pool IDs derived from that hook address are counted; predecessor pools are
ignored.

Start date: `2026-11-11`.

## Test instructions

```bash
pnpm install
pnpm test fees eswap
```

The adapter uses only DefiLlama helpers (`getBlock`, `getLogs`, `fetchURL`,
`ethers`) and the standard fee adapter result shape. No third-party audit is
claimed.

/cc @defillama/fees
