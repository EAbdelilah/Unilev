# V5 1x Spot Integration (Aggregators / Solvers / AI Agents)

`EswapRouterExt` exposes a plain 1x AMM spot path on trusted-hook pools. It has **no leverage, no debt, and no position accounting**; it uses the hook's ext-only plain-swap mode `abi.encode(false, uint8(2))` so the hook never creates a margin position and reverts on emergency pause.

## Fee & treasury
| Parameter | Default | Cap / setter |
|---|---:|---|
| `spotSwapFeeBps` | **5 bps (0.05%)** | hard cap `MAX_SPOT_SWAP_FEE_BPS = 100` (1.00%), owner-only `setSpotSwapFee(feeBps, treasury)` |
| `spotFeeTreasury` | `0xE7D59A5D58332c31CBFa10c728cF2042c94c7036` | same setter; must be non-zero when fee > 0 |

The fee is charged on `amountIn`, in the input currency, before the AMM swap. `SpotSwapExecuted` emits `(sender, recipient, poolId, zeroForOne, amountIn, amountOut, fee)`.

## Direct swap
```solidity
struct SpotSwapParams {
    PoolKey key;            // key.hooks must equal router.trustedHook()
    bool zeroForOne;
    uint256 amountIn;       // > 0
    uint256 minAmountOut;   // slippage bound; SpotSlippage on breach
    address recipient;      // address(0) falls back to msg.sender
    uint256 deadline;
}

function spotSwapExactInput(SpotSwapParams calldata p)
    external payable returns (uint256 amountOut);
```
- ERC20 input: approve `EswapRouterExt` for `amountIn`. Fee-on-transfer inputs revert with `SpotFoTUnsupported`. Accidental `msg.value` on an ERC20-input swap is refunded to `msg.sender`.
- Native ETH input (`currency == address(0)`): attach `msg.value >= amountIn`; excess is refunded to `msg.sender`, fee is sent to `spotFeeTreasury`, `swapAmount` settles into the PoolManager, and output is sent to `recipient`.

## Quote
```solidity
function quoteSpotExactInput(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
    external view returns (uint256 estimatedAmountOut, uint256 feeAmount);
```
Pass `router.standardPoolKey(PoolId.wrap(keccak256(abi.encode(key))))` (the hook-free standard pool) as `key`. The quote applies `spotSwapFeeBps` and the router's standard `QUOTE_EXECUTION_DISCOUNT_BPS` (1%) on the standard pool price.

## Signed spot intent (solver / executor / AI agent fill)
```solidity
struct SpotIntent {
    PoolKey key;
    bool zeroForOne;
    uint256 amountIn;
    uint256 minAmountOut;
    address payer;          // signer and funding source
    address recipient;
    uint256 deadline;
    uint256 nonce;          // per-payer replay guard: usedSpotIntentNonce[payer][nonce]
}

function hashSpotIntent(SpotIntent memory i) public pure returns (bytes32);
function fillSpotIntent(SpotIntent calldata i, bytes calldata signature)
    external payable returns (uint256 amountOut);
```
EIP-712 digest: `keccak256("\x19\x01" || ext.DOMAIN_SEPARATOR() || hashSpotIntent(i))`, typehash:
`SpotIntent(bytes32 poolId,bool zeroForOne,uint256 amountIn,uint256 minAmountOut,address payer,address recipient,uint256 deadline,uint256 nonce)`.

- Caller must be `i.payer`, `router.registeredSolvers(msg.sender)`, or `router.executorWhitelist(msg.sender)`; otherwise `NotOwner`.
- Signature is verified with ECDSA first (including EIP-7702 delegated EOAs) and ERC-1271 fallback for contract wallets; failure reverts `InvalidJITSolverSignature`.
- Native-input intents **cannot** be filled by a delegated solver/executor (`SpotNativeIntentDelegationUnsupported`); the payer must submit the native transaction themselves with `msg.value >= amountIn`.
- Deadline, slippage, trusted-hook binding, pause state, and nonce replay are enforced on-chain.

## Dashboard / operations
- ABI synced to `dashboard/src/abis/EswapRouterExt.json` via `node javascript/update-dashboard.js`.
- Deploy script: `scripts/DeployV5Fresh.s.sol` with `FOUNDRY_PROFILE=deploy` (default profile's hook exceeds EIP-170 by 174 B).
- Fee/config verification: `scripts/VerifyV5Config.s.sol`, `docs/OPS_RUNBOOK.md`, `docs/RISK_PARAMS.md`.
