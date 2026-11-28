// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {PriceSource, PriceSourcePin} from "../src/lib/PriceSource.sol";

/// A feed that answers only its latest round, as an aggregate of several oracles may: `getRoundData`
/// reverts.
contract LatestOnlyFeed {
    uint8 public decimals = 8;
    int256 internal answer;
    uint256 internal updatedAt;

    function set(int256 a, uint256 u) external {
        (answer, updatedAt) = (a, u);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }

    function getRoundData(uint80) external pure returns (uint80, int256, uint256, uint256, uint80) {
        revert("UnsupportedFunction");
    }
}

contract LatestReader {
    function latestAt(address feed, uint256 t, uint256 maxAge) external view returns (bool, uint256, bytes4) {
        return PriceSource.latestAt(feed, t, maxAge);
    }

    function freshAt(PriceSourcePin memory pin, uint256 t) external view returns (bool, bytes4) {
        return PriceSource.freshAt(pin, t);
    }
}

/*
 * A latest read takes the answer and `updatedAt` from `latestRoundData()` alone: a feed answering no
 * `getRoundData` is read, and a stale, zero or future round is still refused, as a reason, never a revert.
 */
contract PriceSourceLatestTest is Test {
    uint256 internal constant T = 1_800_000_000;
    LatestOnlyFeed internal feed;
    LatestReader internal r;

    function setUp() public {
        feed = new LatestOnlyFeed();
        r = new LatestReader();
    }

    function test_aFeedAnsweringOnlyItsLatestRoundIsRead() public {
        feed.set(2_000e8, T - 60);
        (bool ok, uint256 price, bytes4 why) = r.latestAt(address(feed), T, 1 hours);
        assertTrue(ok);
        assertEq(price, 2_000e18);
        assertEq(why, bytes4(0));
        PriceSourcePin memory pin = PriceSourcePin(bytes32("ETH"), PriceSource.KIND_FEED, address(feed), address(0), 1 hours);
        (ok,) = r.freshAt(pin, T);
        assertTrue(ok, "the snapshot's freshness too");
    }

    function test_aStaleRoundIsRefused() public {
        feed.set(2_000e8, T - 1 hours - 1);
        (bool ok,, bytes4 why) = r.latestAt(address(feed), T, 1 hours);
        assertFalse(ok);
        assertEq(why, PriceSource.StalePrice.selector);
    }

    function test_aZeroAnswerIsRefused() public {
        feed.set(0, T - 60);
        (bool ok,, bytes4 why) = r.latestAt(address(feed), T, 1 hours);
        assertFalse(ok);
        assertEq(why, PriceSource.StalePrice.selector);
        feed.set(-1, T - 60);
        (ok,, why) = r.latestAt(address(feed), T, 1 hours);
        assertFalse(ok);
        assertEq(why, PriceSource.StalePrice.selector);
    }

    function test_aFutureOrUnsetRoundIsRefused() public {
        feed.set(2_000e8, T + 1);
        (bool ok,, bytes4 why) = r.latestAt(address(feed), T, 1 hours);
        assertFalse(ok);
        assertEq(why, PriceSource.BadRound.selector);
        feed.set(2_000e8, 0);
        (ok,, why) = r.latestAt(address(feed), T, 1 hours);
        assertFalse(ok);
        assertEq(why, PriceSource.BadRound.selector);
    }
}
