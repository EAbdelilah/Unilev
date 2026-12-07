// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {EswapTimelock} from "../../src/v4/EswapTimelock.sol";
import {EswapMarginHookLogic} from "../../src/v4/EswapMarginHookLogic.sol";

/// @dev Minimal view of the two ownership styles in play.
interface IOwnable2Step {
    function owner() external view returns (address);

    function pendingOwner() external view returns (address);

    function transferOwnership(address newOwner) external;

    function acceptOwnership() external;
}

/// @notice Deploys and activates `EswapTimelock` on Base mainnet (8453).
///
/// @dev Why two instances
///
///      `EswapTimelock.queue` hard-reverts unless `target == hook` (the
///      immutable bound at construction, an M-9 fix). The hook and the router
///      are separate owner surfaces, so one instance cannot govern both. Hence:
///
///        * `V4_TIMELOCK_ADDRESS`         -> bound to `EswapMarginHook`
///        * `V4_ROUTER_TIMELOCK_ADDRESS`  -> bound to `EswapRouter`
///
///      The hook surface is the value-bearing one: `withdrawProtocolFee`,
///      `withdrawInsuranceFund`, `sweepResidue`, `setConfig` (treasury,
///      `reserveFactor` up to 100 bps, `defaultMaxLeverage` 2-20),
///      `setAddressProtocolFee`, `setRouterAndMinCollateralUsd`,
///      `repayBadDebt`, `setInsuranceCoverageBps`, `insuranceStake`/`Unstake`.
///      The router surface is the distribution one: solver / aggregator /
///      executor / settlement whitelists and `setSolverNotionalCap`.
///
/// @dev Ownership is **two-step on both contracts** after [AUDIT M-01]:
///
///      * `EswapMarginHook`: `transferOwnership` lives in `EswapMarginHookLogic`
///        and is reached through the hook's fallback allow-list. It only sets
///        `pendingOwner`.
///      * `EswapRouter` is **Ownable2Step**: `transferOwnership` only sets
///        `pendingOwner`.
///      * On both, `acceptOwnership()` requires `msg.sender == pendingOwner`,
///        so it must be executed *by the new timelock*, never by the old one.
///
/// @dev That makes each handover TWO timelock cycles:
///
///        cycle 1 (old timelock, EOA admin)  -> transferOwnership(newTimelock)
///        cycle 2 (new timelock, SAFE admin) -> acceptOwnership()
///
///      Cycle 1 is what this script automates. Cycle 2 requires transactions
///      from the new timelock, whose `admin` is the Safe, so it must be
///      proposed/executed in the Safe UI (`queue` then, after `delay`,
///      `execute`). The script prints the exact calldata to use.
///
///      For a testnet or any setup where the new timelocks are still
///      EOA-administered, `executeAccepts(eta)` performs both accepts at once.
///      It reverts `NotAdmin` if the Safe already owns the timelock admin role.
///
/// @dev Usage (FOUNDRY_PROFILE=deploy, from the repo root):
///
///        1. forge script scripts/v4/DeployTimelock.s.sol:DeployTimelock \
///             --rpc-url $BASE_RPC_URL --broadcast --with-gas-price 6000000
///           -> copy V4_TIMELOCK_ADDRESS / V4_ROUTER_TIMELOCK_ADDRESS into .env
///
///        2. forge script scripts/v4/DeployTimelock.s.sol:DeployTimelock \
///             --sig "handover()" --rpc-url $BASE_RPC_URL --broadcast \
///             --with-gas-price 6000000
///           -> names both timelocks `pendingOwner` and prints
///              ROUTER_ACCEPT_ETA plus the Safe calldata for cycle 2
///
///        3. Safe UI, cycle 2 (after eta): `queue` then post-delay `execute`
///             acceptOwnership() on the hook via newHookTimelock, and the same
///             on the router via newRouterTimelock.
///
///        (EOA-admin timelocks only) `--sig "executeAccepts(uint256)" <ETA>`
///        runs both cycle-2 accepts from here instead.
///
///      Env: V4_HOOK_ADDRESS, V4_ROUTER_ADDRESS, V4_TIMELOCK_ADDRESS,
///      V4_ROUTER_TIMELOCK_ADDRESS, PRIVATE_KEY (must be the current owner),
///      optional TIMELOCK_ADMIN (defaults to the broadcaster) and
///      TIMELOCK_DELAY (defaults to 48 hours; the contract floor is 1 hour).
contract DeployTimelock is Script {
    uint256 constant DEFAULT_DELAY = 48 hours;
    /// @dev `block.timestamp` here is the *simulation* block. The broadcast lands
    ///      a few seconds later, so an eta of exactly `now + delay` would be
    ///      `TransactionTooFresh` on chain. This buffer makes the queue call safe
    ///      without weakening the delay meaningfully.
    uint256 constant ETA_BUFFER = 10 minutes;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        address hook = vm.envAddress("V4_HOOK_ADDRESS");
        address router = vm.envAddress("V4_ROUTER_ADDRESS");
        address admin = vm.envOr("TIMELOCK_ADMIN", deployer);
        uint256 delay = vm.envOr("TIMELOCK_DELAY", DEFAULT_DELAY);

        if (delay < 1 hours) revert("TIMELOCK_DELAY below the 1h contract floor");
        if (IOwnable2Step(hook).owner() != deployer) revert("hook owner is not the broadcaster");
        if (IOwnable2Step(router).owner() != deployer) revert("router owner is not the broadcaster");

        console.log("deployer (hook+router owner):", deployer);
        console.log("timelock admin:", admin);
        console.log("timelock delay (s):", delay);
        console.log("");

        vm.startBroadcast(pk);
        EswapTimelock hookTimelock = new EswapTimelock(hook, admin, delay);
        EswapTimelock routerTimelock = new EswapTimelock(router, admin, delay);
        vm.stopBroadcast();

        console.log("hook timelock  :", address(hookTimelock));
        console.log("  bound to hook:", hook);
        console.log("router timelock:", address(routerTimelock));
        console.log("  bound to router:", router);
        console.log("");
        console.log(string.concat("V4_TIMELOCK_ADDRESS=", vm.toString(address(hookTimelock))));
        console.log(string.concat("V4_ROUTER_TIMELOCK_ADDRESS=", vm.toString(address(routerTimelock))));
    }

    /// @notice Moves ownership of both contracts to their timelocks.
    function handover() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        address hook = vm.envAddress("V4_HOOK_ADDRESS");
        address router = vm.envAddress("V4_ROUTER_ADDRESS");
        address hookTimelock = vm.envAddress("V4_TIMELOCK_ADDRESS");
        address routerTimelock = vm.envAddress("V4_ROUTER_TIMELOCK_ADDRESS");

        // Preconditions: fail loudly rather than half-migrate.
        if (IOwnable2Step(hook).owner() != deployer) revert("hook owner is not the broadcaster");
        if (IOwnable2Step(router).owner() != deployer) revert("router owner is not the broadcaster");
        if (EswapTimelock(hookTimelock).hook() != hook) revert("hook timelock bound to wrong target");
        if (EswapTimelock(routerTimelock).hook() != router) revert("router timelock bound to wrong target");

        // Cycle 2 (`acceptOwnership`) is executed *by* the new timelocks. If the
        // new timelocks are Safe-administered, only the Safe can `queue`/`execute`
        // there, so the EOA can run cycle 1 only and must hand cycle 2 to the
        // Safe UI. When the broadcaster still administers them (testnet), this
        // script schedules both accepts as before.
        bool selfAdministered = EswapTimelock(hookTimelock).admin() == deployer
            && EswapTimelock(routerTimelock).admin() == deployer;

        uint256 eta = vm.envOr(
            "ROUTER_ACCEPT_ETA", block.timestamp + EswapTimelock(routerTimelock).delay() + ETA_BUFFER
        );
        bytes memory acceptData = abi.encodeCall(IOwnable2Step.acceptOwnership, ());

        vm.startBroadcast(pk);
        // [AUDIT M-01] The hook is now two-step too, so its handover mirrors the
        // router's: name the timelock pending, schedule the accept, then execute
        // after the delay. A typo can no longer give the hook away atomically.
        EswapMarginHookLogic(payable(hook)).transferOwnership(hookTimelock);
        if (selfAdministered) {
            EswapTimelock(hookTimelock).queue(hook, acceptData, eta);
        }
        // Router: schedule the accept first, while the EOA is still admin.
        if (selfAdministered) {
            EswapTimelock(routerTimelock).queue(router, acceptData, eta);
        }
        // Hand the *pending* router ownership to the timelock.
        IOwnable2Step(router).transferOwnership(routerTimelock);
        vm.stopBroadcast();

        console.log("hook owner now      :", IOwnable2Step(hook).owner());
        console.log("hook pendingOwner   :", IOwnable2Step(hook).pendingOwner());
        console.log("router owner now    :", IOwnable2Step(router).owner());
        console.log("router pendingOwner :", IOwnable2Step(router).pendingOwner());
        console.log("");
        if (selfAdministered) {
            console.log("Acceptances are scheduled. Execute both after eta:");
            console.log(string.concat("ROUTER_ACCEPT_ETA=", vm.toString(eta)));
            console.log("  forge script scripts/v4/DeployTimelock.s.sol:DeployTimelock \\");
            console.log(
                string.concat(
                    "    --sig \"executeAccepts(uint256)\" ", vm.toString(eta), " --rpc-url $BASE_RPC_URL --broadcast"
                )
            );
            return;
        }

        // Safe-administered timelocks: emit the cycle-2 Safe UI calldata.
        console.log("New timelocks are Safe-administered. Cycle 1 is done; run cycle 2");
        console.log("from the Safe UI, once per contract, with a 48h gap:");
        console.log("");
        console.log(string.concat("1) hookTimelock.queue(", vm.toString(hook), ", acceptOwnership(), eta)"));
        console.log(string.concat("2) hookTimelock.execute(", vm.toString(hook), ", acceptOwnership(), eta)"));
        console.log(string.concat("3) routerTimelock.queue(", vm.toString(router), ", acceptOwnership(), eta)"));
        console.log(string.concat("4) routerTimelock.execute(", vm.toString(router), ", acceptOwnership(), eta)"));
        console.log(string.concat("eta must be >= ", vm.toString(eta), " (now + delay + buffer)"));
    }

    /// @notice Step 3 of the handover: both timelocks accept ownership.
    /// @dev Only valid when the broadcaster administers the new timelocks. If the
    ///      Safe is their admin, run these two `execute` calls from the Safe.
    /// @param eta The exact eta used when the accepts were queued.
    function executeAccepts(uint256 eta) external {
        address hook = vm.envAddress("V4_HOOK_ADDRESS");
        address router = vm.envAddress("V4_ROUTER_ADDRESS");
        address hookTimelock = vm.envAddress("V4_TIMELOCK_ADDRESS");
        address routerTimelock = vm.envAddress("V4_ROUTER_TIMELOCK_ADDRESS");
        bytes memory acceptData = abi.encodeCall(IOwnable2Step.acceptOwnership, ());

        address broadcaster = vm.addr(vm.envUint("PRIVATE_KEY"));
        if (EswapTimelock(hookTimelock).admin() != broadcaster) {
            revert("hook timelock admin is not the broadcaster - execute from the Safe");
        }
        if (EswapTimelock(routerTimelock).admin() != broadcaster) {
            revert("router timelock admin is not the broadcaster - execute from the Safe");
        }
        if (IOwnable2Step(hook).pendingOwner() != hookTimelock) {
            revert("hook pendingOwner is not the hook timelock");
        }
        if (IOwnable2Step(router).pendingOwner() != routerTimelock) {
            revert("router pendingOwner is not the router timelock");
        }

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        EswapTimelock(hookTimelock).execute(hook, acceptData, eta);
        EswapTimelock(routerTimelock).execute(router, acceptData, eta);
        vm.stopBroadcast();

        console.log("hook owner now :", IOwnable2Step(hook).owner());
        console.log("hook pendingOwner:", IOwnable2Step(hook).pendingOwner());
        console.log("router owner now :", IOwnable2Step(router).owner());
        console.log("router pendingOwner:", IOwnable2Step(router).pendingOwner());
    }

    /// @notice Kept for compatibility with any runbook that still calls the
    ///         router-only step. Prefer `executeAccepts`.
    function executeRouterAccept(uint256 eta) external {
        address router = vm.envAddress("V4_ROUTER_ADDRESS");
        address routerTimelock = vm.envAddress("V4_ROUTER_TIMELOCK_ADDRESS");
        bytes memory acceptData = abi.encodeCall(IOwnable2Step.acceptOwnership, ());

        if (IOwnable2Step(router).pendingOwner() != routerTimelock) {
            revert("router pendingOwner is not the router timelock");
        }

        vm.startBroadcast(vm.envUint("PRIVATE_KEY"));
        EswapTimelock(routerTimelock).execute(router, acceptData, eta);
        vm.stopBroadcast();

        console.log("router owner now :", IOwnable2Step(router).owner());
        console.log("router pendingOwner:", IOwnable2Step(router).pendingOwner());
    }
}
