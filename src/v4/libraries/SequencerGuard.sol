// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ISequencerUptimeAggregator {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/**
 * @title SequencerGuard
 * @notice [AUDIT S12-05] Single implementation of the Chainlink L2 sequencer
 *         uptime gate, shared by `PriceFeed` and the DEX-TWAP adapters
 *         (`UsdcTwapFeed`, `EthTwapFeed`) so none of them can drift.
 *
 * @dev Chainlink's canonical guidance is to reject `answer == 1` (down) and to
 *      wait `GRACE_PERIOD_TIME` after the sequencer comes back up, measured from
 *      `startedAt` (the timestamp of the round that reported it up). The previous
 *      code discarded `roundId`, `updatedAt` and `answeredInRound`, so:
 *        - a never-completed round (`answeredInRound < roundId`) passed, and
 *        - a frozen/dead uptime feed passed forever.
 *      Both are now rejected. `updatedAt` is deliberately bounded by
 *      `MAX_FEED_AGE` (7 days), not by the 1h grace period: a healthy uptime feed
 *      only publishes a new round when the status changes / on its heartbeat, so
 *      a 1h age bound would wrongly halt a quiet-but-up sequencer.
 *
 *      `feed == address(0)` keeps the existing opt-out for chains that do not
 *      publish an uptime feed (e.g. Unichain at the time of writing).
 */
library SequencerGuard {
    /// @dev Chainlink-recommended post-restart cool-down.
    uint256 internal constant GRACE_PERIOD_TIME = 3600;
    /// @dev A feed that has not published a round in this long is considered dead.
    uint256 internal constant MAX_FEED_AGE = 7 days;

    error SequencerDown();
    error GracePeriodNotMet();
    error SequencerFeedStale();

    function requireSequencerUp(address feed) internal view {
        if (feed == address(0)) return;

        (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) =
            ISequencerUptimeAggregator(feed).latestRoundData();

        // Only 0 (UP) is acceptable; 1 (DOWN) and any malformed value fail closed.
        if (answer != 0) revert SequencerDown();
        // Cool-down after the sequencer came back up. A zero/future `startedAt`
        // cannot establish that the cool-down elapsed.
        if (startedAt == 0 || startedAt > block.timestamp) revert GracePeriodNotMet();
        if (block.timestamp < startedAt + GRACE_PERIOD_TIME) revert GracePeriodNotMet();
        // The round must be complete and recent enough to prove liveness.
        if (answeredInRound < roundId) revert SequencerFeedStale();
        if (updatedAt == 0 || updatedAt > block.timestamp) revert SequencerFeedStale();
        if (block.timestamp - updatedAt > MAX_FEED_AGE) revert SequencerFeedStale();
    }
}
