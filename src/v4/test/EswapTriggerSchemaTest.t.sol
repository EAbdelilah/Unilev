// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EswapTriggerOrderTest} from "./EswapTriggerOrderTest.t.sol";
import {EswapRouterExt} from "../EswapRouterExt.sol";
import {PoolIdLibrary} from "../types/PoolId.sol";
import {PoolKey} from "../types/PoolKey.sol";

/// @title EswapTriggerSchemaTest
/// @notice Pins the EIP-712 `TriggerOrder` schema the agent integration signs
///         (`agent-integrations/core/src/automation/gelatoWeb3Function.ts`,
///         `TRIGGER_ORDER_EIP712_TYPES`) against the contract's
///         `TRIGGER_ORDER_TYPEHASH`. The contract binds `positionEpoch`; the agent
///         schema previously omitted it, so agent-signed orders were rejected.
///         The corrected agent schema (with `positionEpoch`) must arm; the legacy
///         schema must not.
contract EswapTriggerSchemaTest is EswapTriggerOrderTest {
    using PoolIdLibrary for PoolKey;

    bytes32 internal constant AGENT_TRIGGER_ORDER_TYPEHASH = keccak256(
        "TriggerOrder(bytes32 poolId,uint256 triggerPrice18,bool aboveOrBelow,uint256 minAmountOut,uint256 closeDeadline,uint256 nonce,uint16 executorTipBps,uint256 positionEpoch)"
    );
    bytes32 internal constant LEGACY_AGENT_TRIGGER_ORDER_TYPEHASH = keccak256(
        "TriggerOrder(bytes32 poolId,uint256 triggerPrice18,bool aboveOrBelow,uint256 minAmountOut,uint256 closeDeadline,uint256 nonce,uint16 executorTipBps)"
    );

    function _agentSign(EswapRouterExt.TriggerOrder memory order, bytes32 typehash)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                typehash,
                order.poolId,
                order.triggerPrice18,
                order.aboveOrBelow,
                order.minAmountOut,
                order.closeDeadline,
                order.nonce,
                order.executorTipBps,
                order.positionEpoch
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", ext.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(TRADER_PK, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_AgentSchemaSignature_ArmsOrder() public {
        _open();
        EswapRouterExt.TriggerOrder memory order = _order(1, 1.4e18, true, 1, block.timestamp + 1 days);
        bytes memory sig = _agentSign(order, AGENT_TRIGGER_ORDER_TYPEHASH);

        vm.prank(trader);
        ext.armTriggerOrder(key, order, sig);

        assertEq(_armedDeadline(), order.closeDeadline, "agent-signed order must arm");
    }

    function test_LegacyAgentSchemaSignature_IsRejected() public {
        _open();
        EswapRouterExt.TriggerOrder memory order = _order(3, 1.4e18, true, 1, block.timestamp + 1 days);
        bytes memory sig = _agentSign(order, LEGACY_AGENT_TRIGGER_ORDER_TYPEHASH);

        vm.prank(trader);
        vm.expectRevert(EswapRouterExt.InvalidTriggerOrderSignature.selector);
        ext.armTriggerOrder(key, order, sig);
    }

    function test_ContractSchemaSignature_ArmsOrder() public {
        _open();
        EswapRouterExt.TriggerOrder memory order = _order(2, 1.4e18, true, 1, block.timestamp + 1 days);
        _arm(order);

        assertEq(_armedDeadline(), order.closeDeadline, "contract-signed order must arm");
    }

    function test_TypehashMatchesAgentSchema() public view {
        assertEq(ext.TRIGGER_ORDER_TYPEHASH(), AGENT_TRIGGER_ORDER_TYPEHASH, "agent schema == contract typehash");
    }
}


