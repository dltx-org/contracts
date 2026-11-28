// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains, lossInWindow} from "./Helpers.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockERC20, MockToken} from "./mocks/Mocks.sol";
import {MockSwapPool} from "./mocks/MockAave.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {DualPeggedSource, HostilePeggedSource, PeggedSource} from "./mocks/MockPeggedSource.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveModules, AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {Hub} from "../src/Hub.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {ControlStore, MemberState, TransferStore} from "../src/MemberState.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {AaveLegParams, AaveSection, MemberInit, MemberTypes, Profile} from "../src/Types.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";

/*
 * The AAVE V3 family leg: its market as deployment data (Ethereum without a sequencer or rewards,
 * Arbitrum with both), its parameters and its profile section checked at its creation, the execution
 * key's market calls within their bounds, and the rewards path.
 */
/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCool {
    function cool(address target) external;
}

contract AaveLegTest is AaveWorld {

    function m(AaveV3Leg l) internal pure returns (AaveV3LegMarket) {
        return AaveV3LegMarket(address(l));
    }

    function rd(AaveV3Leg l) internal pure returns (AaveV3LegReadings) {
        return AaveV3LegReadings(address(l));
    }

    function _floor(AaveV3Leg l) internal view returns (uint64 f) {
        (f,,,,) = l.limits();
    }

    // ── the deployment ───────────────────────────────────────────────────────────────────────────────

    function test_theRewardsPathIsDeploymentData() public {
        _run(hubE);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.NoRewards.selector);
        rw(legE).claimRewards();
        vm.expectRevert(AaveV3LegState.NoRewards.selector);
        rw(legE).swapReward(1, 0);
        (address[2] memory sources, address reward,, address pool,,,) = rw(legE).rewardPins();
        assertEq(sources[0], address(0));
        assertEq(reward, address(0));
        assertEq(pool, address(0));
        // the Arbitrum market's path is its own deployment's
        (sources, reward,, pool,,,) = rw(legA).rewardPins();
        assertEq(sources[0], address(rewards));
        assertEq(reward, address(arb));
        assertEq(pool, address(arbPool));
    }

    function test_aHalfSetRewardsPathIsRefused() public {
        AaveDeployment memory d = eth.d;
        d.rewardsController = address(rewards);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3Leg).creationCode, abi.encode(d, modulesOf(eth))));
        // whole but its pool not trading the reward against USDC
        d = arbm.d;
        d.rewardPool = address(eth.pool);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
    }

    function test_theDeploymentIsChecked() public {
        AaveDeployment memory d = eth.d;
        d.sequencer = address(seqFeed); // the Ethereum type with a sequencer feed
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        d = eth.d;
        d.memberType = MemberTypes.HUB;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        d = eth.d;
        d.maxOracleBoundBp = 0;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        d.maxOracleBoundBp = 501;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        // a receiver naming another pool
        d = eth.d;
        d.receiver = address(arbm.aave);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
    }

    function test_aModuleOfAnotherDeploymentIsRefused() public {
        AaveDeployment memory d = eth.d;
        d.maxOracleBoundBp = 100;
        AaveModules memory other = modulesBuilt(d);
        // a module built for 500 bp beside an implementation for 100 bp, each of the six in turn
        for (uint256 i; i < 6; ++i) {
            vm.expectRevert(MemberBase.BadModule.selector);
            this.deployInit(abi.encodePacked(type(AaveV3Leg).creationCode, abi.encode(d, withModule(other, modulesOf(eth), i))));
        }
        AaveV3Leg ok = new AaveV3Leg(d, other);
        assertEq(ok.MEMBER_TYPE(), MemberTypes.AAVE_V3_ETHEREUM);
        assertEq(legA.MEMBER_TYPE(), MemberTypes.AAVE_V3_ARBITRUM);
        assertEq(ok.DEPLOYMENT(), keccak256(abi.encode(d)));
    }

    function test_theImplementationAndModulesCannotRunOnTheirOwn() public {
        MemberInit memory mi;
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.impl.kernelInit(abi.encode(mi));
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.market.swap(0, true, 1, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.market.checkSection(sectionOf(eth, 30), keccak256("dltx.asset.ETH"));
        // the section's check is the leg's own: never routed
        vm.expectRevert(MemberState.Unsupported.selector);
        m(legE).checkSection(sectionOf(eth, 30), keccak256("dltx.asset.ETH"));
    }

    // ── parameters and profiles ──────────────────────────────────────────────────────────────────────

    function test_creationStoresTheProfileTheBoundsAndThePoolSet() public view {
        (bytes32 id, address asset, uint8 decimals, address aAsset, bool t0, bytes32 holding, uint16 minBound,
            address rate, uint32 rateAge) = rd(legA).assetProfile();
        assertEq(id, arbm.profile);
        assertEq(asset, address(arbm.weth));
        assertEq(decimals, 18);
        assertEq(aAsset, address(arbm.aWeth));
        (address[] memory pools, uint24[] memory fees) = rd(legA).poolSet();
        assertEq(pools.length, 1);
        assertEq(pools[0], address(arbm.pool));
        assertEq(fees[0], 500);
        assertEq(t0, address(arbm.weth) < USDC_ARBITRUM);
        assertEq(holding, keccak256("dltx.asset.ETH"));
        assertEq(minBound, 30);
        assertEq(rate, address(0));
        assertEq(rateAge, 0);
        (uint64 floor, uint16 bound, uint16 loss, uint16 fast, bool paused) = legA.limits();
        assertEq(floor, 1.2e18);
        assertEq(bound, 100);
        assertEq(loss, 100);
        assertEq(fast, 10);
        assertFalse(paused);
    }

    /// Ethereum's leg of `logic` on the market's profile and `params`; reverts as the creation does.
    function makeEthLeg(address logic, bytes memory params) external returns (address leg) {
        (, leg) = makeLeg(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, logic, profileOf(eth, 30), params);
    }

    function _valid(bytes memory params) internal {
        this.makeEthLeg(address(eth.impl), params);
    }

    function _refusedParams(bytes memory params) internal {
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        this.makeEthLeg(address(eth.impl), params);
    }

    function test_theOwnersBoundCannotExceedTheDeploymentsCeiling() public {
        AaveDeployment memory d = eth.d;
        d.maxOracleBoundBp = 100;
        AaveV3Leg l = implOf(d);
        this.makeEthLeg(address(l), abi.encode(AaveLegParams(1.2e18, 100, 100, 10, poolsOf(eth.pool), 0, 0)));
        bytes memory over = abi.encode(AaveLegParams(1.2e18, 101, 100, 10, poolsOf(eth.pool), 0, 0));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        this.makeEthLeg(address(l), over);
        // the 500 bp deployment takes it
        _valid(abi.encode(AaveLegParams(1.2e18, 101, 100, 10, poolsOf(eth.pool), 0, 0)));
    }

    function test_theParamsBounds() public {
        _valid(abi.encode(AaveLegParams(1.05e18, 30, 500, 50, poolsOf(eth.pool), 0, 0)));
        _valid(abi.encode(AaveLegParams(3e18, 500, 0, 0, poolsOf(eth.pool), 0, 0)));
        bytes[6] memory bad = [
            abi.encode(AaveLegParams(1.04e18, 100, 100, 10, poolsOf(eth.pool), 0, 0)), // floor too low
            abi.encode(AaveLegParams(3.01e18, 100, 100, 10, poolsOf(eth.pool), 0, 0)), // floor too high
            abi.encode(AaveLegParams(1.2e18, 29, 100, 10, poolsOf(eth.pool), 0, 0)), // under the section's floor
            abi.encode(AaveLegParams(1.2e18, 100, 501, 10, poolsOf(eth.pool), 0, 0)), // loss budget
            abi.encode(AaveLegParams(1.2e18, 100, 100, 51, poolsOf(eth.pool), 0, 0)), // fast fee
            abi.encodePacked(abi.encode(AaveLegParams(1.2e18, 100, 100, 10, poolsOf(eth.pool), 0, 0)), uint256(0)) // trailing word
        ];
        for (uint256 i; i < bad.length; ++i) {
            _refusedParams(bad[i]);
        }
        // a bound at a pool's fee (30 bp fee tier: 3000 / 100), at the section's floor of 30: refused for
        // a set holding that pool, wherever it stands in it
        _valid(abi.encode(AaveLegParams(1.2e18, 30, 100, 10, poolsOf(eth.pool), 0, 0)));
        _valid(abi.encode(AaveLegParams(1.2e18, 31, 100, 10, poolsOf(eth.pool3), 0, 0)));
        _valid(abi.encode(AaveLegParams(1.2e18, 31, 100, 10, poolsOf(eth.pool, eth.pool3), 0, 0)));
        _refusedParams(abi.encode(AaveLegParams(1.2e18, 30, 100, 10, poolsOf(eth.pool3), 0, 0)));
        _refusedParams(abi.encode(AaveLegParams(1.2e18, 30, 100, 10, poolsOf(eth.pool, eth.pool3), 0, 0)));
    }

    /// The pool set is checked at the leg's creation: 1 to 4 pools first, zero after them, none twice,
    /// each the receiver's router's factory's pool for (WETH, USDC) at its own fee tier; anything else
    /// `BadParams`.
    function test_thePoolSetIsCheckedAtAdmission() public {
        // a pool of the right pair and fee that the receiver's factory does not list
        MockSwapPool stray = new MockSwapPool(address(eth.weth), USDC_ETHEREUM, 500);
        // the factory's pool for another pair: WETH against another token
        MockToken dai = new MockToken(18);
        MockSwapPool otherPair = new MockSwapPool(address(eth.weth), address(dai), 500);
        eth.aave.setPool(address(eth.weth), address(dai), 500, address(otherPair));
        // a pool reporting another fee than the one the factory lists it under
        MockSwapPool wrongFee = new MockSwapPool(address(eth.weth), USDC_ETHEREUM, 100);
        eth.aave.setPool(address(eth.weth), USDC_ETHEREUM, 10_000, address(wrongFee));
        address[4][9] memory bad;
        bad[0][0] = address(stray); // wrong factory
        bad[1][0] = address(otherPair); // wrong pair
        bad[2][0] = address(wrongFee); // wrong fee
        bad[3][0] = address(arbm.pool); // another market's pool
        bad[4] = poolsOf(eth.pool, eth.pool); // twice
        bad[5][1] = address(eth.pool); // a gap first
        (bad[6][0], bad[6][2]) = (address(eth.pool), address(eth.pool3)); // a gap inside
        // bad[7]: no pool at all
        bad[8] = poolsOf(eth.pool, stray); // a stray one second
        for (uint256 i; i < bad.length; ++i) {
            _refusedParams(abi.encode(AaveLegParams(1.2e18, 100, 100, 10, bad[i], 0, 0)));
        }
        // four pools, the most, all the factory's: accepted, stored in their order
        MockSwapPool p1 = new MockSwapPool(address(eth.weth), USDC_ETHEREUM, 100);
        MockSwapPool p4 = new MockSwapPool(address(eth.weth), USDC_ETHEREUM, 10_000);
        eth.aave.setPool(address(eth.weth), USDC_ETHEREUM, 100, address(p1));
        eth.aave.setPool(address(eth.weth), USDC_ETHEREUM, 10_000, address(p4));
        address[4] memory four = [address(eth.pool3), address(eth.pool), address(p1), address(p4)];
        address made = this.makeEthLeg(address(eth.impl), abi.encode(AaveLegParams(1.2e18, 101, 100, 10, four, 0, 0)));
        (address[] memory pools, uint24[] memory fees) = rd(AaveV3Leg(payable(made))).poolSet();
        assertEq(pools.length, 4);
        for (uint256 i; i < 4; ++i) {
            assertEq(pools[i], four[i]);
            assertEq(fees[i], MockSwapPool(four[i]).fee());
        }
    }

    /// A leg reads only its own member type's section: a profile without one is refused, and the section
    /// of another chain's market names a token that is no reserve here.
    function test_profile_section_missing() public {
        // the Ethereum profile (its one section AAVE V3 Ethereum's) for the Arbitrum leg, and the other way
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(true, profileOf(eth, 30), legParams(arbm));
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, profileOf(arbm, 30), legParams(eth));
        // Ethereum's section as Arbitrum's: its WETH is no reserve of Arbitrum's market
        Profile memory p = profileWithSection(MemberTypes.AAVE_V3_ARBITRUM, sectionOf(eth, 30), keccak256("dltx.asset.ETH"));
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(true, p, legParams(arbm));
        // each its own
        this.makeMarketLeg(true, profileOf(arbm, 30), legParams(arbm));
        this.makeMarketLeg(false, profileOf(eth, 30), legParams(eth));
    }

    function test_checkProfileRefusesWrongFacts() public {
        AaveSection memory s;
        s = sectionOf(eth, 30);
        s.assetDecimals = 8;
        _refused(s);
        s = sectionOf(eth, 30);
        s.aAsset = address(eth.aUsdc);
        _refused(s);
        s = sectionOf(eth, 30);
        s.assetIsToken0 = !s.assetIsToken0;
        _refused(s);
        s = sectionOf(eth, 30);
        s.minBoundBp = 0; // no floor
        _refused(s);
        _refused(profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, sectionOf(eth, 30), keccak256("dltx.asset.USD")));
        s = sectionOf(eth, 30);
        s.rateDescription = bytes32("WETH / ETH"); // a description with no feed
        _refused(s);
        s = sectionOf(eth, 30);
        s.asset = USDC_ETHEREUM;
        _refused(s);
        // the reserve frozen
        s = sectionOf(eth, 30);
        eth.aave.setConfiguration(address(eth.weth), eth.aave.GOOD_CONFIG() | (1 << 57));
        _refused(s);
        eth.aave.setConfiguration(address(eth.weth), eth.aave.GOOD_CONFIG());
        this.makeMarketLeg(false, profileOf(eth, 30), legParams(eth));
        // the reward or its aToken as the long, at the market with a rewards path
        s = sectionOf(arbm, 30);
        s.asset = address(arb);
        s.aAsset = address(aArb);
        s.assetIsToken0 = address(arb) < USDC_ARBITRUM;
        Profile memory p = profileWithSection(MemberTypes.AAVE_V3_ARBITRUM, s, keccak256("dltx.asset.ETH"));
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(true, p, legParams(arbm));
    }

    function _refused(AaveSection memory s) internal {
        _refused(profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, keccak256("dltx.asset.ETH")));
    }

    function _refused(Profile memory p) internal {
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, p, legParams(eth));
    }

    /// A creation never waits for AAVE's source to be live: a stale one still creates the leg.
    function test_theSourcesLivenessAtTheListingNotAtTheCreation() public {
        vm.warp(vm.getBlockTimestamp() + 26 hours);
        address l = this.makeMarketLeg(false, profileOf(eth, 30), legParams(eth));
        (bytes32 id,,,,,,,,) = rd(AaveV3Leg(payable(l))).assetProfile();
        assertEq(id, eth.profile);
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    function test_marketCallsOnlyByTheRunsGroupKeyAndNeverWhileRevoked() public {
        eth.weth.mint(address(legE), 2e18);
        vm.prank(_key());
        vm.expectRevert(MemberState.NotExecution.selector); // the creation's run is group 0's
        legE.supply(1e18);
        _run(hubE);
        vm.prank(GROUP_KEY(2));
        vm.expectRevert(MemberState.NotExecution.selector);
        legE.supply(1e18);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        m(legE).swap(0, true, 1e17, 0);
        vm.prank(_key());
        legE.supply(1e18);
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18);
        // the owner stops: the key is out while the unwind runs, and once it has cleared itself
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        (,,, bool revoked, bool unwinding,,) = legE.control();
        assertTrue(revoked && unwinding);
        vm.startPrank(_key());
        vm.expectRevert(MemberState.Unwinding.selector);
        legE.supply(1e18);
        vm.expectRevert(MemberState.Unwinding.selector);
        m(legE).swap(0, true, 1e17, 0);
        vm.stopPrank();
        _clearUnwinding(address(legE));
        vm.startPrank(_key());
        vm.expectRevert(MemberState.Revoked.selector);
        legE.supply(1e18);
        vm.expectRevert(MemberState.Revoked.selector);
        IAaveLegUnwind(address(legE)).borrow(1e6);
        vm.expectRevert(MemberState.Revoked.selector);
        m(legE).swap(0, true, 1e17, 0);
        vm.expectRevert(MemberState.Revoked.selector);
        m(legE).repayWithCollateral(0, 1e6, 1);
        vm.stopPrank();
    }

    /// The unwind's flag cleared, as its end leaves it: `revoked` stays.
    function _clearUnwinding(address leg) internal {
        bytes32 slot = ControlStore.SLOT;
        uint256 w = uint256(vm.load(leg, slot));
        w &= ~(uint256(0xff) << 144); // `unwinding`, after runEpoch (8 bytes), group (8), runActive and revoked
        vm.store(leg, slot, bytes32(w));
        (,,, bool revoked, bool unwinding,,) = AaveV3Leg(payable(leg)).control();
        assertTrue(revoked && !unwinding);
    }

    function test_supplyBorrowRepayWithdrawWithinTheFloor() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.startPrank(_key());
        legE.supply(1e18);
        IAaveLegUnwind(address(legE)).borrow(1_000e6);
        assertEq(eth.vDebt.balanceOf(address(legE)), 1_000e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(legE)), 1_000e6);
        IAaveLegUnwind(address(legE)).repay(400e6);
        assertEq(eth.vDebt.balanceOf(address(legE)), 600e6);
        // repay is capped at what the leg holds
        IAaveLegUnwind(address(legE)).repay(10_000e6);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0);
        vm.expectRevert(MemberState.ZeroAmount.selector);
        IAaveLegUnwind(address(legE)).repay(1);
        legE.withdraw(address(eth.weth), 0.5e18);
        assertEq(eth.weth.balanceOf(address(legE)), 0.5e18);
        vm.expectRevert(AaveV3LegState.BadAsset.selector);
        legE.withdraw(address(eth.aWeth), 1);
        legE.setEMode(1);
        assertEq(eth.aave.eMode(address(legE)), 1);
        vm.stopPrank();
        // under the owner's floor: every borrow, withdrawal and e-mode change refused
        eth.aave.setHealth(1.19e18);
        vm.startPrank(_key());
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        IAaveLegUnwind(address(legE)).borrow(1e6);
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        legE.withdraw(address(eth.weth), 1);
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        legE.setEMode(0);
        vm.stopPrank();
    }

    function test_theKeysPauseStopsSupplyAndBorrowOnly() public {
        _run(hubE);
        eth.weth.mint(address(legE), 2e18);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        legE.pause(true);
        vm.startPrank(_key());
        legE.supply(1e18);
        IAaveLegUnwind(address(legE)).borrow(100e6);
        vm.expectEmit(address(legE));
        emit AaveV3LegState.Paused(true);
        legE.pause(true);
        vm.expectRevert(AaveV3LegState.IsPaused.selector);
        legE.supply(1e18);
        vm.expectRevert(AaveV3LegState.IsPaused.selector);
        IAaveLegUnwind(address(legE)).borrow(1e6);
        IAaveLegUnwind(address(legE)).repay(50e6);
        legE.withdraw(address(eth.weth), 0.1e18);
        m(legE).swap(0, true, 0.1e18, 0);
        legE.pause(false);
        legE.supply(1e18);
        vm.stopPrank();
    }

    function test_swapsBothWaysWithinTheBound() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        uint64 ops = _ops(address(legE));
        vm.startPrank(_key());
        uint256 out = m(legE).swap(0, true, 1e18, 0);
        assertEq(out, 2_500e6);
        assertEq(eth.weth.balanceOf(address(legE)), 0);
        assertEq(eth.pool.lastZeroForOne(), address(eth.weth) < USDC_ETHEREUM);
        out = m(legE).swap(0, false, 2_500e6, 0);
        assertEq(out, 1e18);
        assertEq(eth.pool.lastZeroForOne(), USDC_ETHEREUM < address(eth.weth));
        vm.stopPrank();
        assertEq(_ops(address(legE)), ops + 2);
        assertEq(lossInWindow(address(legE)), 0);
        // 1.5 % under AAVE's price: below the signed 1 % bound
        _atOracle(eth, 150);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        m(legE).swap(0, true, 1e18, 0);
        // 0.5 % under: within the bound, its loss counted at AAVE's price
        _atOracle(eth, 50);
        vm.prank(_key());
        m(legE).swap(0, true, 1e18, 0);
        assertEq(lossInWindow(address(legE)), 12.5e8);
        // a caller's own minimum above the bound
        eth.weth.mint(address(legE), 1e18);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        m(legE).swap(0, true, 1e18, 2_490e6);
    }

    /// The money namespace's `opCount` (word 13: `reportSeq`, then `opCount`).
    function _ops(address l) internal view returns (uint64) {
        return uint64(uint256(vm.load(l, bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    function test_theLossBudgetSpansTwoDays() public {
        // a leg whose owner allows 0.1 % a day
        (Hub tightHub, AaveV3Leg leg) =
            _pairOnEthereum("tight leg", abi.encode(AaveLegParams(1.2e18, 100, 10, 10, poolsOf(eth.pool), 0, 0)));
        address l = address(leg);
        _run(tightHub); // run 2 in GROUP, the owner's run recorded at the leg (the creation's is 1)
        eth.weth.mint(l, 2e18);
        _atOracle(eth, 2); // 0.02 %: 0.5 USD a sale of 1 WETH
        vm.prank(_key());
        m(leg).swap(0, true, 1e18, 0);
        assertEq(lossInWindow(address(leg)), 0.5e8);
        // the budget: 0.1 % of the equity before the sale, about 5 USD; this sale loses 7.5
        _atOracle(eth, 30);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.OverBudget.selector);
        m(leg).swap(0, true, 1e18, 0);
        // the next day counts yesterday's too, the day after only its own
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _prices();
        assertEq(lossInWindow(address(leg)), 0.5e8);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _prices();
        assertEq(lossInWindow(address(leg)), 0);
    }

    function test_aSaleWaitsForAFreshPriceAndTheSequencer() public {
        _run(hubE);
        _run(hubA);
        eth.weth.mint(address(legE), 1e18);
        arbm.weth.mint(address(legA), 1e18);
        // AAVE's source silent past its heartbeat
        vm.warp(vm.getBlockTimestamp() + 26 hours);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legE).swap(0, true, 1e18, 0);
        _prices();
        // Arbitrum's sequencer down: its sales wait; Ethereum has none to wait for
        on(Domains.ARBITRUM);
        seqFeed.setStatus(2, 1, vm.getBlockTimestamp());
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legA).swap(0, true, 1e18, 0);
        // back up, but within its grace hour
        seqFeed.setStatus(3, 0, vm.getBlockTimestamp());
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legA).swap(0, true, 1e18, 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _prices();
        vm.prank(_key());
        m(legA).swap(0, true, 1e18, 0);
        on(Domains.ETHEREUM);
        vm.prank(_key());
        m(legE).swap(0, true, 1e18, 0);
    }

    /// A pegged profile's source is read by the two feeds the profile names (where the deployment
    /// accepts pegged sources: Ethereum's), each under its own age, their product AAVE's price within
    /// 1 bp; a profile with rounds never reads an adapter without them.
    function test_aPeggedSourceIsDatedByItsComponents() public {
        _run(hubE);
        eth.weth.mint(address(legE), 4e18);
        on(Domains.ETHEREUM);
        MockAggregator rate = new MockAggregator(8);
        MockAggregator base = new MockAggregator(8);
        uint256 t = vm.getBlockTimestamp();
        rate.push(rate.id(1, 1), 1e8, t - 25 hours);
        base.push(base.id(1, 1), int256(ETH_PRICE), t - 70 minutes);
        address source = address(new PeggedSource(address(rate), address(base)));
        // the leg's profile has rounds: an adapter without them is no source it can date
        eth.aave.setPrice(address(eth.weth), ETH_PRICE, source);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legE).swap(0, true, 1e18, 0);
        bytes32 pegged = _peggedE(source, address(rate), address(base));
        (bytes32 id,,,,,,,,) = rd(legE).assetProfile();
        assertEq(id, pegged);
        vm.prank(_key());
        m(legE).swap(0, true, 1e18, 0);
        // the USD price a second past its own 70 minutes, though the rate's 25 h would pass it
        base.push(base.id(1, 2), int256(ETH_PRICE), t - 70 minutes - 1);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legE).swap(0, true, 1e18, 0);
        // the rate a second past its 25 h
        base.push(base.id(1, 3), int256(ETH_PRICE), t);
        rate.push(rate.id(1, 2), 1e8, t - 25 hours - 1);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legE).swap(0, true, 1e18, 0);
        // both fresh, but AAVE's answer 2 bp off its components' product, though within the owner's
        // 1 % bound: refused; 0.5 bp off, within the fixed 1 bp, accepted
        rate.push(rate.id(1, 3), 1e8, t);
        eth.aave.setPrice(address(eth.weth), ETH_PRICE * 10_002 / 10_000, source);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(legE).swap(0, true, 1e18, 0);
        eth.aave.setPrice(address(eth.weth), ETH_PRICE * 20_001 / 20_000, source);
        vm.prank(_key());
        m(legE).swap(0, true, 1e18, 0);
        eth.aave.setPrice(address(eth.weth), ETH_PRICE, source);
        vm.prank(_key());
        m(legE).swap(0, true, 1e18, 0);
    }

    /// A pegged profile binds its source's feeds and their order: an adapter naming them reversed (the
    /// ages then swapped: the USD price two hours old passes the rate's 25 h, the rate fresh passes
    /// 70 minutes, and the product is the same), naming another feed, or answering fresh rounds of its
    /// own while a feed is stale, is refused.
    function test_aPeggedProfileBindsItsFeedsAndTheirOrder() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        on(Domains.ETHEREUM);
        MockAggregator rate = new MockAggregator(8);
        MockAggregator base = new MockAggregator(8);
        MockAggregator other = new MockAggregator(8);
        uint256 t = vm.getBlockTimestamp();
        rate.push(rate.id(1, 1), 1e8, t);
        base.push(base.id(1, 1), int256(ETH_PRICE), t - 2 hours);
        other.push(other.id(1, 1), int256(ETH_PRICE), t);
        (, Profile memory p) = _peggedProfile(address(rate), address(base));
        _peggedE(address(new PeggedSource(address(rate), address(base))), address(rate), address(base));
        address[3] memory refused = [
            // reversed: the stale USD price read under the rate's 25 h
            address(new PeggedSource(address(base), address(rate))),
            // another USD feed, fresh, where the profile names `base`
            address(new PeggedSource(address(rate), address(other))),
            // both interfaces: fresh rounds of its own, the profile's USD feed two hours old
            address(new DualPeggedSource(address(rate), address(base), int256(ETH_PRICE)))
        ];
        for (uint256 i; i < refused.length; ++i) {
            eth.aave.setPrice(address(eth.weth), ETH_PRICE, refused[i]);
            vm.prank(_key());
            vm.expectRevert(AaveV3LegState.StalePrice.selector);
            m(legE).swap(0, true, 1e18, 0);
        }
        // the profile's own two, in order, the USD price fresh: accepted, the dual adapter too
        base.push(base.id(1, 2), int256(ETH_PRICE), t);
        vm.prank(_key());
        m(legE).swap(0, true, 0.5e18, 0);
        // a profile that names one feed only is refused at the creation, which never reads liveness
        AaveSection memory half = abi.decode(p.sections[0].data, (AaveSection));
        half.pegToBase = address(0);
        Profile memory halfProfile = profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, half, keccak256("dltx.asset.ETH"));
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, halfProfile, legParams(eth));
        // Arbitrum's deployment dates no pegged source: a pegged profile is refused there, its feeds fresh
        on(Domains.ARBITRUM);
        AaveSection memory onArbitrum = sectionOf(arbm, 30);
        (onArbitrum.assetToPeg, onArbitrum.pegToBase) = (address(rate), address(base));
        arbm.aave.setPrice(address(arbm.weth), ETH_PRICE, address(new PeggedSource(address(rate), address(base))));
        Profile memory pegArb = profileWithSection(MemberTypes.AAVE_V3_ARBITRUM, onArbitrum, keccak256("dltx.asset.ETH"));
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(true, pegArb, legParams(arbm));
        on(Domains.ETHEREUM);
    }

    /// A pegged source's getter that burns its gas, or answers a flood of data, fails the read alone: the
    /// sale is refused `StalePrice` within a bounded gas, never by running out of it.
    function test_aHostilePeggedSourceFailsWithinItsGas() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        on(Domains.ETHEREUM);
        MockAggregator rate = new MockAggregator(8);
        MockAggregator base = new MockAggregator(8);
        rate.push(rate.id(1, 1), 1e8, vm.getBlockTimestamp());
        base.push(base.id(1, 1), int256(ETH_PRICE), vm.getBlockTimestamp());
        _peggedE(address(new PeggedSource(address(rate), address(base))), address(rate), address(base));
        address[2] memory hostile = [
            address(new HostilePeggedSource(address(rate), address(base), true, 0)),
            address(new HostilePeggedSource(address(rate), address(base), false, 4_000))
        ];
        for (uint256 i; i < hostile.length; ++i) {
            eth.aave.setPrice(address(eth.weth), ETH_PRICE, hostile[i]);
            uint256 before = gasleft();
            vm.prank(_key());
            try m(legE).swap(0, true, 1e18, 0) {
                revert("sold");
            } catch (bytes memory reason) {
                assertEq(reason, abi.encodeWithSelector(AaveV3LegState.StalePrice.selector));
            }
            assertLt(before - gasleft(), 400_000, "bounded by the read's own gas");
        }
    }

    function test_repayWithCollateralWithinTheBound() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.startPrank(_key());
        legE.supply(1e18);
        IAaveLegUnwind(address(legE)).borrow(1_000e6);
        // more collateral than the debt at the reference plus the 1 % bound
        vm.expectRevert(AaveV3LegState.AboveBound.selector);
        m(legE).repayWithCollateral(0, 500e6, 0.2021e18);
        vm.stopPrank();
        // the receiver takes 0.5 % above the debt's value: within the bound
        eth.aave.setReceiverPremiumBp(50);
        vm.prank(_key());
        m(legE).repayWithCollateral(0, 500e6, 0.202e18);
        assertEq(eth.vDebt.balanceOf(address(legE)), 500e6);
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18 - 0.201e18);
        assertEq(lossInWindow(address(legE)), 2.5e8);
        // a repay that would lower the health factor
        eth.aave.setReceiverPremiumBp(0);
        eth.aave.setHealthAfterRepay(1.9e18);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.HealthFell.selector);
        m(legE).repayWithCollateral(0, 100e6, 0.0404e18);
    }

    function test_theCallbackOnlyDuringItsOwnSwap() public {
        vm.prank(address(eth.pool));
        vm.expectRevert(MemberState.NotAllowed.selector);
        legE.uniswapV3SwapCallback(1, 0, "");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        legA.uniswapV3SwapCallback(0, 1, "");
        vm.prank(address(arbPool));
        vm.expectRevert(MemberState.NotAllowed.selector);
        legA.uniswapV3SwapCallback(1, 1, "");
    }

    function test_sendsOnlyToItsMembers() public {
        _run(hubE);
        MockERC20(USDC_ETHEREUM).mint(address(legE), 100e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        legE.send(0, 100e6, false, 0);
        vm.prank(_key());
        vm.expectRevert(MemberState.NotReady.selector);
        legE.send(1, 100e6, false, 0);
        uint256 before = MockERC20(USDC_ETHEREUM).balanceOf(address(hubE));
        vm.prank(_key());
        legE.send(0, 100e6, false, 0);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hubE)), before + 100e6);
        (uint256[4] memory sent,,) = legE.counters();
        assertEq(sent[0], 100e6);
    }

    // ── the rewards path ─────────────────────────────────────────────────────────────────────────────

    function test_rewardsClaimedAndSoldByTheKey() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        rw(legA).claimRewards();
        vm.prank(_key());
        vm.expectEmit(address(legA));
        emit AaveV3LegState.RewardClaimed(1, 100e18);
        rw(legA).claimRewards();
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        bytes32[][] memory proofs = new bytes32[][](1);
        (tokens[0], amounts[0]) = (address(arb), 20e18);
        vm.prank(_key());
        rw(legA).claimMerkl(tokens, amounts, proofs);
        assertEq(arb.balanceOf(address(legA)), 120e18);
        // the reserve on as collateral: no sale until it is off
        arbm.aave.setCollateralOn(address(legA), address(arb), true);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.RewardCollateralOn.selector);
        rw(legA).swapReward(120e18, 0);
        vm.prank(_key());
        IAaveLegUnwind(address(legA)).collateralOff(address(arb));
        // at the feed: 0.5 USD each
        vm.prank(_key());
        uint256 out = rw(legA).swapReward(120e18, 0);
        assertEq(out, 60e6);
        assertEq(arb.balanceOf(address(legA)), 0);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(address(legA)), 60e6);
        // 1.5 % under the feed: below its 1 % bound
        arb.mint(address(legA), 10e18);
        _arbAtFeed(150);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        rw(legA).swapReward(10e18, 0);
        on(Domains.ETHEREUM);
    }

    function test_rewardsAreAnyonesOnceStoppedWithinTheBand() public {
        _run(hubA);
        vm.prank(OWNER);
        _ownerStop(address(hubA));
        relayAll();
        on(Domains.ARBITRUM);
        (,,, bool revoked, bool unwinding,,) = legA.control();
        assertTrue(revoked && unwinding);
        vm.prank(STRANGER);
        rw(legA).claimRewards();
        // the pool 0.8 % under the feed: beyond the band (min(50, 100 − 30) bp)
        _arbAtFeed(80);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.PoolOffOracle.selector);
        rw(legA).swapReward(type(uint256).max, 0);
        _arbAtFeed(0);
        vm.prank(STRANGER);
        rw(legA).swapReward(type(uint256).max, 0);
        assertEq(arb.balanceOf(address(legA)), 0);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(address(legA)), 50e6);
        on(Domains.ETHEREUM);
    }

    function test_theUnwindsRewardPartsAreTheLegsOwn() public {
        vm.expectRevert(MemberState.NotAllowed.selector);
        rw(legA).rewardPart(8);
        _run(hubA);
        // not while the run goes, even from itself
        on(Domains.ARBITRUM);
        vm.prank(address(legA));
        vm.expectRevert(MemberState.NotAllowed.selector);
        rw(legA).rewardPart(8);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubA));
        relayAll();
        on(Domains.ARBITRUM);
        arb.mint(address(legA), 4e18);
        arbm.aave.setCollateralOn(address(legA), address(arb), true);
        vm.startPrank(address(legA));
        rw(legA).rewardPart(9);
        rw(legA).rewardPart(8);
        vm.expectRevert(MemberState.Unsupported.selector);
        rw(legA).rewardPart(7);
        vm.stopPrank();
        assertEq(arb.balanceOf(address(legA)), 0);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(address(legA)), 2e6);
        on(Domains.ETHEREUM);
        // a market without a path has nothing to do
        _run(hubE);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        vm.prank(address(legE));
        rw(legE).rewardPart(8);
    }

    // ── what a stranger can count ────────────────────────────────────────────────────────────────────

    /// While anyone may claim and switch the reward's collateral off, a call that changes nothing counts
    /// no operation: a stranger cannot void a reading.
    function test_aClaimOfNothingCountsNoOperation() public {
        _run(hubA);
        vm.prank(OWNER);
        _ownerStop(address(hubA));
        relayAll();
        on(Domains.ARBITRUM);
        uint64 ops = _ops(address(legA));
        rewards.set(address(arb), 0);
        vm.startPrank(STRANGER);
        rw(legA).claimRewards();
        rw(legA).claimMerkl(new address[](0), new uint256[](0), new bytes32[][](0));
        IAaveLegUnwind(address(legA)).collateralOff(address(arb));
        vm.stopPrank();
        assertEq(_ops(address(legA)), ops);
        // each counts once it changes something
        rewards.set(address(arb), 1e18);
        vm.prank(STRANGER);
        rw(legA).claimRewards();
        assertEq(_ops(address(legA)), ops + 1);
        address[] memory tokens = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        (tokens[0], amounts[0]) = (USDC_ARBITRUM, 3e6);
        vm.prank(STRANGER);
        rw(legA).claimMerkl(tokens, amounts, new bytes32[][](1));
        assertEq(_ops(address(legA)), ops + 2);
        arbm.aave.setCollateralOn(address(legA), address(arb), true);
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legA)).collateralOff(address(arb));
        assertEq(_ops(address(legA)), ops + 3);
        on(Domains.ETHEREUM);
    }

    // ── the deployment's market facts ────────────────────────────────────────────────────────────────

    function test_aSequencerOnArbitrumOnlyAndNoneOnEthereum() public {
        AaveDeployment memory d = eth.d;
        d.sequencer = address(seqFeed);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        d = arbm.d;
        d.sequencer = address(0);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
    }

    function test_theRewardIsAnAaveReserveWithItsATokenAndAUsdFeed() public {
        on(Domains.ARBITRUM);
        // another aToken named
        AaveDeployment memory d = arbm.d;
        d.aRewardToken = address(arbm.aWeth);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        // a token the pool answers for with id 0 but whose reserve 0 is another asset
        MockToken r = new MockToken(18);
        MockToken ar = new MockToken(18);
        arbm.aave.setReserve(address(r), address(ar), address(0), arbm.aave.GOOD_CONFIG(), 0);
        arbm.aave.setReserve(address(0xA0), address(0xA1), address(0), arbm.aave.GOOD_CONFIG(), 0);
        d = arbm.d;
        d.rewardToken = address(r);
        d.aRewardToken = address(ar);
        d.rewardPool = address(new MockSwapPool(address(r), USDC_ARBITRUM, 3000));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        // reserve 0 itself is accepted
        arbm.aave.setReserve(address(r), address(ar), address(0), arbm.aave.GOOD_CONFIG(), 0);
        new AaveV3LegMarket(d);
        // a feed of 18 decimals, or one answering nothing positive
        MockAggregator f18 = new MockAggregator(18);
        f18.push(f18.id(1, 1), 0.5e18, vm.getBlockTimestamp());
        d = arbm.d;
        d.rewardFeed = address(f18);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        MockAggregator zero = new MockAggregator(8);
        zero.push(zero.id(1, 1), 0, vm.getBlockTimestamp());
        d.rewardFeed = address(zero);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        on(Domains.ETHEREUM);
    }
}
