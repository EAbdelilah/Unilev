# feat: add Eswap 5x margin shortcut for WETH/USDC and cbBTC/USDC on Base

## Summary

Add Eswap as an Enso connector on **Base mainnet (chainId `8453`)**. Eswap is a
Uniswap v4 margin layer with **fixed 5x leverage**, **0.00% borrow interest**, and
a stable terminal selector: `EswapRouter.swapMultiPool` (`0x33046e31`).

A shortcut is a three-call atomic chain:

1. Conditional `USDC.approve(EswapRouter, margin)` — trader funds **margin only**.
2. Conditional `EswapRouter.depositBorrowEscrow(USDC, missingBorrow)` — solver bonds the `4 × margin` borrow leg.
3. Terminal `EswapRouter.swapMultiPool(params)` — opens the 5x position and credits the trader.

The borrow leg is **never approved by the trader** and never comes from protocol
TVL. It is JIT-funded by an external solver and repaid senior-first from unwind
proceeds, with 100% of realized rehypothecation LP yield going to the recorded
position solver.

## Live Base addresses

| Role | Address |
| --- | --- |
| `EswapMarginHook` | `0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8` |
| `EswapRouter` | `0x5b226aE5158de86f1E616875dBab886870B9aAd9` |
| Uniswap v4 `PoolManager` | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |
| Routed selector | `0x33046e31` (`swapMultiPool`) |
| Chain | Base `8453` |

Pairs:

- **WETH/USDC**: hook pool `3000/60`, standard fill pool `500/10`, `zeroForOne = false`.
- **cbBTC/USDC**: hook pool `3000/60`, standard fill pool `500/10`, `zeroForOne = true`. The queued hook registration ETA was `2026-11-20 17:18:56 UTC`; re-verify pool registration on-chain before enabling this pair.

## `solverData` semantics

The venue adapter surface is:

```solidity
openLeveragedPosition(
    address collateralAsset,
    address targetAsset,
    uint256 collateralAmount,
    uint256 leverageBps,   // must be 50_000
    uint256 minAmountOut,
    bytes calldata solverData
)
```

| `solverData` | Meaning | Caller funds | Router `solver` |
| --- | --- | --- | --- |
| `hex""` (`0x`) | **Self-bond** | `M + 4M` | the adapter itself |
| `abi.encode(solver)` | **External JIT solver** | `M` only | the encoded solver address, checked for registration or full escrow coverage |

Do not confuse `solverData` with the direct-router `hookData` field. On the
direct `swapMultiPool` path, `hookData` is `0x` and the solver is passed in its
own `address solver` parameter. The settlement fill path uses a different
`hookData` encoding (`abi.encode(isLong, leverage, recipient)`).

## Router call snippet (viem)

```ts
import { encodeFunctionData, parseAbi, type Address, type Hex } from "viem"

const ROUTER = "0x5b226aE5158de86f1E616875dBab886870B9aAd9" as const
const HOOK = "0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8" as const
const WETH = "0x4200000000000000000000000000000000000006" as const
const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as const
const ZERO = "0x0000000000000000000000000000000000000000" as const

const ROUTER_ABI = parseAbi([
  "function swapMultiPool((address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks) key,(address currency0,address currency1,uint24 fee,int24 tickSpacing,address hooks) standardPoolKey,bool zeroForOne,int256 amountSpecified,uint8 leverage,address solver,bytes hookData,uint256 deadline,uint256 minAmountOut) params) payable returns (bytes)",
  "function depositBorrowEscrow(address token, uint256 amount) external",
])

const margin = 1_000_000_000n          // 1,000 USDC (6dp)
const borrow = 4n * margin             // 4,000 USDC
const solver: Address = "0x..."        // registered / fully escrowed solver

// 1) Trader approves margin only.
const approve = encodeFunctionData({
  abi: [{
    type: "function", name: "approve", stateMutability: "nonpayable",
    inputs: [{ name: "spender", type: "address" }, { name: "amount", type: "uint256" }],
    outputs: [{ name: "", type: "bool" }],
  }] as const,
  functionName: "approve",
  args: [ROUTER, margin],
})

// 2) Solver bonds the borrow leg (omit if escrow already covers it).
const escrow = encodeFunctionData({
  abi: ROUTER_ABI,
  functionName: "depositBorrowEscrow",
  args: [USDC, borrow],
})

// 3) Terminal 5x open.
const swapMultiPool: Hex = encodeFunctionData({
  abi: ROUTER_ABI,
  functionName: "swapMultiPool",
  args: [{
    key: { currency0: WETH, currency1: USDC, fee: 3000, tickSpacing: 60, hooks: HOOK },
    standardPoolKey: { currency0: WETH, currency1: USDC, fee: 500, tickSpacing: 10, hooks: ZERO },
    zeroForOne: false,
    amountSpecified: -margin,
    leverage: 5,
    solver,
    hookData: "0x",
    deadline: BigInt(nowSeconds + 900),
    minAmountOut: freshQuoteMinOut,
  }],
})

// Bundle: [{ to: USDC, data: approve }, { to: ROUTER, data: escrow }, { to: ROUTER, data: swapMultiPool }]
```

`minAmountOut` must come from a fresh quote and `deadline` must be future.

## Review checklist

- [ ] `chainId = 8453`, `target = EswapRouter`, `selector = 0x33046e31`
- [ ] `leverage = 5` only; other values rejected
- [ ] `amountSpecified = -margin`; approval is margin only, never notional or borrow
- [ ] Solver is non-zero and registered/escrowed
- [ ] `key.hooks = HOOK`, `standardPoolKey.hooks = 0x0`, same two currencies in both keys
- [ ] Full bundle simulated on a Base fork; position credited to trader, not router
- [ ] WETH/USDC enabled; cbBTC/USDC re-verified post-ETA
- [ ] `valueBps` / `gasReserve` justified by measurement, not invented

## What is NOT claimed

- No live Enso listing is being asserted by this PR; this is a registration package.
- No money-market debt is created (`moneyMarket: none`).
- No borrow capital comes from the trader or protocol treasury.
- No guaranteed solver APY, inclusion, or `valueBps` ranking.
- No third-party audit or partnership endorsement.

References: `docs/integrations/ENSO_SHORTCUT_REGISTRATION.md`,
`docs/integrations/CONTANGO_INTEGRATION_SPEC.md`, and
https://github.com/EAbdelilah/eswap-public-integrations.
