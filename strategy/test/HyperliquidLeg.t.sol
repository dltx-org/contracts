// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockCoreDepositWallet} from "./mocks/Mocks.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {HyperliquidLegState, HyperliquidModules, HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {ControlStore, MemberState, TransferStore} from "../src/MemberState.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {RouteMath} from "../src/lib/RouteMath.sol";
import {
    Assets,
    HyperliquidLegParams,
    HyperliquidSection,
    MemberInit,
    MemberTypes,
    Profile,
    Profiles,
    Sides,
    StrategyConfig
} from "../src/Types.sol";

/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCoolH {
    function cool(address target) external;
}

/// A precompile that burns all the gas it is given.
contract GasBurner {
    fallback() external {
        while (true) {}
    }
}

/*
 * The Hyperliquid leg on the contract route: no trading agent, the execution key's orders through the leg's own
 * CoreWriter within their bands, its leverage cap and its budget; margin out under the cap; the pinned
 * tokens' sales; the builder fee's rate; the section and the parameters checked at creation.
 */
contract HyperliquidLegTest is HyperCoreWorld {
    address internal constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint64 internal constant SETTLE_L1_BLOCKS = 260;

    /// The hub with capital added: the leg's run recorded, the world on HyperEVM.
    function _running() internal {
        _run(hubH);
        on(Domains.HYPEREVM);
    }

    /// The owner stops the strategy at its hub; the stop reaches the leg.
    function _stopH() internal {
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
    }

    function _order(bool isBuy, uint64 steps, bool reduceOnly) internal {
        vm.prank(_key());
        r(legH).order(isBuy, steps * STEP, reduceOnly, 0);
    }

    function _refusedOrder(bool isBuy, uint64 steps, bool reduceOnly, bytes4 err) internal {
        vm.prank(_key());
        vm.expectRevert(err);
        r(legH).order(isBuy, steps * STEP, reduceOnly, 0);
    }

    /// A growth sale in a later HyperCore block, once what was in flight has cleared.
    function _grow(uint64 steps) internal {
        core.setL1Block(core.l1Block() + 1_000);
        _order(false, steps, false);
    }

    function _ops() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(legH), bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    // ── the deployment ───────────────────────────────────────────────────────────────────────────────

    function test_theDeploymentIsHyperEvmsUsdcAndItsOwnModules() public {
        vm.expectRevert(HyperliquidLegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLegRoute).creationCode, abi.encode(USDC_ARBITRUM)));
        // a module of another leg type, or with another code hash
        AaveV3LegMarket aave = arbm.market;
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, hcModules(address(aave), address(hcUnwind)))));
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, hcModules(address(route), address(aave)))));
        HyperliquidModules memory m = hcModules(address(route), address(hcUnwind));
        m.routeHash = address(hcUnwind).codehash;
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, m)));
        assertEq(hcImpl.MEMBER_TYPE(), MemberTypes.HYPERCORE);
        assertEq(hcImpl.DEPLOYMENT(), keccak256(abi.encode(MemberTypes.HYPERCORE, USDC_HYPEREVM)));
        assertEq(hcImpl.ROUTE(), address(route));
        assertEq(hcImpl.UNWIND(), address(hcUnwind));
    }

    function test_theImplementationAndModulesCannotRunOnTheirOwn() public {
        MemberInit memory mi;
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcImpl.kernelInit(abi.encode(mi));
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        route.order(false, STEP, false, 0);
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        r(hcImpl).order(false, STEP, false, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        route.checkCreation(hcSection(), Assets.ETH, bytes32("ETH"), hcParamsBytes(hcParams()));
        // the creation's check is the leg's own: never routed
        vm.expectRevert(MemberState.Unsupported.selector);
        r(legH).checkCreation(hcSection(), Assets.ETH, bytes32("ETH"), hcParamsBytes(hcParams()));
    }

    // ── parameters and profiles ──────────────────────────────────────────────────────────────────────

    function test_creationStoresTheShortPartAndTheBounds() public view {
        (uint32 perp, bytes32 asset, uint8 szd, bytes32 profile) = legH.shortPart();
        assertEq(perp, PERP);
        assertEq(asset, Assets.ETH);
        assertEq(szd, 4);
        assertEq(profile, hcProfile);
        (uint16 bound, uint16 fast, uint16 budget, uint8 side, uint16 lev, uint16 grow, uint16 reduce) = legH.limits();
        assertEq(bound, ORDER_BP);
        assertEq(fast, 10);
        assertEq(budget, 100);
        assertEq(side, Sides.SHORT);
        assertEq(lev, 1_000);
        assertEq(grow, GROW_BP);
        assertEq(reduce, REDUCE_BP);
    }

    function _valid(HyperliquidLegParams memory p) internal {
        this.makeHcLeg(address(hcImpl), hcProfileOf(hcSection()), abi.encode(p));
    }

    function _refused(HyperliquidLegParams memory p) internal {
        _refusedParams(abi.encode(p));
    }

    function _refusedParams(bytes memory params) internal {
        Profile memory p = hcProfileOf(hcSection());
        vm.expectRevert(HyperliquidLegState.BadParams.selector);
        this.makeHcLeg(address(hcImpl), p, params);
    }

    /// The bounds, checked at the leg's creation. ETH at 25x: its maintenance rate 2 %, so a reduction's
    /// compounded cost is at most 100 bp.
    function test_theParamsBounds() public {
        HyperliquidLegParams memory p = hcParams();
        _valid(p);
        // exactly the struct's length
        _refusedParams(abi.encodePacked(abi.encode(p), uint256(0)));
        // the referral's opt-in: either bool, never another word
        p.hyperliquidReferral = true;
        _valid(p);
        bytes memory dirty = abi.encode(p);
        dirty[255] = 0x02;
        _refusedParams(dirty);
        // the short side only
        p = hcParams(); p.side = Sides.LONG; _refused(p);
        p = hcParams(); p.side = 0; _refused(p);
        // the order bound: 30 bp to 10 %
        p = hcParams(); p.orderBoundBp = 30; p.growBoundBp = 30; p.reduceBoundBp = 30; _valid(p);
        p = hcParams(); p.orderBoundBp = 29; p.growBoundBp = 20; p.reduceBoundBp = 15; _refused(p);
        p = hcParams(); p.orderBoundBp = 1_000; _valid(p);
        p = hcParams(); p.orderBoundBp = 1_001; _refused(p);
        // the fast fee to 50 bp, the fee budget above 0 to 5 %
        p = hcParams(); p.fastFeeCapBp = 50; _valid(p);
        p = hcParams(); p.fastFeeCapBp = 51; _refused(p);
        p = hcParams(); p.feeBudgetBp = 0; _refused(p);
        p = hcParams(); p.feeBudgetBp = 500; _valid(p);
        p = hcParams(); p.feeBudgetBp = 501; _refused(p);
        // the cap: 1x to 20x, and to the perp's max
        p = hcParams(); p.maxLeverageX100 = 100; _valid(p);
        p = hcParams(); p.maxLeverageX100 = 99; _refused(p);
        p = hcParams(); p.maxLeverageX100 = 2_000; _valid(p);
        p = hcParams(); p.maxLeverageX100 = 2_001; _refused(p);
        core.setMaxLeverage(PERP, 10);
        p = hcParams(); p.maxLeverageX100 = 1_000; _valid(p);
        p = hcParams(); p.maxLeverageX100 = 1_001; _refused(p);
        core.setMaxLeverage(PERP, 25);
        // the growth band: 10 bp to the order bound
        p = hcParams(); p.growBoundBp = 10; _valid(p);
        p = hcParams(); p.growBoundBp = 9; _refused(p);
        p = hcParams(); p.growBoundBp = 50; _valid(p);
        p = hcParams(); p.growBoundBp = 51; _refused(p);
        // the reduction band: 10 bp to the order bound
        p = hcParams(); p.reduceBoundBp = 10; _valid(p);
        p = hcParams(); p.reduceBoundBp = 9; _refused(p);
        p = hcParams(); p.reduceBoundBp = 50; _valid(p);
        p = hcParams(); p.reduceBoundBp = 51; _refused(p);
        // ... and its compounded cost (1 + r)(1 + 5 bp) - 1 at most mmr / 2 = 100 bp: 94 passes, 95 not
        p = hcParams(); p.orderBoundBp = 200; p.reduceBoundBp = 94; _valid(p);
        p = hcParams(); p.orderBoundBp = 200; p.reduceBoundBp = 95; _refused(p);
        // BTC's 40x: 57 passes, 58 not
        core.setMaxLeverage(PERP, 40);
        p = hcParams(); p.orderBoundBp = 200; p.reduceBoundBp = 57; _valid(p);
        p = hcParams(); p.orderBoundBp = 200; p.reduceBoundBp = 58; _refused(p);
        core.setMaxLeverage(PERP, 25);
    }

    function _profileRefused(Profile memory p) internal {
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeHcLeg(address(hcImpl), p, hcParamsBytes(hcParams()));
    }

    /// The section as HyperCore shows it: its perp's coin and size decimals, the profile's underlying that
    /// coin, the section's holding the short's id derived from it; a profile without the leg's section.
    function test_checkProfileRefusesWrongFacts() public {
        HyperliquidSection memory s = hcSection();
        s.szDecimals = 5;
        _profileRefused(hcProfileOf(s));
        s = hcSection();
        s.perpCoin = bytes32("BTC"); // HyperCore's perp 1 is ETH
        Profile memory p = hcProfileOf(s);
        p.underlying = bytes32("BTC");
        _profileRefused(p);
        p = hcProfileOf(hcSection());
        p.sections[0].holding = Assets.BTC; // an ETH perp reporting as BTC
        _profileRefused(p);
        s = hcSection();
        s.perp = 10_000; // a spot market, not a perp
        _profileRefused(hcProfileOf(s));
        s = hcSection();
        s.perpCoin = bytes32(0);
        _profileRefused(hcProfileOf(s));
    }

    /// The section's coin is the profile's underlying: an ETH perp in a profile of BTC is refused.
    function test_hyperliquid_coin_is_underlying() public {
        Profile memory p = hcProfileOf(hcSection());
        p.underlying = bytes32("BTC");
        _profileRefused(p);
        // the same section in a profile of ETH is accepted
        this.makeHcLeg(address(hcImpl), hcProfileOf(hcSection()), hcParamsBytes(hcParams()));
    }

    /// A profile with no section for the Hyperliquid leg's member type: its creation is refused.
    function test_profile_section_missing() public {
        Profile memory p = hcProfileOf(hcSection());
        p.sections[0].memberType = MemberTypes.AAVE_V3_ARBITRUM;
        _profileRefused(p);
    }

    /// The perp's read runs with a capped gas: a precompile that burns all it is given refuses the profile
    /// at a bounded cost, never by starving the creation.
    function test_aBurningPerpReadRefusesTheProfileAtABoundedCost() public {
        Part[] memory parts = _kindOf(MemberTypes.HYPERCORE, Domains.HYPEREVM, address(hcImpl), hcParamsBytes(hcParams()));
        StrategyConfig memory c = _list(parts, hcProfileOf(hcSection()), "burning read", RELEASE);
        vm.etch(address(0x80a), type(GasBurner).runtimeCode);
        on(Domains.HYPEREVM);
        uint256 g = gasleft();
        (bool ok, bytes memory out) =
            address(builder).call{gas: 5_000_000}(abi.encodeCall(builder.createRemote, (OWNER, c, 1)));
        g -= gasleft();
        assertFalse(ok);
        assertEq(bytes4(out), MemberState.BadProfile.selector);
        assertLt(g, 1_000_000, "the read's cap, not the call's gas");
    }

    // ── no agent ─────────────────────────────────────────────────────────────────────────────────────

    /// Every function an agent route needed is gone: an agent's proposal and applies, the referral
    /// setup, the owner's signed order, the residue sweep, the cancels, the stray close, the builder's
    /// approval. Each selector is refused as unknown.
    function test_noAgentEverExists() public {
        _running();
        bytes[18] memory calls = [
            abi.encodeWithSignature("proposeAgent(address)", address(0xA6E)),
            abi.encodeWithSignature("applyAgent()"),
            abi.encodeWithSignature("applyOwnerAgent()"),
            abi.encodeWithSignature("agent()"),
            abi.encodeWithSignature("setupAgent(address)", address(0xA6E)),
            abi.encodeWithSignature("endSetup()"),
            abi.encodeWithSignature(
                "ownerOrder(uint32,bool,uint64,uint64,uint8,bytes32,uint256,bytes)", 1, true, 1, 1, 4, bytes32(0), 0, ""
            ),
            abi.encodeWithSignature("proposeSweep(address)", address(1)),
            abi.encodeWithSignature("sweepResidue(uint64,address)", 150, address(1)),
            abi.encodeWithSignature("cancel(uint32,bool,uint128)", 1, true, 1),
            abi.encodeWithSignature("closeStray(uint32)", 2),
            abi.encodeWithSignature("approveBuilder()"),
            abi.encodeWithSignature("applyBuilderFee()"),
            abi.encodeWithSignature("setBuilderFee(uint16)", 1),
            abi.encodeWithSignature("builderFee()"),
            abi.encodeWithSignature("cancelBuilderFee(bytes32,uint256,bytes)", bytes32(0), 0, ""),
            abi.encodeWithSignature("routeOwnerAction(uint8,address)", 1, address(1)),
            abi.encodeWithSignature("exitStep(((uint32,bool,uint128)[],uint32[],(uint32,uint64)[]))", new bytes(0))
        ];
        address[2] memory callers = [_key(), STRANGER];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < 2; ++j) {
                vm.prank(callers[j]);
                (bool ok, bytes memory out) = address(legH).call(calls[i]);
                assertFalse(ok);
                assertEq(bytes4(out), MemberState.Unsupported.selector);
            }
        }
        // the cancel's own selectors, by their encoding
        bytes memory raw = abi.encodeWithSignature("cancelResting((uint32,bool,uint128)[])", new bytes(0));
        (bool ok2, bytes memory out2) = address(legH).call(raw);
        assertFalse(ok2);
        assertEq(bytes4(out2), MemberState.Unsupported.selector);
        assertEq(_count(), 0, "no CoreWriter action");
    }

    // ── the contract route's order ───────────────────────────────────────────────────────────────────

    function test_marketIsAlwaysThePerp() public {
        _running();
        core.setOracle(2, 1_000_000, 5); // another perp, never named
        _grow(1_000);
        (uint32 asset,,,,,,) = _lastOrder();
        assertEq(asset, PERP);
        _position(-1_000, EQUITY);
        _order(true, 1_000, true);
        (asset,,,,,,) = _lastOrder();
        assertEq(asset, PERP);
    }

    function test_iocWithItsClientId() public {
        _running();
        uint64 limit = RouteMath.limitFor(PX, PX, GROW_BP, false, 4); // growth: the growth band
        assertEq(limit, HyperCore.boundedPx(uint256(PX) * 1e6, GROW_BP, false, 2));
        assertLt(limit, HyperCore.boundedPx(uint256(PX) * 1e6, REDUCE_BP, false, 2));
        uint128 cloid = 0x1234_5678_9abc_def0_1122_3344_5566_7788;
        uint64 ops = _ops();
        vm.expectEmit(address(legH));
        emit HyperliquidLegState.RouteOrder(cloid, false, 1_000 * STEP, limit, false);
        vm.prank(_key());
        r(legH).order(false, 1_000 * STEP, false, cloid);
        (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif, uint128 sentCloid) = _lastOrder();
        assertEq(asset, PERP);
        assertFalse(isBuy);
        assertEq(px, limit);
        assertEq(sz, 1_000 * STEP);
        assertFalse(ro);
        assertEq(tif, 3);
        assertEq(sentCloid, cloid);
        assertEq(_ops(), ops + 1, "counted");
    }

    function test_onlyTheRunsKeyAndWholeSteps() public {
        vm.prank(_key());
        vm.expectRevert(MemberState.NotExecution.selector); // the creation's run is group 0's
        r(legH).order(false, 1_000 * STEP, false, 0);
        _running();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        r(legH).order(false, 1_000 * STEP, false, 0);
        vm.prank(GROUP_KEY(GROUP + 1));
        vm.expectRevert(MemberState.NotExecution.selector);
        r(legH).order(false, 1_000 * STEP, false, 0);
        vm.prank(_key());
        vm.expectRevert(RouteMath.BadSize.selector);
        r(legH).order(false, 1_000 * STEP + 1, false, 0);
        vm.prank(_key());
        vm.expectRevert(RouteMath.BadSize.selector);
        r(legH).order(false, 0, false, 0);
        // no mark read: nothing is sent
        core.setMark(PERP, 0);
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x806)));
        r(legH).order(false, 1_000 * STEP, false, 0);
        core.setMark(PERP, PX);
        // stopped: the key is out
        _stopH();
        vm.prank(_key());
        vm.expectRevert(MemberState.Unwinding.selector);
        r(legH).order(true, STEP, true, 0);
        assertEq(_count(), 0);
    }

    /// Reductions: reduce-only at `reduceBoundBp` from both prices (a buy's ceiling from the lower, a
    /// sale's floor from the higher), never more than the position, never the wrong way.
    function test_reductionsAlwaysAllowedWithinTheReduceBand() public {
        _running();
        _position(-10_000, EQUITY); // 1 ETH short
        // a short closes by buying
        _refusedOrder(false, 1_000, true, HyperliquidLegState.NotGrowth.selector);
        // never more than the position
        _refusedOrder(true, 10_001, true, HyperliquidLegState.OrderTooLarge.selector);
        // flat: nothing to reduce
        _position(0, EQUITY);
        _refusedOrder(false, 1, true, HyperliquidLegState.OrderTooLarge.selector);
        _refusedOrder(true, 1, true, HyperliquidLegState.NotGrowth.selector);
        // the mark 1 % above the oracle: the buy's ceiling comes from the oracle, within 15 bp of both
        uint64 mark = PX * 101 / 100;
        core.setMark(PERP, mark);
        _position(-10_000, EQUITY);
        _order(true, 10_000, true);
        (, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif,) = _lastOrder();
        assertTrue(isBuy);
        assertTrue(ro);
        assertEq(sz, 10_000 * STEP);
        assertEq(tif, 3);
        assertEq(px, HyperCore.boundedPx(uint256(PX) * 1e6, REDUCE_BP, true, 2)); // the reduce band, not growth's
        assertLt(px, HyperCore.boundedPx(uint256(PX) * 1e6, GROW_BP, true, 2));
        assertLe(px, uint256(PX) * 1e6 * (10_000 + REDUCE_BP) / 10_000);
        assertLe(px, uint256(mark) * 1e6 * (10_000 + REDUCE_BP) / 10_000);
        // a long closes by selling, its floor from the higher price (the mark)
        _position(10_000, EQUITY);
        _order(false, 4_000, true);
        (, isBuy, px,,,,) = _lastOrder();
        assertFalse(isBuy);
        assertEq(px, HyperCore.boundedPx(uint256(mark) * 1e6, REDUCE_BP, false, 2));
        assertGe(px, uint256(mark) * 1e6 * (10_000 - REDUCE_BP) / 10_000);
        assertGe(px, uint256(PX) * 1e6 * (10_000 - REDUCE_BP) / 10_000);
        // in the block of an unsettled growth, the budget spent, across a mark-oracle gap: still sent
        core.setMark(PERP, PX);
        _position(0, EQUITY);
        for (uint256 i; i < 4; ++i) {
            _grow(100_000);
        }
        uint64 lastGrowth = core.l1Block();
        core.setMark(PERP, mark);
        _position(-100_000, EQUITY);
        _order(true, 100_000, true);
        assertEq(core.l1Block(), lastGrowth);
        (, isBuy,, sz, ro,,) = _lastOrder();
        assertTrue(isBuy && ro);
        assertEq(sz, 100_000 * STEP);
    }

    function test_growthWithinTheBandCapAndBudget() public {
        _running();
        // isolated
        core.setIsolated(address(legH), uint16(PERP), true);
        _refusedOrder(false, 1_000, false, HyperliquidLegState.Isolated.selector);
        core.setIsolated(address(legH), uint16(PERP), false);
        // the wrong side: a short never grows by buying
        _refusedOrder(true, 1_000, false, HyperliquidLegState.NotGrowth.selector);
        // crossing zero: a long position on a short strategy
        _position(500, EQUITY);
        _refusedOrder(false, 1_000, false, HyperliquidLegState.NotGrowth.selector);
        _position(0, EQUITY);
        // under Hyperliquid's $10: 40 steps at the growth band's sale price, 249,500, is $9.98
        assertEq(RouteMath.pxOf(RouteMath.limitFor(PX, PX, GROW_BP, false, 4), 4, false), 249_500);
        _refusedOrder(false, 40, false, HyperliquidLegState.BelowMinimum.selector);
        _grow(41);
        // a quarter of the cap ($25,000 of $100,000) at most
        core.setL1Block(core.l1Block() + 1_000);
        _refusedOrder(false, 100_001, false, HyperliquidLegState.OrderTooLarge.selector);
        // the mark more than 20 bp from the oracle (of the mark), either way
        core.setMark(PERP, 250_510);
        _refusedOrder(false, 1_000, false, HyperliquidLegState.MarkOracleGap.selector);
        core.setMark(PERP, 250_500);
        _order(false, 1_000, false);
        core.setMark(PERP, 249_500);
        core.setL1Block(core.l1Block() + 1_000);
        _refusedOrder(false, 1_000, false, HyperliquidLegState.MarkOracleGap.selector);
        core.setMark(PERP, 249_501);
        _order(false, 1_000, false);
        core.setMark(PERP, PX);
        // the 24-hour budget: one cap, full again after a day, four quarters of it, then nothing
        vm.warp(vm.getBlockTimestamp() + 2 days);
        for (uint256 i; i < 4; ++i) {
            _grow(100_000);
        }
        core.setL1Block(core.l1Block() + 1_000);
        _refusedOrder(false, 41, false, HyperliquidLegState.GrowthBudget.selector);
        // +12 h: half of it back
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _grow(100_000);
        _grow(100_000);
        core.setL1Block(core.l1Block() + 1_000);
        _refusedOrder(false, 41, false, HyperliquidLegState.GrowthBudget.selector);
        // the bucket's size follows the account: half the equity, half the cap
        vm.warp(vm.getBlockTimestamp() + 2 days);
        core.setMargin(0, address(legH), EQUITY / 2, 0, 0);
        for (uint256 i; i < 4; ++i) {
            _grow(50_000);
        }
        core.setL1Block(core.l1Block() + 1_000);
        _refusedOrder(false, 41, false, HyperliquidLegState.GrowthBudget.selector);
    }

    /// The cap at the mark AND at the oracle: `ntlPos + n ≤ L × (accountValue − w)`, and
    /// `|szi| × O + steps × O ≤ L × (E_O − w_O)` with `E_O = accountValue + szi × (O − M)`.
    function test_theCapAtTheMarkAndAtTheOracle() public {
        _running();
        uint64 st = 8_000; // 0.8 ETH
        // the mark 1 % above the oracle: at the oracle the order passes; at the mark it would not
        uint64 o = PX;
        uint64 m = PX * 101 / 100;
        core.setMark(PERP, m);
        _position(-390_000, EQUITY);
        uint64 px = RouteMath.pxOf(RouteMath.limitFor(o, m, GROW_BP, false, 4), 4, false);
        int256 eO = int256(EQUITY) + int256(-390_000) * (int256(uint256(o)) - int256(uint256(m)));
        assertLe(100 * (390_000 * uint256(o) + st * uint256(o)), 1_000 * uint256(eO - int256(RouteMath.worstFill(st, o, px))));
        assertGt(100 * (390_000 * uint256(m) + st * uint256(m)), 1_000 * (uint256(uint64(EQUITY)) - RouteMath.worstFill(st, m, px)));
        _refusedOrder(false, st, false, HyperliquidLegState.CapExceeded.selector);
        // the oracle 1 % above the mark: at the mark it passes, at the oracle (the equity re-valued) not
        o = PX * 101 / 100;
        m = PX;
        core.setOracle(PERP, o, 4);
        core.setMark(PERP, m);
        _position(-380_000, EQUITY);
        px = RouteMath.pxOf(RouteMath.limitFor(o, m, GROW_BP, false, 4), 4, false);
        eO = int256(EQUITY) + int256(-380_000) * (int256(uint256(o)) - int256(uint256(m)));
        assertLe(100 * (380_000 * uint256(m) + st * uint256(m)), 1_000 * (uint256(uint64(EQUITY)) - RouteMath.worstFill(st, m, px)));
        assertGt(100 * (380_000 * uint256(o) + st * uint256(o)), 1_000 * uint256(eO - int256(RouteMath.worstFill(st, o, px))));
        _refusedOrder(false, st, false, HyperliquidLegState.CapExceeded.selector);
        // no equity left after the worst fill
        core.setOracle(PERP, PX, 4);
        core.setMark(PERP, PX);
        _position(0, 1);
        _refusedOrder(false, 41, false, HyperliquidLegState.CapExceeded.selector);
    }

    /// Equity one unit over maintenance (ETH at 25x: mmr = 1/50), half the position bought back at the
    /// band's edge plus the fee leaves the account above maintenance, its leverage lower.
    function test_aReductionAtTheSolvencyEdgeStaysAboveMaintenance() public {
        _running();
        uint64[2] memory oracles = [PX, PX * 1005 / 1000];
        for (uint256 i; i < 2; ++i) {
            core.setOracle(PERP, oracles[i], 4);
            uint256 n = 100_000 * uint256(PX); // 10 ETH short at the mark
            int64 e = int64(uint64(n / 50)) + 1;
            _position(-100_000, e);
            _order(true, 50_000, true);
            (,, uint64 limit,,,,) = _lastOrder();
            assertEq(limit, HyperCore.boundedPx(uint256(PX) * 1e6, REDUCE_BP, true, 2)); // the mark's band
            uint64 px = RouteMath.pxOf(limit, 4, true);
            uint256 e1 = uint256(uint64(e)) - RouteMath.worstFill(50_000, PX, px);
            uint256 n1 = 50_000 * uint256(PX);
            assertGe(e1 * 50, n1, "above maintenance");
            assertLe(n1 * uint256(uint64(e)), n * e1, "leverage not raised");
        }
    }

    /// A book pushed 1 % up, the oracle unchanged: growth waits; a protective buy is capped at the
    /// oracle's band, never the pushed mark's.
    function test_aPushedMark() public {
        _running();
        core.setMark(PERP, PX * 101 / 100);
        _refusedOrder(false, 1_000, false, HyperliquidLegState.MarkOracleGap.selector);
        _position(-10_000, EQUITY);
        _order(true, 10_000, true);
        (,, uint64 px,,,,) = _lastOrder();
        assertEq(px, HyperCore.boundedPx(uint256(PX) * 1e6, REDUCE_BP, true, 2));
        assertLt(px, HyperCore.boundedPx(uint256(PX * 101 / 100) * 1e6, REDUCE_BP, true, 2));
    }

    /// The order's CoreWriter action is action 1 with its seven fields only: no builder, ever.
    function test_noOrderCarriesABuilder() public {
        _running();
        _grow(1_000);
        _position(-1_000, EQUITY);
        _order(true, 1_000, true);
        for (uint256 i; i < _count(); ++i) {
            (uint24 id, bytes memory body) = _action(i);
            assertEq(id, 1, "orders only");
            assertEq(body.length, 7 * 32, "asset, side, price, size, reduce-only, tif, client id");
            (uint32 asset,,,,, uint8 tif,) = abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
            assertEq(asset, PERP);
            assertEq(tif, 3);
        }
        assertEq(_count(), 2);
    }

    // ── actions in flight ────────────────────────────────────────────────────────────────────────────

    function _fromMargin(uint64 amount) internal {
        vm.prank(_key());
        mg(legH).fromMargin(amount);
    }

    function _refusedFromMargin(uint64 amount, bytes4 err) internal {
        vm.prank(_key());
        vm.expectRevert(err);
        mg(legH).fromMargin(amount);
    }

    function _prime() internal {
        vm.prank(_key());
        mg(legH).prime();
    }

    function _refusedPrime(bytes4 err) internal {
        vm.prank(_key());
        vm.expectRevert(err);
        mg(legH).prime();
    }

    /// The record as the next action would see it.
    function _flight() internal view returns (HyperliquidStore.InFlight memory f) {
        (f.steps, f.px, f.debit, f.l1At, f.cutSteps, f.cutPx, f.cutL1At) = r(legH).inFlight();
    }

    /// The growth sale's limit in the mark's unit at the world's prices (both `PX`).
    function _growPx() internal pure returns (uint64) {
        return RouteMath.pxOf(RouteMath.limitFor(PX, PX, GROW_BP, false, 4), 4, false);
    }

    /// A $75,000 short on $10,000 of equity under a 10x cap: $25,000 of room.
    function _short75k() internal {
        _running();
        _position(-300_000, EQUITY);
    }

    /// Two growth sales in one HyperCore block, the reading unchanged between them: the second is checked
    /// with the first counted, so both pass only when they fit together.
    function test_twoGrowthOrdersInOneBlockPassOnlyTogether() public {
        _short75k();
        _order(false, 40_000, false); // $10,000
        _order(false, 40_000, false); // $10,000 more: $95,000 against ~$99,500
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.steps, 80_000);
        assertEq(f.px, _growPx());
        assertEq(f.l1At, core.l1Block());
        _refusedOrder(false, 40_000, false, HyperliquidLegState.CapExceeded.selector);
        // alone against the same reading, $15,000 fits; after another $15,000 in flight, it doesn't
        core.setL1Block(core.l1Block() + 1_000);
        _order(false, 60_000, false);
        _refusedOrder(false, 60_000, false, HyperliquidLegState.CapExceeded.selector);
    }

    /// At the cap's edge, exactly: the second order fits to the micro-dollar with the first's notional
    /// and worst fill counted, and one step more doesn't.
    function test_theSecondOrderFitsExactlyAtTheEdge() public {
        _short75k();
        uint64 px = _growPx();
        _order(false, 40_000, false);
        // the largest `st` with `75,000 + (40,000 + st) × M ≤ 10 × (E − wf(40,000) − wf(st))`, both at M
        uint64 st = 57_000; // about $14,250
        assertTrue(_fits(40_000, st, px));
        while (_fits(40_000, st + 1, px)) ++st;
        _refusedOrder(false, st + 1, false, HyperliquidLegState.CapExceeded.selector);
        _order(false, st, false);
    }

    function _fits(uint64 s, uint64 st, uint64 px) internal pure returns (bool) {
        uint256 left = 10 * (uint256(uint64(EQUITY)) - RouteMath.worstFill(s, PX, px) - RouteMath.worstFill(st, PX, px));
        return 300_000 * uint256(PX) + uint256(s + st) * PX <= left;
    }

    /// A margin out then a growth sale in one block, and the reverse: each checked with the other counted.
    function test_fromMarginAndGrowthInOneBlock() public {
        _short75k();
        _fromMargin(2_000e6); // $75,000 against 10 × $8,000
        assertEq(_flight().debit, 2_000e6);
        // $85,000 fits $10,000 of equity, not the $8,000 left
        _refusedOrder(false, 40_000, false, HyperliquidLegState.CapExceeded.selector);
        _order(false, 10_000, false); // $77,500 does
        // the reverse, a block later: the growth in flight counted in the margin out's cap
        core.setL1Block(core.l1Block() + 1_000);
        assertEq(_flight().l1At, 0, "cleared");
        _order(false, 40_000, false);
        _refusedFromMargin(2_000e6, HyperliquidLegState.CapExceeded.selector); // alone it fits
        _fromMargin(500e6);
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.steps, 40_000);
        assertEq(f.debit, 500e6);
    }

    /// An action HyperCore applied while still in flight is counted twice, once in the reading and once in
    /// the record: refused where the truth would pass. Only stricter.
    function test_anAppliedActionInFlightCountsTwice() public {
        _short75k();
        _order(false, 40_000, false);
        _position(-340_000, EQUITY); // applied: $85,000
        // the truth after another $10,000: $95,000 against ~$99,500; counted twice, $105,000
        _refusedOrder(false, 40_000, false, HyperliquidLegState.CapExceeded.selector);
        core.setL1Block(core.l1Block() + SETTLE_L1_BLOCKS);
        _order(false, 40_000, false);
    }

    /// The record clears at exactly `SETTLE_L1_BLOCKS` of HyperCore's clock after its latest action, not a
    /// block before; HyperEVM's blocks and time never clear it, so a stalled HyperCore holds it.
    function test_theRecordClearsOnHyperCoresClockOnly() public {
        _short75k();
        uint64 t0 = core.l1Block();
        _order(false, 60_000, false);
        core.setL1Block(t0 + 100);
        _fromMargin(100e6); // moves the half's clock to t0 + 100
        vm.roll(block.number + 10_000);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        _refusedOrder(false, 60_000, false, HyperliquidLegState.CapExceeded.selector);
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.steps, 60_000);
        assertEq(f.debit, 100e6);
        assertEq(f.l1At, t0 + 100);
        core.setL1Block(t0 + 100 + SETTLE_L1_BLOCKS - 1);
        assertEq(_flight().steps, 60_000, "a block before: still in flight");
        _refusedOrder(false, 60_000, false, HyperliquidLegState.CapExceeded.selector);
        core.setL1Block(t0 + 100 + SETTLE_L1_BLOCKS);
        f = _flight();
        assertEq(f.steps, 0);
        assertEq(f.px, 0);
        assertEq(f.debit, 0);
        assertEq(f.l1At, 0);
        _order(false, 60_000, false);
        assertEq(_flight().steps, 60_000, "a fresh record");
    }

    /// `prime` waits for an empty record, either half; its margin then joins it.
    function test_primeRefusedWhileAnythingIsInFlight() public {
        _running();
        _fromMargin(100e6);
        _refusedPrime(HyperliquidLegState.InFlight.selector);
        core.setL1Block(core.l1Block() + SETTLE_L1_BLOCKS);
        // a reduction alone in flight refuses it too
        _position(-1_000, EQUITY);
        _order(true, 1_000, true);
        _position(0, EQUITY);
        _refusedPrime(HyperliquidLegState.InFlight.selector);
        core.setL1Block(core.l1Block() + SETTLE_L1_BLOCKS);
        _prime();
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.debit, 1_200_000);
        assertEq(f.l1At, core.l1Block());
        _refusedPrime(HyperliquidLegState.InFlight.selector);
    }

    /// Reductions and `toMargin` lower the leverage: never refused by what is in flight, nor by a reading
    /// over the cap. A reduction joins the record on its own half and clock.
    function test_reductionsAndToMarginPassWhateverIsInFlight() public {
        _short75k();
        _order(false, 60_000, false);
        _position(-800_000, EQUITY); // 20x on a 10x cap
        uint64 t1 = core.l1Block() + 10;
        core.setL1Block(t1);
        _order(true, 1_000, true);
        _order(true, 2_000, true);
        (,, uint64 limit,, bool ro,,) = _lastOrder();
        assertTrue(ro);
        _usdcH().mint(address(legH), 50e6);
        vm.prank(_key());
        mg(legH).toMargin(50e6);
        assertEq(MockCoreDepositWallet(CDW).lastAmount(), 50e6);
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.cutSteps, 3_000);
        assertEq(f.cutPx, RouteMath.pxOf(limit, 4, true));
        assertEq(f.cutL1At, t1);
        assertEq(f.steps, 60_000, "the growth's half untouched");
        assertEq(f.l1At, t1 - 10, "and its clock");
        assertEq(f.debit, 0, "money in is never counted");
        // each half clears on its own clock
        core.setL1Block(t1 - 10 + SETTLE_L1_BLOCKS);
        f = _flight();
        assertEq(f.steps, 0);
        assertEq(f.cutSteps, 3_000);
        core.setL1Block(t1 + SETTLE_L1_BLOCKS);
        assertEq(_flight().cutSteps, 0);
    }

    /// A reduction sent while HyperCore's clock is unreadable still goes; its half is timed at the first
    /// block read since, by the next action that reads the clock and goes (another reduction, or here a
    /// `toMargin` after a full close, when no reduction is left to send), and clears 260 blocks later.
    function test_aReductionWithAnUnreadableClockIsTimedByTheNextAction() public {
        _running();
        _position(-1_000, EQUITY);
        uint64 t0 = core.l1Block();
        core.setL1Block(0);
        _order(true, 1_000, true); // the full close
        _position(0, EQUITY);
        uint64 t1 = t0 + 10 * SETTLE_L1_BLOCKS;
        core.setL1Block(t1);
        // the view reads it as timed now; the record keeps it untimed until an action writes it
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.cutSteps, 1_000);
        assertEq(f.cutL1At, t1);
        core.setL1Block(t1 + SETTLE_L1_BLOCKS);
        assertEq(_flight().cutL1At, t1 + SETTLE_L1_BLOCKS, "never cleared by a view alone");
        _refusedPrime(HyperliquidLegState.InFlight.selector);
        _usdcH().mint(address(legH), 10e6);
        vm.prank(_key());
        mg(legH).toMargin(10e6);
        uint64 t2 = t1 + SETTLE_L1_BLOCKS;
        assertEq(_flight().cutL1At, t2, "timed by toMargin");
        core.setL1Block(t2 + SETTLE_L1_BLOCKS - 1);
        _refusedPrime(HyperliquidLegState.InFlight.selector);
        core.setL1Block(t2 + SETTLE_L1_BLOCKS);
        assertEq(_flight().cutSteps, 0);
        _prime();
    }

    /// The spot-only `fromMargin` (no debit) times an untimed reduction too.
    function test_aSpotOnlyFromMarginTimesAnUntimedReduction() public {
        _running();
        _position(-1_000, EQUITY);
        core.setL1Block(0);
        _order(true, 1_000, true);
        core.setL1Block(5_000);
        core.setSpot(address(legH), 0, 100e8);
        _fromMargin(100e6);
        core.setL1Block(5_000 + SETTLE_L1_BLOCKS);
        assertEq(_flight().cutSteps, 0);
    }

    /// A reduction in flight was priced at its send. The price then falls 20%: the short's buy may still
    /// fill up to its old limit, a loss valued at today's price. A margin out the reading alone would let
    /// through, and that fill would then put over the cap, is refused.
    function test_aReductionPricedAtTheOldPriceCountsInAMarginOut() public {
        _short75k();
        _order(true, 100_000, true);
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.cutSteps, 100_000);
        // the price 20% down: the short of 300,000 steps gains $15,000, its notional $60,000
        uint64 m = PX * 4 / 5;
        core.setOracle(PERP, m, 4);
        core.setMark(PERP, m);
        int64 eq = EQUITY + 300_000 * int64(PX - m);
        _position(-300_000, eq);
        // the reduction's worst cost at today's price: its steps from today's price to its limit, and the fee
        uint256 cost = RouteMath.worstFill(f.cutSteps, m, f.cutPx);
        // the debit at which the fill at the limit puts the account over the cap: the 200,000 steps left
        // above 10 × (equity − cost − debit)
        uint64 over = uint64(uint256(uint64(eq)) - cost - 200_000 * uint256(m) / 10) + 1;
        // the reading alone (300,000 steps, nothing filled) has room for it
        assertLe(300_000 * uint256(m), 10 * (uint256(uint64(eq)) - over));
        _refusedFromMargin(over, HyperliquidLegState.CapExceeded.selector);
        // what the record allows: the reading's notional against the equity less the cost
        uint64 most = uint64(uint256(uint64(eq)) - cost - 300_000 * uint256(m) / 10);
        _refusedFromMargin(most + 1, HyperliquidLegState.CapExceeded.selector);
        _fromMargin(most);
    }

    /// The clock is HyperCore's or nothing: a 0x809 that reads 0 or fails refuses every leverage-raising
    /// action, never passes it.
    function test_aZeroOrFailedClockRefuses() public {
        _running();
        bytes memory failed = abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x809));
        core.setL1Block(0);
        _clockRefuses(failed);
        core.setL1Block(1_000);
        vm.mockCallRevert(address(0x809), "", "precompile error");
        _clockRefuses(failed);
        vm.clearMockedCalls();
        vm.etch(address(0x809), "");
        _clockRefuses(failed);
    }

    function _clockRefuses(bytes memory err) internal {
        vm.startPrank(_key());
        vm.expectRevert(err);
        r(legH).order(false, 1_000 * STEP, false, 0);
        vm.expectRevert(err);
        mg(legH).fromMargin(100e6);
        vm.expectRevert(err);
        mg(legH).prime();
        vm.stopPrank();
    }

    // ── margin out, prime ────────────────────────────────────────────────────────────────────────────

    /// Action `i` is CoreWriter 7, perp → spot, of `ntl` (USDC, 6 dp).
    function _assertToSpot(uint256 i, uint64 ntl) internal view {
        (uint24 id, bytes memory body) = _action(i);
        assertEq(id, 7);
        assertEq(body.length, 64);
        (uint64 amount, bool toPerp) = abi.decode(body, (uint64, bool));
        assertEq(amount, ntl);
        assertFalse(toPerp);
    }

    /// Action `i` is CoreWriter 13, spot USDC → the leg on HyperEVM, of `wei_` (Core wei, 8 dp).
    function _assertToEvm(uint256 i, uint64 wei_) internal view {
        (uint24 id, bytes memory body) = _action(i);
        assertEq(id, 13);
        (address to,, uint32 src, uint32 dst, uint64 token, uint64 amount) =
            abi.decode(body, (address, address, uint32, uint32, uint64, uint64));
        assertEq(to, USDC_SYSTEM);
        assertEq(src, type(uint32).max);
        assertEq(dst, type(uint32).max);
        assertEq(token, 0);
        assertEq(amount, wei_);
    }

    /// The book's deployer depresses the mark $0.10 under the oracle on a 40 ETH short. At the mark the short
    /// gains $4 of equity and sheds $4 of notional, so a $19.90 release fits there exactly; at the oracle
    /// (`E_O = accountValue + szi × (O − M)`) only $15.50 does.
    function test_fromMarginCapAtTheMarkAndTheOracle() public {
        _running();
        uint64 m = PX - 10;
        core.setMark(PERP, m);
        core.setPosition(address(legH), uint16(PERP), -400_000);
        core.setMargin(0, address(legH), 10_019_500_000, 0, 400_000 * m);
        assertEq(10 * (10_019_500_000 - 19_900_000), 400_000 * uint256(m));
        _refusedFromMargin(19_900_000, HyperliquidLegState.CapExceeded.selector);
        _refusedFromMargin(15_500_001, HyperliquidLegState.CapExceeded.selector);
        uint256 n = _count();
        _fromMargin(15_500_000);
        assertEq(_count(), n + 2);
        _assertToSpot(n, 15_500_000);
        _assertToEvm(n + 1, 15_500_000 * 100);
        // the mark above the oracle, the short at its cap there: not a micro-dollar
        core.setL1Block(core.l1Block() + 1_000);
        m = PX + 10;
        core.setMark(PERP, m);
        core.setMargin(0, address(legH), 10_000_400_000, 0, 400_000 * m);
        _refusedFromMargin(1, HyperliquidLegState.CapExceeded.selector);
        // flat, every dollar of margin can leave, never one more
        core.setMark(PERP, PX);
        _position(0, EQUITY);
        _refusedFromMargin(uint64(EQUITY) + 1, HyperliquidLegState.CapExceeded.selector);
        _fromMargin(uint64(EQUITY));
    }

    /// CoreWriter 7 landed, 13 dropped (no HYPE): the money waits on spot. The retry takes from margin only
    /// what spot lacks, checks the cap on that, and 13 sends it all.
    function test_fromMarginDebitsOnlyWhatIsMissing() public {
        _running();
        _position(-400_000, 10_070e6); // $100,000 short with $70 of room under the 10x cap
        core.setSpot(address(legH), 0, 40e8 + 99);
        core.setHold(address(legH), 0, 10e8);
        _refusedFromMargin(100e6 + 1, HyperliquidLegState.CapExceeded.selector);
        uint256 n = _count();
        _fromMargin(100e6);
        assertEq(_count(), n + 2);
        _assertToSpot(n, 70e6);
        _assertToEvm(n + 1, 100e8);
    }

    /// After a rally above the cap, money stranded on spot still comes back: a debit of 0 sends only
    /// CoreWriter 13, no cap, nothing added to what is in flight.
    function test_fromMarginSpotOnlyRetryAboveTheCap() public {
        _running();
        uint64 t0 = core.l1Block();
        _fromMargin(100e6);
        core.setSpot(address(legH), 0, 100e8);
        core.setOracle(PERP, 2 * PX, 4);
        core.setMark(PERP, 2 * PX);
        _position(-400_000, EQUITY); // 20x on a 10x cap
        core.setL1Block(t0 + 200);
        uint256 n = _count();
        _fromMargin(100e6);
        assertEq(_count(), n + 1);
        _assertToEvm(n, 100e8);
        HyperliquidStore.InFlight memory f = _flight();
        assertEq(f.debit, 100e6, "the first debit only");
        assertEq(f.l1At, t0, "its clock unmoved");
    }

    /// `prime` only while DEX 0 is flat (a position on any perp counts), and with nothing in flight.
    function test_primeOnlyFlat() public {
        _running();
        core.setMargin(0, address(legH), EQUITY, 0, 1);
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.NotFlat.selector);
        mg(legH).prime();
        core.setMargin(0, address(legH), EQUITY, 0, 0);
        uint256 n = _count();
        vm.prank(_key());
        mg(legH).prime();
        assertEq(_count(), n + 2);
        _assertToSpot(n, 1_200_000);
        _assertToEvm(n + 1, 5_000_000);
        _refusedPrime(HyperliquidLegState.InFlight.selector);
    }

    // ── the leg's own money ──────────────────────────────────────────────────────────────────────────

    /// Every USDC the leg holds is its own, wherever it came from: the key may deposit and send all of it.
    function test_theKeySpendsAllTheLegsUsdc() public {
        _running();
        _usdcH().mint(address(legH), 80e6);
        vm.startPrank(_key());
        mg(legH).toMargin(50e6);
        legH.send(0, 30e6, false, 0);
        vm.stopPrank();
        assertEq(_usdcH().balanceOf(address(legH)), 0);
        (uint256[4] memory sent,,) = legH.counters();
        assertEq(sent[0], 30e6);
    }

    /// The leg's fee budget set to `bp` (its word: size decimals, order bound, fast fee cap, then it).
    function _setFeeBudget(uint16 bp) internal {
        bytes32 slot = bytes32(uint256(0xc129cd89bc6ab640c400fa22e52132fc2a909a57a98ed840a6b5e32cd7759200) + 2);
        uint256 w = uint256(vm.load(address(legH), slot));
        w = (w & ~(uint256(0xffff) << 40)) | (uint256(bp) << 40);
        vm.store(address(legH), slot, bytes32(w));
        (,, uint16 budget,,,,) = legH.limits();
        assertEq(budget, bp);
    }

    /// A fast send of 200 USDC at the edge of a 1 bp budget on `value` (USDC, a multiple of 0.0001): Circle's
    /// fee one unit over it refused, exactly it sent; then a fresh window two days on.
    function _atTheEdge(uint256 value) internal {
        uint256 edge = value / 10_000;
        assertEq(edge * 10_000, value);
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legH.send(0, 200e6, true, edge + 1);
        vm.prank(_key());
        legH.send(0, 200e6, true, edge);
        vm.warp(vm.getBlockTimestamp() + 2 days);
    }

    /// Circle's fees count against a budget of `feeBudgetBp` of the leg's value before the send: refused one
    /// unit past it, sent at it, and what was spent counts in the next send of the same window.
    function test_aSendsCircleFeeIsChargedToTheBudget() public {
        _running();
        _setFeeBudget(1);
        // value: DEX 0's account value $1,000 + spot USDC $200 + the leg's own $300
        core.setMargin(0, address(legH), 1_000e6, 0, 0);
        core.setSpot(address(legH), 0, 200e8);
        _usdcH().mint(address(legH), 300e6);
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legH.send(0, 200e6, true, 150_001);
        vm.prank(_key());
        legH.send(0, 200e6, true, 150_000);
        // the budget is spent: one unit more is refused in the same window, on the value now ($1,300)
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legH.send(0, 50e6, true, 1);
        // a standard send pays Circle's minimum only: nothing here, so nothing charged
        vm.prank(_key());
        legH.send(0, 50e6, false, 0);
        (uint256[4] memory sent,,) = legH.counters();
        assertEq(sent[0], 250e6);
    }

    /// The value the budget is a share of counts each of its three parts: DEX 0's account value (never
    /// below zero), spot USDC (its total), and the leg's own USDC on HyperEVM.
    function test_theBudgetsValueCountsEachOfItsParts() public {
        _running();
        _setFeeBudget(1);
        // the leg's own USDC alone (what it sends is its own)
        core.setMargin(0, address(legH), 0, 0, 0);
        _usdcH().mint(address(legH), 200e6);
        _atTheEdge(200e6);
        // + DEX 0's account value
        core.setMargin(0, address(legH), 1_000e6, 0, 0);
        _usdcH().mint(address(legH), 200e6);
        _atTheEdge(1_200e6);
        // a negative account value counts as nothing
        core.setMargin(0, address(legH), -1_000e6, 0, 0);
        _usdcH().mint(address(legH), 200e6);
        _atTheEdge(200e6);
        // + spot USDC, its total (held included)
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setSpot(address(legH), 0, 500e8);
        core.setHold(address(legH), 0, 100e8);
        _usdcH().mint(address(legH), 200e6);
        _atTheEdge(700e6);
        // + the leg's USDC on HyperEVM, all of it
        core.setSpot(address(legH), 0, 0);
        _usdcH().mint(address(legH), 600e6);
        _atTheEdge(600e6);
    }

    // ── HYPE ─────────────────────────────────────────────────────────────────────────────────────────

    function test_hypeToSpotByTheKeyOrByAnyoneOnceStopped() public {
        vm.deal(address(legH), 1 ether);
        vm.deal(STRANGER, 1 ether);
        vm.deal(HYPE_SYSTEM, 1);
        // HYPE comes in from HyperCore only
        vm.prank(STRANGER);
        (bool ok, bytes memory out) = address(legH).call{value: 1}("");
        assertFalse(ok);
        assertEq(bytes4(out), MemberState.NotAllowed.selector);
        vm.prank(HYPE_SYSTEM);
        (ok,) = address(legH).call{value: 1}("");
        assertTrue(ok, "HYPE from HyperCore");
        _running();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        legH.topUpHype(0.1 ether);
        vm.prank(_key());
        vm.expectRevert(MemberState.ZeroAmount.selector);
        legH.topUpHype(0);
        uint64 ops = _ops();
        vm.prank(_key());
        legH.topUpHype(0.1 ether);
        assertEq(HYPE_SYSTEM.balance, 0.1 ether);
        _stopH();
        vm.prank(STRANGER);
        legH.topUpHype{value: 0.2 ether}(0.3 ether);
        assertEq(HYPE_SYSTEM.balance, 0.4 ether);
        assertEq(address(legH).balance, 0.8 ether + 1);
        assertEq(_ops(), ops, "no holding changed");
    }

    // ── the pinned tokens' sales ─────────────────────────────────────────────────────────────────────

    function test_residueSalesByTheKeyWhileRunningByAnyoneOnceStopped() public {
        _running();
        core.setSpot(address(legH), 235, 50e8); // $50 of USDE
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        r(legH).sellResidue(1);
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.BadAsset.selector);
        r(legH).sellResidue(4);
        uint64 ops = _ops();
        uint64 limit = HyperCore.boundedPx(1e8, ORDER_BP, false, 6);
        assertEq(limit, 99_500_000);
        vm.expectEmit(address(legH));
        emit HyperliquidLegState.ResidueSale(1, 50e8, limit);
        vm.prank(_key());
        r(legH).sellResidue(1);
        (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif,) = _lastOrder();
        assertEq(asset, 10_000 + 150, "USDE/USDC");
        assertFalse(isBuy);
        assertEq(px, limit);
        assertEq(sz, 50e8);
        assertFalse(ro);
        assertEq(tif, 3);
        assertEq(_ops(), ops + 1);
        // paced 20 blocks
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.TooEarly.selector);
        r(legH).sellResidue(1);
        vm.roll(block.number + 20);
        // under the $10 minimum: $9.95 at the bound
        core.setSpot(address(legH), 235, 10e8);
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.BelowMinimum.selector);
        r(legH).sellResidue(1);
        assertEq(_ops(), ops + 1, "a refusal counts nothing");

        // stopped: anyone, the HYPE above its fee reserve at its perp's oracle less the bound
        _stopH();
        core.setOracle(159, 400_000, 2); // HYPE at $40
        core.setSpot(address(legH), 150, 1e8 + 20_000); // 1 HYPE above the reserve
        uint256 n = _count();
        vm.prank(STRANGER);
        r(legH).sellResidue(0);
        assertEq(_count(), n + 1);
        (asset, isBuy, px, sz,,,) = _lastOrder();
        assertEq(asset, 10_000 + 107, "HYPE/USDC");
        assertFalse(isBuy);
        assertEq(sz, 1e8);
        assertEq(px, HyperCore.boundedPx(40e8, ORDER_BP, false, 6));
        // a stablecoin whole, by anyone
        core.setSpot(address(legH), 268, 12e8 + 5e5); // USDT0, half a step beyond whole steps
        vm.prank(STRANGER);
        r(legH).sellResidue(2);
        (asset,,, sz,,,) = _lastOrder();
        assertEq(asset, 10_000 + 166, "USDT0/USDC");
        assertEq(sz, 12e8);
        // HYPE's oracle unreadable: nothing sold
        vm.roll(block.number + 20);
        core.setOracle(159, 0, 2);
        vm.prank(STRANGER);
        vm.expectRevert(HyperliquidLegState.BelowMinimum.selector);
        r(legH).sellResidue(0);
    }
}
