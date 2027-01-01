// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {EswapMarginHook, IPriceFeed} from "../src/v4/EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../src/v4/EswapMarginHookLogic.sol";
import {EswapMarginHookLogic2} from "../src/v4/EswapMarginHookLogic2.sol";
import {EswapMarginHookLogic3} from "../src/v4/EswapMarginHookLogic3.sol";
import {IPriceFeedLogic} from "../src/v4/EswapMarginHookLogicStorage.sol";
import {IPoolManager} from "../src/v4/interfaces/IPoolManager.sol";
import {HookMiner} from "./v4/HookMiner.sol";

import {EswapRouter} from "../src/v4/EswapRouter.sol";
import {EswapRouterExt, EswapRouterExtLib, IPriceFeedForTrigger} from "../src/v4/EswapRouterExt.sol";
import {EswapMarginLib} from "../src/v4/EswapMarginLib.sol";
import {EswapLeverageQuoter} from "../src/v4/EswapLeverageQuoter.sol";
import {PriceFeed} from "../src/v4/PriceFeed.sol";

/// @notice Fresh V5 protocol deployment (new protocol / hardened bytecode).
///         Build/run with FOUNDRY_PROFILE=deploy so EswapMarginHook fits EIP-170.
///         Pass --libraries (one flag per library) with the deterministic CREATE2
///         library addresses below so `type(EswapMarginHook).creationCode` matches
///         the mined hook salt:
///           --libraries "src/v4/EswapMarginLib.sol:EswapMarginLib:0x22a72b3053b476fFaFF1203c6EA794AC46eCE736" --libraries "src/v4/EswapRouterExt.sol:EswapRouterExtLib:0x1213A85d40101049f7ad5EbA39088b56AF54ff6f"
///         Dry-run:   FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Fresh.s.sol:DeployV5Fresh <libraries> --rpc-url $BASE_RPC_URL
///         Broadcast: FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Fresh.s.sol:DeployV5Fresh <libraries> --rpc-url $BASE_RPC_URL --broadcast --verify
contract DeployV5Fresh is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant BASE_POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    bytes32 constant MARGIN_LIB_SALT = keccak256("eswap.v5.marginlib");
    bytes32 constant EXT_LIB_SALT = keccak256("eswap.v5.routerExtLib");

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address owner = vm.envOr("TIMELOCK_ADMIN", address(0xE7D59A5D58332c31CBFa10c728cF2042c94c7036));
        address poolManager = vm.envOr("POOL_MANAGER", BASE_POOL_MANAGER);
        address treasury = vm.envOr("V4_TREASURY_ADDRESS", owner);
        uint16 spotFeeBps = uint16(vm.envOr("V5_SPOT_FEE_BPS", uint256(5)));

        console2.log("=== DeployV5Fresh ===");
        console2.log("chainid:", block.chainid);
        console2.log("deployer:", deployer);
        console2.log("owner/timelock:", owner);
        console2.log("treasury:", treasury);
        console2.log("poolManager:", poolManager);

        vm.startBroadcast(pk);

        // Deterministic CREATE2 libraries (must match the --libraries addresses).
        _deployLibrary(CREATE2_DEPLOYER, MARGIN_LIB_SALT, type(EswapMarginLib).creationCode, "EswapMarginLib");
        _deployLibrary(CREATE2_DEPLOYER, EXT_LIB_SALT, type(EswapRouterExtLib).creationCode, "EswapRouterExtLib");

        PriceFeed priceFeed = new PriceFeed();
        EswapMarginHookLogic2 logic2 =
            new EswapMarginHookLogic2(IPoolManager(poolManager), IPriceFeedLogic(address(priceFeed)));
        EswapMarginHookLogic3 logic3 =
            new EswapMarginHookLogic3(IPoolManager(poolManager), IPriceFeedLogic(address(priceFeed)));
        EswapMarginHookLogic logic1 = new EswapMarginHookLogic(
            IPoolManager(poolManager), IPriceFeedLogic(address(priceFeed)), address(logic2), address(logic3)
        );

        bytes memory creationCode = type(EswapMarginHook).creationCode;
        // Pass `deployer` as initialOwner so post-deploy wiring succeeds before 2-step handoff to `owner`.
        bytes memory constructorArgs = abi.encode(
            IPoolManager(poolManager), IPriceFeed(address(priceFeed)), address(logic1), address(logic2), deployer
        );
        bytes32 salt = vm.envOr("HOOK_SALT", bytes32(0));
        address hookAddress;
        if (salt == bytes32(0)) {
            vm.pauseGasMetering();
            (hookAddress, salt) = HookMiner.find(CREATE2_DEPLOYER, creationCode, constructorArgs);
            vm.resumeGasMetering();
        } else {
            hookAddress = HookMiner.computeAddress(CREATE2_DEPLOYER, salt, creationCode, constructorArgs);
            require(HookMiner.isValidHookAddress(hookAddress), "invalid HOOK_SALT permission bits");
        }
        console2.log("hook address:", hookAddress);
        console2.logBytes32(salt);

        EswapMarginHook hook = new EswapMarginHook{salt: salt}(
            IPoolManager(poolManager), IPriceFeed(address(priceFeed)), address(logic1), address(logic2), deployer
        );
        require(address(hook) == hookAddress, "hook address mismatch");

        EswapRouter router = new EswapRouter(IPoolManager(poolManager));
        EswapRouterExt routerExt = new EswapRouterExt(IPoolManager(poolManager), address(router));
        EswapLeverageQuoter quoter = new EswapLeverageQuoter(router);

        router.setTrustedHook(address(hook));
        router.setRouterExt(address(routerExt));
        router.setExecutorWhitelist(address(routerExt), true);
        routerExt.setTriggerPriceFeed(IPriceFeedForTrigger(address(priceFeed)));
        routerExt.setSpotSwapFee(spotFeeBps, treasury);

        hook.setRouterAndMinCollateralUsd(address(router), vm.envOr("V4_MIN_COLLATERAL_USD", uint256(1_000_000_000_000)));

        if (owner != deployer) {
            // Hook ownership lives in logic1's storage; the hook fallback
            // delegatecalls EswapMarginHookLogic for this selector.
            EswapMarginHookLogic(payable(address(hook))).transferOwnership(owner);
            router.transferOwnership(owner);
            routerExt.transferOwnership(owner);
            priceFeed.setOwner(owner);
        }

        vm.stopBroadcast();

        console2.log("PriceFeed:", address(priceFeed));
        console2.log("Logic2:", address(logic2));
        console2.log("Logic3:", address(logic3));
        console2.log("Logic1:", address(logic1));
        console2.log("Hook:", address(hook));
        console2.log("Router:", address(router));
        console2.log("RouterExt:", address(routerExt));
        console2.log("Quoter:", address(quoter));
        console2.log("Owner(target):", owner);
        console2.log("Treasury(target):", treasury);
    }

    function _deployLibrary(address deployer, bytes32 salt, bytes memory initCode, string memory label) internal {
        bytes32 initHash = keccak256(initCode);
        address expected = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initHash))))
        );
        if (expected.code.length == 0) {
            (bool ok, bytes memory ret) = deployer.call{gas: 1_500_000}(abi.encodePacked(salt, initCode));
            require(ok && ret.length == 20 && address(uint160(bytes20(ret))) == expected, string.concat(label, ": create2 failed"));
        }
        require(expected.code.length > 0, string.concat(label, ": not deployed"));
        console2.log(label, expected);
    }
}
