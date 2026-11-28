// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {Settings} from "../src/Types.sol";

/*
 * A leg's own settings, across the stops the leg takes without its hub: the escape hatch (the
 * registry's group stopped) and the owner's Stop at the kernel, signed and relayed or called. A setting
 * set before either stays in force, and nothing is set while the leg unwinds. The Hyperliquid leg on
 * HyperEVM, the AAVE V3 leg on Arbitrum and, at the hatch, the AAVE V3 leg beside its hub on Ethereum.
 */
contract LegSettingsStopsTest is HyperCoreWorld {
    function setUp() public override {
        super.setUp();
        _run(hubH);
        _run(hubA);
        _run(hubE);
    }

    function _set(address leg, uint8 key, uint256 value) internal {
        vm.prank(OWNER);
        LegOwner(leg).setSetting(key, bytes32(value));
    }

    /// The leg unwinds after the stop, and refuses a new value for `key`.
    function _refusedAfterStop(address leg, uint8 key, uint256 value) internal {
        (,,,, bool unwinding,,) = MemberBase(leg).control();
        assertTrue(unwinding, "the stop began the unwind");
        vm.prank(OWNER);
        vm.expectRevert(MemberState.Unwinding.selector);
        LegOwner(leg).setSetting(key, bytes32(value));
    }

    function _hatch(address leg) internal {
        reg.setStopped(GROUP, true);
        vm.prank(STRANGER);
        MemberBase(leg).stopStopped();
        reg.setStopped(GROUP, false);
    }

    function test_leg_settings_after_the_hatch() public {
        on(Domains.HYPEREVM);
        _set(address(legH), Settings.HL_ORDER_BOUND, 40);
        _hatch(address(legH));
        _refusedAfterStop(address(legH), Settings.HL_ORDER_BOUND, 50);
        (uint16 order,,,,,,) = legH.limits();
        assertEq(order, 40, "in force across the stop");

        on(Domains.ARBITRUM);
        _set(address(legA), Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        _hatch(address(legA));
        _refusedAfterStop(address(legA), Settings.AAVE_HEALTH_FLOOR, 1.4e18);
        (uint64 floor,,,,) = legA.limits();
        assertEq(floor, 1.5e18, "in force across the stop");

        // the AAVE leg beside its hub on Ethereum, the same way
        on(Domains.ETHEREUM);
        _set(address(legE), Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        _hatch(address(legE));
        _refusedAfterStop(address(legE), Settings.AAVE_HEALTH_FLOOR, 1.4e18);
        (floor,,,,) = legE.limits();
        assertEq(floor, 1.5e18, "in force across the stop beside the hub");
    }

    /// The owner's Stop at the leg's kernel: signed and relayed by a stranger at the Hyperliquid leg,
    /// called by the owner at the AAVE leg.
    function test_leg_settings_after_the_owners_stop() public {
        _ownerStopSigned(address(legH), Domains.HYPEREVM);
        on(Domains.HYPEREVM);
        _refusedAfterStop(address(legH), Settings.HL_ORDER_BOUND, 40);

        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(legA));
        _refusedAfterStop(address(legA), Settings.AAVE_HEALTH_FLOOR, 1.5e18);
    }
}
