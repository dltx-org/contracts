// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {AaveLegUnwindTest} from "./AaveLegUnwind.t.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {PeggedSource} from "./mocks/MockPeggedSource.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {Hub} from "../src/Hub.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {AaveSection, Assets, MemberTypes, Profile, Settings} from "../src/Types.sol";

/*
 * The AAVE V3 leg's residue and its sales' bounds (its local exit is `LocalExitAave.t.sol`'s): the
 * reward's collateral off under the same health rules as any reserve's; the key's reward sale charged to
 * the loss budget; Merkl claims of the reward and USDC only; a rate feed far under par stalls the sales;
 * the source's age is the profile's; a rate feed never beside a pegged source; no setting nor profile
 * switch while the leg unwinds.
 */
contract AaveLegResidueSalesTest is AaveLegUnwindTest {
    function test_anyonesRewardReserveOffNeverLowersTheHealthWhileADebtIsLeft() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        arbm.weth.mint(address(legA), 1e18);
        vm.prank(_key());
        legA.supply(1e18);
        arbm.aave.setDebt(address(legA), USDC_ARBITRUM, 100e6);
        arbm.aave.setCollateralOn(address(legA), address(arb), true);
        arbm.aave.setCollateralOn(address(legA), USDC_ARBITRUM, true);
        _stopA();
        on(Domains.ARBITRUM);
        arbm.aave.setHealth(2e18);
        arbm.aave.setHealthAfterCollateralOff(1.01e18);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        u(legA).collateralOff(address(arb));
        // above the floor but lower: refused too
        arbm.aave.setHealthAfterCollateralOff(1.5e18);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.HealthFell.selector);
        u(legA).collateralOff(address(arb));
        on(Domains.ETHEREUM);
    }

    function test_theKeysRewardSaleIsChargedToTheLossBudget() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        arb.mint(address(legA), 4e18);
        _prices();
        _arbAtFeed(50); // under the feed, within the key's 1 % floor
        // no equity: any loss is over the budget
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.OverBudget.selector);
        AaveV3LegRewards(address(legA)).swapReward(type(uint256).max, 0);
        on(Domains.ETHEREUM);
    }

    function test_merklClaimsTheRewardAndUsdcOnly() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        address[] memory tokens = new address[](2);
        (tokens[0], tokens[1]) = (address(arb), address(arbm.weth));
        uint256[] memory amounts = new uint256[](2);
        bytes32[][] memory proofs = new bytes32[][](2);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.BadAsset.selector);
        AaveV3LegRewards(address(legA)).claimMerkl(tokens, amounts, proofs);
        on(Domains.ETHEREUM);
    }

    function test_noSettingNorProfileSwitchWhileTheLegUnwinds() public {
        _positionE(0);
        _stopE();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.Unwinding.selector);
        LegOwner(address(legE)).setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.5e18)));
        bytes memory p = abi.encode(profileOf(eth, 30));
        vm.prank(address(hubE));
        vm.expectRevert(MemberState.Unwinding.selector);
        AaveV3LegMarket(address(legE)).switchProfile(p);
    }

    // ── the sales' reference ─────────────────────────────────────────────────────────────────────────

    /// A pair on Ethereum whose section is `s`, its run started, its leg holding 1 WETH.
    function _pairWith(AaveSection memory s) internal returns (Hub h, AaveV3Leg l) {
        on(Domains.ETHEREUM);
        Profile memory p = profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, Assets.ETH);
        (h, l) = _pair(eth, p, legParams(eth));
        _run(h);
        eth.weth.mint(address(l), 1e18);
        _prices();
        _atOracle(eth, 0);
    }

    function _sell(AaveV3Leg l) internal {
        vm.prank(_key());
        AaveV3LegMarket(address(l)).swap(0, true, 1e17, 0);
    }

    function _refusedSale(AaveV3Leg l, bytes4 err) internal {
        vm.prank(_key());
        vm.expectRevert(err);
        AaveV3LegMarket(address(l)).swap(0, true, 1e17, 0);
    }

    function test_aRateFarUnderParStallsTheSales() public {
        MockAggregator rate = new MockAggregator(8);
        rate.setDescription("WBTC / BTC");
        rate.push(rate.id(1, 1), 0.95e8, vm.getBlockTimestamp());
        AaveSection memory s = sectionOf(eth, 30);
        (s.rateFeed, s.rateDescription, s.rateMaxAge) = (address(rate), bytes32("WBTC / BTC"), 1 days);
        (, AaveV3Leg l) = _pairWith(s);
        _atOracle(eth, 500);
        _sell(l);
        rate.push(rate.id(1, 2), 0.85e8, vm.getBlockTimestamp());
        _refusedSale(l, AaveV3LegState.StalePrice.selector);
    }

    function test_theSourcesAgeIsTheProfiles() public {
        AaveSection memory s = sectionOf(eth, 30);
        s.sourceMaxAge = 1 hours;
        (, AaveV3Leg l) = _pairWith(s);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        _refusedSale(l, AaveV3LegState.StalePrice.selector);
        _prices();
        _atOracle(eth, 0);
        _sell(l);
    }

    function test_aSourcesAgeOutOfRangeIsRefused() public {
        AaveSection memory s = sectionOf(eth, 30);
        s.sourceMaxAge = 0;
        _refusedProfile(s);
        s.sourceMaxAge = 25 hours + 1;
        _refusedProfile(s);
        s.sourceMaxAge = 1 hours - 1;
        _refusedProfile(s);
    }

    function test_aRateFeedBesideAPeggedSourceIsRefused() public {
        MockAggregator rate = new MockAggregator(8);
        MockAggregator base = new MockAggregator(8);
        rate.setDescription("WBTC / BTC");
        eth.aave.setPrice(address(eth.weth), ETH_PRICE, address(new PeggedSource(address(rate), address(base))));
        AaveSection memory s = sectionOf(eth, 30);
        (s.assetToPeg, s.pegToBase) = (address(rate), address(base));
        this.makeMarketLeg(false, profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, Assets.ETH), legParams(eth));
        (s.rateFeed, s.rateDescription, s.rateMaxAge) = (address(rate), bytes32("WBTC / BTC"), 1 days);
        _refusedProfile(s);
    }

    function _refusedProfile(AaveSection memory s) internal {
        Profile memory p = profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, Assets.ETH);
        bytes memory params = legParams(eth);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, p, params);
    }
}
