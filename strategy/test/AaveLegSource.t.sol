// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {DualPeggedSource, PeggedSource} from "./mocks/MockPeggedSource.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {MemberState} from "../src/MemberState.sol";
import {Profile} from "../src/Types.sol";

/*
 * AAVE's source for the leg's asset, checked at the leg's creation by its fixed facts, never by its
 * freshness: a pegged profile's adapter must name the profile's two feeds, in that order; a profile
 * without pegged feeds needs a source answering rounds of its own. A source the leg could never date as
 * its profile says would stall every sale and every unwind part that sells collateral.
 */
contract AaveLegSourceTest is AaveWorld {
    MockAggregator internal rate;
    MockAggregator internal base;
    Profile internal pegged;

    function setUp() public override {
        super.setUp();
        rate = new MockAggregator(8);
        base = new MockAggregator(8);
        // both feeds stale: a creation never reads their age
        rate.push(rate.id(1, 1), 1e8, vm.getBlockTimestamp() - 30 days);
        base.push(base.id(1, 1), int256(ETH_PRICE), vm.getBlockTimestamp() - 30 days);
        (, Profile memory p) = _peggedProfile(address(rate), address(base));
        pegged = p;
    }

    function _source(address s) internal {
        eth.aave.setPrice(address(eth.weth), ETH_PRICE, s);
    }

    function _refused(Profile memory p) internal {
        bytes memory params = legParams(eth);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, p, params);
    }

    function test_aPeggedAdapterNamingItsFeedsIsAccepted() public {
        _source(address(new PeggedSource(address(rate), address(base))));
        address l = this.makeMarketLeg(false, pegged, legParams(eth));
        (bytes32 id,,,,,,,,) = AaveV3LegReadings(l).assetProfile();
        assertEq(id, keccak256(abi.encode(uint8(3), bytes32(0), abi.encode(pegged))));
        // an adapter answering rounds of its own too, naming the two feeds: its fixed facts are right
        _source(address(new DualPeggedSource(address(rate), address(base), int256(ETH_PRICE))));
        this.makeMarketLeg(false, pegged, legParams(eth));
    }

    function test_aPeggedAdapterWithTheFeedsReversedIsRefused() public {
        _source(address(new PeggedSource(address(base), address(rate))));
        _refused(pegged);
    }

    function test_aPeggedAdapterNamingAnotherFeedIsRefused() public {
        MockAggregator other = new MockAggregator(8);
        _source(address(new PeggedSource(address(rate), address(other))));
        _refused(pegged);
        _source(address(new PeggedSource(address(other), address(base))));
        _refused(pegged);
        // a source that is no adapter at all (a plain feed, no getters)
        _source(address(eth.wethSource));
        _refused(pegged);
    }

    function test_aSourceWithoutRoundsIsRefusedForAProfileWithout() public {
        // the world's source has rounds: accepted
        this.makeMarketLeg(false, profileOf(eth, 30), legParams(eth));
        // a pegged adapter answers no rounds of its own
        _source(address(new PeggedSource(address(rate), address(base))));
        _refused(profileOf(eth, 30));
    }
}
