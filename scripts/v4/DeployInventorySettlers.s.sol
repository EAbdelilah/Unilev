// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {EswapRouter} from "../../src/v4/EswapRouter.sol";
import {EswapUniswapXSettlement} from "../../src/v4/EswapUniswapXSettlement.sol";
import {EswapOneInchFusionSettlement} from "../../src/v4/EswapOneInchFusionSettlement.sol";
import {IReactor} from "../../lib/uniswapx-interfaces/IReactor.sol";
import {IOrderMixin} from "../../lib/limit-order-protocol/IOrderMixin.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Minimal admin surface shared by the two inventory settlers.
interface IEswapSettlementOps {
    function setOperator(address operator) external;
    function setPendingRecipient(address recipient) external;
}

/// @notice Deploys ONLY the two INVENTORY-based venue settlers (UniswapX and
///         1inch Fusion) against an ALREADY-LIVE EswapRouter. This is the
///         "router + CoW/generic settlers exist, inventory settlers missing"
///         path (Base mainnet). It deliberately does NOT redeploy CoW/generic
///         (use DeploySettlements.s.sol for those).
///
///         Both settlers fix the input/output token pair and a max-fill cap at
///         construction (immutable) and must hold inventory; they are
///         solver-whitelisted so the router authorizes their fills. Neither ever
///         represents an Eswap position: they are plain swap fill sources.
///
///         Required env:
///           PRIVATE_KEY                       deployer (== router owner, for whitelist)
///           V4_ROUTER_ADDRESS                 live EswapRouter on the target chain
///           UNISWAPX_REACTOR_ADDRESS          UniswapX reactor (domain binding)
///           UNISWAPX_SETTLEMENT_INPUT_TOKEN   token reactor pulls IN from swapper
///           UNISWAPX_SETTLEMENT_OUTPUT_TOKEN  token we deliver OUT to recipient
///           UNISWAPX_SETTLEMENT_MAX_FILL      per-fill cap (input-token decimals)
///           ONEINCH_FUSION_LOP_ADDRESS        canonical 1inch Limit Order Protocol
///           ONEINCH_FUSION_MAKER_ASSET        maker asset (we receive)
///           ONEINCH_FUSION_TAKER_ASSET        taker asset (we deliver), 6..18 dp
///           ONEINCH_FUSION_MAX_FILL           making-side (maker asset) cap
///           ONEINCH_FUSION_MAX_TAKING         taking-side cap (optional;
///                                             defaults to MAX_FILL)
///         Optional env:
///           SETTLEMENT_OPERATOR_ADDRESS       authorized filler (both settlers)
///           UNISWAPX_SETTLEMENT_RECIPIENT     default pending recipient
///
///         Run:
///           forge script scripts/v4/DeployInventorySettlers.s.sol:DeployInventorySettlers \
///             --rpc-url https://mainnet.base.org --via-ir --broadcast --slow
contract DeployInventorySettlers is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        address routerAddr = vm.envAddress("V4_ROUTER_ADDRESS");
        require(routerAddr.code.length > 0, "V4_ROUTER_ADDRESS has no code on this chain");
        EswapRouter router = EswapRouter(payable(routerAddr));
        require(router.owner() == deployer, "deployer must be router owner (whitelist)");

        console.log("=== Eswap Inventory Settlers Deploy ===");
        console.log("Deployer:", deployer);
        console.log("Router:  ", routerAddr);
        console.log("");

        vm.startBroadcast(pk);

        // Settlers are whitelisted as solvers, so each deploy is explicitly opt-in.
        // Fill parameters (reactor, tokens, caps) are per-fill in the current API.
        if (vm.envOr("DEPLOY_UNISWAPX_SETTLEMENT", false)) {
            EswapUniswapXSettlement ux = new EswapUniswapXSettlement(router);
            if (!router.registeredSolvers(address(ux))) router.setSolverWhitelist(address(ux), true);
            console.log(string.concat("UniswapXSettlement: ", vm.toString(address(ux))));
            console.log(string.concat("  whitelisted:     ", vm.toString(router.registeredSolvers(address(ux)))));
        } else {
            console.log("UniswapX settlement SKIPPED (DEPLOY_UNISWAPX_SETTLEMENT unset)");
        }

        if (vm.envOr("DEPLOY_ONEINCH_FUSION_SETTLEMENT", false)) {
            EswapOneInchFusionSettlement fi = new EswapOneInchFusionSettlement(router);
            if (!router.registeredSolvers(address(fi))) router.setSolverWhitelist(address(fi), true);
            console.log(string.concat("FusionSettlement:  ", vm.toString(address(fi))));
            console.log(string.concat("  whitelisted:     ", vm.toString(router.registeredSolvers(address(fi)))));
        } else {
            console.log("1inch Fusion settlement SKIPPED (DEPLOY_ONEINCH_FUSION_SETTLEMENT unset)");
        }

        vm.stopBroadcast();

        console.log("");
        console.log("=== Next Steps ===");
        console.log("Add to .env, then: node javascript/update-dashboard.js");
    }
}
