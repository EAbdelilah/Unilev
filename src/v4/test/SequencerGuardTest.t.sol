// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {PriceFeed} from "../PriceFeed.sol";
import {SequencerGuard} from "../libraries/SequencerGuard.sol";

/// @dev Minimal Chainlink-shaped aggregator. NOT an ERC20 mock — this only
///      answers `latestRoundData()` / `decimals()` so the S12-05 gate can be
///      driven into every malformed-round state deterministically.
contract AggregatorMock {
    uint80 public roundId;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public answeredInRound;
    uint8 public decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function set(uint80 roundId_, int256 answer_, uint256 startedAt_, uint256 updatedAt_, uint80 answeredInRound_)
        external
    {
        roundId = roundId_;
        answer = answer_;
        startedAt = startedAt_;
        updatedAt = updatedAt_;
        answeredInRound = answeredInRound_;
    }

    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }
}

/// @dev The guard is a library, so it needs a carrier contract to call it.
contract GuardHarness {
    function check(address feed) external view {
        SequencerGuard.requireSequencerUp(feed);
    }
}

/// @notice [AUDIT S12-05] The L2 sequencer gate must fail closed on every
///         malformed uptime round, not just on `answer == 1`.
contract SequencerGuardTest is Test {
    uint256 internal constant T0 = 1_700_000_000;

    AggregatorMock internal seq;
    GuardHarness internal harness;

    function setUp() public {
        vm.warp(T0);
        seq = new AggregatorMock(0);
        harness = new GuardHarness();
        // Healthy baseline: complete, fresh round that came back up 2h ago.
        seq.set(10, 0, T0 - 2 hours, T0 - 60, 10);
    }

    // ── Library-level gate ───────────────────────────────────────────────────

    function test_Sequencer_HealthyPasses() public view {
        harness.check(address(seq));
    }

    /// @dev Chains that publish no uptime feed (Unichain today) must still work.
    function test_Sequencer_ZeroAddressSkips() public view {
        harness.check(address(0));
    }

    function test_Sequencer_DownReverts() public {
        seq.set(10, 1, T0 - 2 hours, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.SequencerDown.selector);
        harness.check(address(seq));
    }

    /// @dev Any non-zero answer is not a proven-UP sequencer, so it fails closed
    ///      rather than only recognising the documented `1`.
    function test_Sequencer_MalformedAnswerReverts() public {
        seq.set(10, 2, T0 - 2 hours, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.SequencerDown.selector);
        harness.check(address(seq));
    }

    /// @dev A round that has not been answered yet must not be trusted — the old
    ///      code discarded `answeredInRound` and accepted it.
    function test_Sequencer_IncompleteRoundReverts() public {
        seq.set(11, 0, T0 - 2 hours, T0 - 60, 9);
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        harness.check(address(seq));
    }

    function test_Sequencer_ZeroUpdatedAtReverts() public {
        seq.set(10, 0, T0 - 2 hours, 0, 10);
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        harness.check(address(seq));
    }

    function test_Sequencer_FutureUpdatedAtReverts() public {
        seq.set(10, 0, T0 - 2 hours, T0 + 1, 10);
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        harness.check(address(seq));
    }

    /// @dev A frozen feed must not pass forever. The bound is 7 days (a quiet but
    ///      healthy uptime feed does not publish hourly).
    function test_Sequencer_StaleFeedReverts() public {
        seq.set(10, 0, T0 - 8 days, T0 - 7 days - 1, 10);
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        harness.check(address(seq));
    }

    function test_Sequencer_OldButWithinMaxAgePasses() public {
        seq.set(10, 0, T0 - 2 hours, T0 - 7 days, 10);
        harness.check(address(seq));
    }

    function test_Sequencer_ZeroStartedAtReverts() public {
        seq.set(10, 0, 0, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.GracePeriodNotMet.selector);
        harness.check(address(seq));
    }

    function test_Sequencer_FutureStartedAtReverts() public {
        seq.set(10, 0, T0 + 1, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.GracePeriodNotMet.selector);
        harness.check(address(seq));
    }

    /// @dev The cool-down is measured from `startedAt`, so a sequencer that just
    ///      came back up is still unusable for one hour.
    function test_Sequencer_WithinGracePeriodReverts() public {
        seq.set(10, 0, T0 - 3599, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.GracePeriodNotMet.selector);
        harness.check(address(seq));
    }

    function test_Sequencer_GracePeriodElapsedPasses() public {
        seq.set(10, 0, T0 - 3600, T0 - 60, 10);
        harness.check(address(seq));
    }

    // ── PriceFeed integration: the gate is actually wired in ────────────────

    function test_PriceFeed_RejectsDownSequencer() public {
        PriceFeed feed = new PriceFeed();
        AggregatorMock price = new AggregatorMock(8);
        price.set(1, 2_000e8, T0 - 1 hours, T0 - 60, 1);
        feed.setPriceFeed(address(0xdead), address(price), 8);
        feed.setSequencerUptimeFeed(address(seq));

        // Healthy path proves the fixture is valid before we break the sequencer.
        assertEq(feed.getTwapPrice(address(0xdead)), 2_000e18);

        seq.set(10, 1, T0 - 2 hours, T0 - 60, 10);
        vm.expectRevert(SequencerGuard.SequencerDown.selector);
        feed.getTwapPrice(address(0xdead));
    }

    function test_PriceFeed_RejectsStaleUptimeRound() public {
        PriceFeed feed = new PriceFeed();
        AggregatorMock price = new AggregatorMock(8);
        price.set(1, 2_000e8, T0 - 1 hours, T0 - 60, 1);
        feed.setPriceFeed(address(0xdead), address(price), 8);
        feed.setSequencerUptimeFeed(address(seq));

        seq.set(11, 0, T0 - 2 hours, T0 - 60, 10); // incomplete round
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        feed.getTwapPrice(address(0xdead));

        seq.set(11, 0, T0 - 2 hours, 0, 11); // zero updatedAt
        vm.expectRevert(SequencerGuard.SequencerFeedStale.selector);
        feed.getTwapPrice(address(0xdead));
    }

    function test_PriceFeed_RejectsGracePeriod() public {
        PriceFeed feed = new PriceFeed();
        AggregatorMock price = new AggregatorMock(8);
        price.set(1, 2_000e8, T0 - 1 hours, T0 - 60, 1);
        feed.setPriceFeed(address(0xdead), address(price), 8);
        feed.setSequencerUptimeFeed(address(seq));

        seq.set(10, 0, T0 - 30, T0 - 10, 10);
        vm.expectRevert(SequencerGuard.GracePeriodNotMet.selector);
        feed.getTwapPrice(address(0xdead));
    }

    function test_PriceFeed_NoUptimeFeedSkipsGate() public {
        PriceFeed feed = new PriceFeed();
        AggregatorMock price = new AggregatorMock(8);
        price.set(1, 2_000e8, T0 - 1 hours, T0 - 60, 1);
        feed.setPriceFeed(address(0xdead), address(price), 8);

        assertEq(feed.getTwapPrice(address(0xdead)), 2_000e18, "zero uptime feed is an explicit opt-out");
    }
}
