// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

interface IHookCfg {
    struct ConfigParams {
        address treasury;
        address router;
        uint256 reserveFactor;
        uint160 maxPriceSwingBps;
        uint8 defaultMaxLeverage;
        bool requireTwapOracle;
    }
    function setConfig(ConfigParams calldata params) external;
    function setInsuranceCoverageBps(uint256 bps) external;
    function owner() external view returns (address);
    function treasury() external view returns (address);
    function router() external view returns (address);
    function reserveFactor() external view returns (uint256);
    function requireTwapOracle() external view returns (bool);
}

/// @notice V5 post-deploy config (run as timelock/multisig owner).
contract PostDeployV5 is Script {
    function run() external {
        address hook = vm.envAddress("V4_HOOK_ADDRESS");
        address treasury = vm.envAddress("V4_TREASURY_ADDRESS");
        address router = vm.envAddress("V4_ROUTER_ADDRESS");
        uint256 reserveFactor = vm.envOr("V4_RESERVE_FACTOR_BPS", uint256(50));
        uint256 maxSwing = vm.envOr("V4_MAX_PRICE_SWING_BPS", uint256(800));
        uint256 maxLev = vm.envOr("V4_DEFAULT_MAX_LEVERAGE", uint256(5));
        bool requireTwap = vm.envOr("V4_REQUIRE_TWAP_ORACLE", true);
        uint256 insuranceCoverageBps = vm.envOr("V4_INSURANCE_COVERAGE_BPS", uint256(10000));

        IHookCfg h = IHookCfg(hook);
        console2.log("owner before:", h.owner());
        console2.log("treasury before:", h.treasury());

        vm.startBroadcast();
        h.setConfig(IHookCfg.ConfigParams({
            treasury: treasury,
            router: router,
            reserveFactor: reserveFactor,
            maxPriceSwingBps: uint160(maxSwing),
            defaultMaxLeverage: uint8(maxLev),
            requireTwapOracle: requireTwap
        }));
        h.setInsuranceCoverageBps(insuranceCoverageBps);
        vm.stopBroadcast();

        console2.log("treasury after:", h.treasury());
        console2.log("reserveFactor:", h.reserveFactor());
        console2.log("requireTwapOracle:", h.requireTwapOracle());
    }
}
