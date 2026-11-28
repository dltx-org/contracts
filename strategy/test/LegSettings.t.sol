// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockToken} from "./mocks/Mocks.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {HyperliquidLegState} from "../src/HyperliquidLegState.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {Registry} from "../src/registry/Registry.sol";
import {AaveSection, Assets, Profile, Settings} from "../src/Types.sol";

/*
 * The settings of a leg, set by the owner at the leg, beside its hub or on another chain alike: the
 * Hyperliquid leg on HyperEVM and the AAVE V3 leg on Arbitrum (each on another chain than its hub) and the
 * AAVE V3 leg beside its hub on Ethereum, each value in force in the same call, within the creation's
 * bounds and the leg's other settings as they stand; nothing while the leg unwinds. A leg beside its hub
 * refuses only its own profile: its hub's profile switch moves it.
 */
contract LegSettingsTest is HyperCoreWorld {
    function _o(address leg) internal pure returns (LegOwner) {
        return LegOwner(leg);
    }

    function _set(address leg, uint8 key, uint256 value) internal {
        vm.prank(OWNER);
        _o(leg).setSetting(key, bytes32(value));
    }

    function _refused(address leg, uint8 key, uint256 value, bytes4 err) internal {
        vm.prank(OWNER);
        vm.expectRevert(err);
        _o(leg).setSetting(key, bytes32(value));
    }

    function _signed(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r_, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r_, s, v);
    }

    function _bounds() internal view returns (uint16 order, uint16 grow, uint16 reduce, uint16 lev) {
        (order,,,, lev, grow, reduce) = legH.limits();
    }

    function _floorA() internal view returns (uint64 floor) {
        (floor,,,,) = legA.limits();
    }

    // ── the Hyperliquid leg ──────────────────────────────────────────────────────────────────────────

    /// The order bound, narrower or wider, in force in the owner's call (the unwind's band and the
    /// protective sales read it from there); every other key alike.
    function test_hl_settings_in_force_at_once() public {
        on(Domains.HYPEREVM);
        vm.expectEmit(address(legH));
        emit HyperliquidLegRoute.SettingApplied(Settings.HL_ORDER_BOUND, bytes32(uint256(40)));
        _set(address(legH), Settings.HL_ORDER_BOUND, 40);
        (uint16 order,,,) = _bounds();
        assertEq(order, 40, "in force");
        _set(address(legH), Settings.HL_ORDER_BOUND, 80);
        (order,,,) = _bounds();
        assertEq(order, 80, "wider, at once too");
        _set(address(legH), Settings.HL_FAST_FEE_CAP, 5);
        _set(address(legH), Settings.HL_FEE_BUDGET, 50);
        _set(address(legH), Settings.HL_GROW_BOUND, 15);
        (, uint16 fast, uint16 budget,,, uint16 grow,) = legH.limits();
        assertEq(abi.encode(fast, budget, grow), abi.encode(uint16(5), uint16(50), uint16(15)));
        _set(address(legH), Settings.HL_GROW_BOUND, 30);
        (,,,,, grow,) = legH.limits();
        assertEq(grow, 30, "a wider growth band at once as well");
    }

    /// A lower leverage cap set while a margin release is in flight: in force at once, the release in
    /// flight counted against it, so the next release is refused until the first settles; then one that
    /// fits the lower cap goes.
    function test_lower_leverage_with_a_release_in_flight() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-300_000, EQUITY); // $75,000 short on $10,000, a 10x cap
        vm.prank(_key());
        mg(legH).fromMargin(1_000e6); // $75,000 against 10 × $9,000: fits
        _set(address(legH), Settings.HL_MAX_LEVERAGE, 900);
        (,,, uint16 lev) = _bounds();
        assertEq(lev, 900, "in force with the release in flight");
        // $1,000 more: $75,000 against 9 × $8,000 does not fit
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.CapExceeded.selector);
        mg(legH).fromMargin(1_000e6);
        core.setL1Block(core.l1Block() + 1_000); // the first release no longer in flight
        vm.prank(_key());
        vm.expectRevert(HyperliquidLegState.CapExceeded.selector);
        mg(legH).fromMargin(2_000e6); // 9 × $8,000
        vm.prank(_key());
        mg(legH).fromMargin(1_000e6); // 9 × $9,000 = $81,000 fits
    }

    /// The bands within the order bound, checked against the bounds as they stand at the call: a narrower
    /// order bound set first refuses wider bands; the bands set first fit the order bound as it stands.
    function test_cross_bounds_as_they_stand() public {
        on(Domains.HYPEREVM);
        _refused(address(legH), Settings.HL_REDUCE_BOUND, 60, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_GROW_BOUND, 60, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_GROW_BOUND, 9, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_ORDER_BOUND, 19, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_ORDER_BOUND, 1_001, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_MAX_LEVERAGE, 99, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_MAX_LEVERAGE, 2_600, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_FEE_BUDGET, 0, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_FAST_FEE_CAP, 51, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_ORDER_BOUND, uint256(1) << 16 | 40, HyperliquidLegState.BadParams.selector);
        // another type's key, or none of this leg's
        _refused(address(legH), Settings.AAVE_HEALTH_FLOOR, 1.5e18, MemberState.Unsupported.selector);
        _refused(address(legH), 26, 1, MemberState.Unsupported.selector);
        _refused(address(legH), Settings.PROFILE, 1, MemberState.Unsupported.selector);

        _set(address(legH), Settings.HL_ORDER_BOUND, 30);
        _refused(address(legH), Settings.HL_REDUCE_BOUND, 40, HyperliquidLegState.BadParams.selector);
        _refused(address(legH), Settings.HL_GROW_BOUND, 45, HyperliquidLegState.BadParams.selector);
        (uint16 order, uint16 grow, uint16 reduce,) = _bounds();
        assertEq(abi.encode(order, grow, reduce), abi.encode(uint16(30), GROW_BP, REDUCE_BP));
        // the order bound first, then the band within it
        _set(address(legH), Settings.HL_ORDER_BOUND, 50);
        _set(address(legH), Settings.HL_REDUCE_BOUND, 40);
        (,, reduce,) = _bounds();
        assertEq(reduce, 40);
    }

    // ── the AAVE leg on Arbitrum ─────────────────────────────────────────────────────────────────────

    /// The Arbitrum AAVE leg's settings at the leg, in force at once; the leg beside its hub on Ethereum
    /// takes its own as well, but for its profile (`NotHere`).
    function test_remote_aave_settings() public {
        on(Domains.ARBITRUM);
        _refused(address(legA), Settings.AAVE_HEALTH_FLOOR, 4e18, AaveV3LegState.BadParams.selector);
        _refused(address(legA), Settings.HL_ORDER_BOUND, 40, MemberState.Unsupported.selector);
        assertEq(_floorA(), 1.2e18);
        vm.expectEmit(address(legA));
        emit AaveV3Leg.SettingApplied(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.5e18)));
        _set(address(legA), Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        assertEq(_floorA(), 1.5e18, "in force");
        _set(address(legA), Settings.AAVE_DAILY_LOSS, 200);
        (,, uint16 loss,,) = legA.limits();
        assertEq(loss, 200);

        // a leg on its hub's chain: its own settings at the leg, its profile only by its hub's switch
        on(Domains.ETHEREUM);
        _set(address(legE), Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        (uint64 floorE,,,,) = legE.limits();
        assertEq(floorE, 1.5e18, "in force beside the hub");
        _refused(address(legE), Settings.PROFILE, uint256(eth.profile), LegOwner.NotHere.selector);
    }

    /// `p`, listed on Arbitrum's registry; its id.
    function _listOnArbitrum(Profile memory p) internal returns (bytes32 id) {
        id = _list(registryOf[Domains.ARBITRUM], 3, bytes32(0), abi.encode(p));
        on(Domains.ARBITRUM);
    }

    /// The Arbitrum AAVE leg switches to an open profile of its own chain's registry with the same
    /// identity, in the owner's call; another asset, another underlying, a profile listed only on
    /// Ethereum or none at all is refused.
    function test_remote_profile_switch() public {
        on(Domains.ARBITRUM);
        bytes32 id = _listOnArbitrum(profileOf(arbm, 50));
        vm.expectEmit(address(legA));
        emit AaveV3LegMarket.ProfileSwitched(id);
        vm.expectEmit(address(legA));
        emit LegOwner.SettingApplied(Settings.PROFILE, id);
        _set(address(legA), Settings.PROFILE, uint256(id));
        (bytes32 profile, address asset,, address aAsset,,, uint16 minBound,,) =
            AaveV3LegReadings(address(legA)).assetProfile();
        assertEq(profile, id, "the leg's profile");
        assertEq(minBound, 50, "the leg's section");
        assertEq(abi.encode(asset, aAsset), abi.encode(address(arbm.weth), address(arbm.aWeth)), "the same holding");

        // another asset; another underlying; listed on Ethereum only; never listed
        AaveSection memory s = sectionOf(arbm, 30);
        s.asset = address(new MockToken(18));
        Profile memory other = profileWithSection(arbm.d.memberType, s, Assets.ETH);
        _refused(address(legA), Settings.PROFILE, uint256(_listOnArbitrum(other)), MemberState.BadProfile.selector);
        Profile memory btc = profileOf(arbm, 40);
        btc.underlying = bytes32("BTC");
        _refused(address(legA), Settings.PROFILE, uint256(_listOnArbitrum(btc)), MemberState.BadProfile.selector);
        bytes32 ethOnly = _listProfile(profileOf(arbm, 60));
        on(Domains.ARBITRUM);
        _refused(address(legA), Settings.PROFILE, uint256(ethOnly), MemberState.BadProfile.selector);
        _refused(address(legA), Settings.PROFILE, uint256(keccak256("none")), MemberState.BadProfile.selector);
        // the Hyperliquid leg has no profile switch
        on(Domains.HYPEREVM);
        _refused(address(legH), Settings.PROFILE, uint256(id), MemberState.Unsupported.selector);
    }

    // ── stops, signatures, callers ───────────────────────────────────────────────────────────────────

    /// Nothing is set while the leg unwinds: after a bridged Stop (the hub's) or the owner's Stop at the
    /// leg; what was set before stays in force.
    function test_leg_settings_refused_while_unwinding() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        _set(address(legH), Settings.HL_ORDER_BOUND, 40);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        _refused(address(legH), Settings.HL_ORDER_BOUND, 50, MemberState.Unwinding.selector);
        (uint16 order,,,) = _bounds();
        assertEq(order, 40, "set before the stop: in force");

        _run(hubA);
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(legA));
        (,,,, bool unwinding,,) = legA.control();
        assertTrue(unwinding, "the owner's stop began the unwind");
        _refused(address(legA), Settings.AAVE_HEALTH_FLOOR, 1.5e18, MemberState.Unwinding.selector);
        assertEq(_floorA(), 1.2e18);
    }

    function _setMsg(address leg, uint256 chainId, uint64 nonce)
        internal
        view
        returns (OwnerMessages.SetSetting memory)
    {
        return OwnerMessages.SetSetting(
            chainId, leg, Settings.HL_ORDER_BOUND, bytes32(uint256(40)), 0, nonce, vm.getBlockTimestamp() + 1 hours
        );
    }

    function _relaySet(OwnerMessages.SetSetting memory m, address target, bytes4 err) internal {
        bytes memory sig = _signed(OwnerMessages.hash(m));
        vm.prank(STRANGER);
        if (err != bytes4(0)) vm.expectRevert(err);
        _o(target).setSettingSigned(m, sig);
    }

    /// A signed setting acts only at the leg, chain and place in the kind it names, once, in force at once.
    function test_signed_setting_for_other_leg_refused() public {
        on(Domains.HYPEREVM);
        uint256 hyper = block.chainid;
        uint256 arb = chainIdOf(Domains.ARBITRUM);
        _relaySet(_setMsg(address(legA), hyper, 1), address(legH), OwnerStore.NotNamed.selector);
        _relaySet(_setMsg(address(legH), arb, 1), address(legH), OwnerStore.NotNamed.selector);
        // legA's message is legA's only
        _relaySet(_setMsg(address(legA), arb, 1), address(legH), OwnerStore.NotNamed.selector);
        assertEq(_o(address(legH)).lastOwnerNonce(), 0, "nothing used");
        (uint16 order,,,) = _bounds();
        assertEq(order, ORDER_BP);

        OwnerMessages.SetSetting memory m = _setMsg(address(legH), hyper, 1);
        _relaySet(m, address(legH), bytes4(0));
        (order,,,) = _bounds();
        assertEq(order, 40, "in force");
        assertEq(_o(address(legH)).lastOwnerNonce(), 1);
        _relaySet(m, address(legH), OwnerStore.StaleNonce.selector);
    }

    /// The legs' own setters answer the leg itself only (and an AAVE leg's profile switch its hub on the
    /// same chain too): a stranger, the owner, or the hub's address on another chain is refused. No queue, apply or
    /// cancel selector answers at a leg.
    function test_leg_setters_closed_to_others() public {
        on(Domains.HYPEREVM);
        address[3] memory callers = [STRANGER, OWNER, address(hubH)];
        for (uint256 i; i < 3; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MemberState.NotAllowed.selector);
            r(legH).applySetting(Settings.HL_ORDER_BOUND, bytes32(uint256(40)));
        }
        _noQueueSelectors(address(legH));
        on(Domains.ARBITRUM);
        bytes memory data = abi.encode(profileOf(arbm, 50));
        callers[2] = address(hubA);
        for (uint256 i; i < 3; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MemberState.NotAllowed.selector);
            legA.applySetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.5e18)));
            vm.prank(callers[i]);
            vm.expectRevert(MemberState.NotAllowed.selector);
            AaveV3LegMarket(address(legA)).switchProfile(data);
        }
        _noQueueSelectors(address(legA));
        // the owner's own entry: not a stranger's
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _o(address(legA)).setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.5e18)));
        assertEq(_floorA(), 1.2e18);
        (uint16 order,,,) = _bounds();
        assertEq(order, ORDER_BP);
    }

    function _noQueueSelectors(address leg) internal {
        bytes4[7] memory gone = [
            bytes4(keccak256("proposeSetting(uint8,bytes32)")),
            bytes4(keccak256("applySetting(uint8)")),
            bytes4(keccak256("cancelSetting(bytes32)")),
            bytes4(keccak256("pendingSetting(uint8)")),
            bytes4(keccak256("cancelFeeIncrease(uint8)")),
            bytes4(keccak256("applyBuilderFeeIncrease()")),
            bytes4(keccak256("pendingBuilderFee()"))
        ];
        for (uint256 i; i < gone.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = leg.call(abi.encodeWithSelector(gone[i], uint256(0)));
            assertFalse(ok);
        }
    }
}
