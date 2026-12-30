# License Boundary (locked)

Source of truth: root `LICENSE` + per-file SPDX headers.

## Protected surface - BUSL-1.1

Exactly three production files are under the Business Source License 1.1:

- `src/v4/EswapMarginHook.sol`
- `src/v4/EswapRouter.sol`
- `src/v4/EswapMarginLib.sol`

Parameters (from `LICENSE`):

| Parameter | Value |
|---|---|
| Licensor | Eswap Protocol |
| Change Date | 2030-11-17 |
| Change License | GPL-2.0-or-later |
| Additional Use Grant | aggregators, intent solvers/fillers, wallets and AI agent frameworks may inspect, simulate, integrate and route flow to the official Base deployment; unauthorized commercial deployment prohibited |

`package.json` also declares `"license": "BUSL-1.1"`.

## Open surface - MIT

The rest of the repository is MIT, including (checked from SPDX headers):

- the clearing/settlement engine: `EswapMarginHookLogic.sol`, `EswapMarginHookLogic2.sol`, `EswapMarginHookLogic3.sol`, `EswapMarginHookLogicStorage.sol`
- `EswapRouterExt.sol`, `EswapSettlement.sol`, `EswapCoWSettlement.sol`, `EswapUniswapXSettlement.sol`, `EswapOneInchFusionSettlement.sol`
- `EswapSolverVault.sol`, `EswapSolverVaultFactory.sol`, `EswapPositionNFT.sol`, `EswapLiquidationKeeper.sol`, `EswapLeverageAdapter.sol`, `EswapLeverageQuoter.sol`
- `agent-integrations/*` (MCP server, AgentKit provider, core SDK, game plugin)
- `eswap-public-integrations/*` (separate repository subtree)

## What can honestly be said

- "The core hook, router and margin library are BUSL-1.1 until 2030-11-17, then GPL-2.0-or-later. The integration surface and the rest of the contracts are MIT."
- "Off-chain solver/rebalancing logic is proprietary and not published."
- Do NOT say "the clearing engine is BUSL-protected" or "BUSL covers the protocol": it covers three files.
- On-chain verified source means anyone can *read* the code regardless of license; BUSL restricts production use, not visibility.

## Decisions to make deliberately (not done here)

1. If the clearing engine (`EswapMarginHookLogic*`) is meant to be protected, relicensing is a legal decision by the copyright holder. Already-published versions stay published under their original license.
2. Keep the agent/MCP schemas MIT (distribution magnet) while the engine stays BUSL/proprietary.
3. Any dashboard/SDK package published to npm needs its own license field matching this boundary.
