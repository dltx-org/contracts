// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {Domains} from "./Helpers.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {Hub} from "../src/Hub.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {Settings} from "../src/Types.sol";

/// The settings' calls on a hub, as a test reaches them.
abstract contract SettingsHelpers {
    function _o(Hub h) internal pure returns (IHubOwner) {
        return IHubOwner(address(h));
    }
}

/*
 * The owner's settings at the hub: the hub's own only, each checked and in force in the owner's own
 * call, and nothing while the strategy unwinds. The AAVE leg beside it on Ethereum takes its own settings
 * at the leg, as a leg on another chain does: the hub sets no other member.
 */
contract HubSettingsTest is AaveWorld, SettingsHelpers {
    function _set(Hub h, uint8 key, uint256 value) internal {
        vm.prank(OWNER);
        _o(h).setSetting(key, bytes32(value));
    }

    function _setLeg(AaveV3Leg l, uint8 key, uint256 value) internal {
        vm.prank(OWNER);
        LegOwner(address(l)).setSetting(key, bytes32(value));
    }

    function _fastFeeCap(Hub h) internal view returns (uint16 cap) {
        (cap,) = _o(h).limits();
    }

    function _healthFloor(AaveV3Leg l) internal view returns (uint64 floor) {
        (floor,,,,) = l.limits();
    }

    /// The hub's fast fee cap and fee budget: in force in the owner's call, its event with it.
    function test_hub_setting_in_force_at_once() public {
        assertEq(_fastFeeCap(hubE), 10, "the signed cap");
        vm.expectEmit(address(hubE));
        emit HubOwner.SettingApplied(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(20)));
        _set(hubE, Settings.HUB_FAST_FEE_CAP, 20);
        assertEq(_fastFeeCap(hubE), 20, "in force");
        _set(hubE, Settings.HUB_FEE_BUDGET, 200);
        (, uint16 budget) = _o(hubE).limits();
        assertEq(budget, 200);
        // only the owner sets
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _o(hubE).setSetting(Settings.HUB_FEE_BUDGET, bytes32(uint256(100)));
    }

    /// The leg beside its hub takes its own settings at the leg, in force at once, its own event with
    /// them; its setter answers the leg itself only, the hub included among those refused.
    function test_leg_beside_hub_sets_its_own() public {
        vm.expectEmit(address(legE));
        emit AaveV3Leg.SettingApplied(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.5e18)));
        _setLeg(legE, Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        assertEq(_healthFloor(legE), 1.5e18, "in force at the leg");
        _setLeg(legE, Settings.AAVE_ORACLE_BOUND, 200);
        _setLeg(legE, Settings.AAVE_DAILY_LOSS, 300);
        _setLeg(legE, Settings.AAVE_FAST_FEE_CAP, 40);
        _setLeg(legE, Settings.AAVE_DEBT_CAP, 0);
        (uint64 floor, uint16 bound, uint16 loss, uint16 fast,) = legE.limits();
        assertEq(abi.encode(floor, bound, loss, fast), abi.encode(uint64(1.5e18), uint16(200), uint16(300), uint16(40)));

        address[4] memory others = [OWNER, STRANGER, _key(), address(hubE)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotAllowed.selector);
            legE.applySetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.1e18)));
        }
    }

    /// A value out of its bounds is refused and nothing changes; the bounds are the ones that stand at
    /// the call (the profile's bound floor raised by a switch set first).
    function test_setting_bounds_checked_as_they_stand() public {
        vm.startPrank(OWNER);
        vm.expectRevert(HubState.BadParams.selector);
        _o(hubE).setSetting(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(51)));
        vm.expectRevert(HubState.BadParams.selector);
        _o(hubE).setSetting(Settings.HUB_FEE_BUDGET, bytes32(uint256(0)));
        vm.expectRevert(HubState.BadParams.selector);
        _o(hubE).setSetting(Settings.HUB_FEE_BUDGET, bytes32(uint256(501)));
        vm.expectRevert(HubState.BadParams.selector);
        _o(hubE).setSetting(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(1 << 16 | 10)));
        LegOwner l = LegOwner(address(legE));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.04e18)));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(3e18 + 1)));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_ORACLE_BOUND, bytes32(uint256(29))); // under the floor 30
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_ORACLE_BOUND, bytes32(uint256(501))); // over the ceiling
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_DAILY_LOSS, bytes32(uint256(501)));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_FAST_FEE_CAP, bytes32(uint256(51)));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_DEBT_CAP, bytes32(uint256(1))); // the direct route: 0 only
        vm.stopPrank();
        assertEq(_fastFeeCap(hubE), 10);
        assertEq(_healthFloor(legE), 1.2e18);

        // a bound of 40 is within bounds under a floor of 30; once a profile raising the floor to 50 is
        // set at the hub (which switches the leg beside it), 40 is refused and 50 taken
        _setLeg(legE, Settings.AAVE_ORACLE_BOUND, 50);
        bytes32 next = _listProfile(profileOf(eth, 50));
        _set(hubE, Settings.PROFILE, uint256(next));
        vm.prank(OWNER);
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        l.setSetting(Settings.AAVE_ORACLE_BOUND, bytes32(uint256(40)));
        (, uint16 bound,,,) = legE.limits();
        assertEq(bound, 50);
    }

    /// The owner's stop: nothing may be set while the strategy unwinds, and what was set stays in force.
    function test_setting_refused_while_unwinding() public {
        _run(hubE);
        _set(hubE, Settings.HUB_FAST_FEE_CAP, 20);
        _setLeg(legE, Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        _refusedWhileUnwinding();
    }

    /// The owner's signed Stop through the kernel alike.
    function test_setting_refused_after_signed_stop() public {
        _run(hubE);
        _set(hubE, Settings.HUB_FAST_FEE_CAP, 20);
        _setLeg(legE, Settings.AAVE_HEALTH_FLOOR, 1.5e18);
        _ownerStopSigned(address(hubE), Domains.ETHEREUM);
        _refusedWhileUnwinding();
    }

    function _refusedWhileUnwinding() internal {
        assertEq(_fastFeeCap(hubE), 20, "set before the stop: in force");
        assertEq(_healthFloor(legE), 1.5e18, "set before the stop: in force");
        vm.startPrank(OWNER);
        vm.expectRevert(MemberState.Unwinding.selector);
        _o(hubE).setSetting(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(30)));
        vm.expectRevert(MemberState.Unwinding.selector);
        LegOwner(address(legE)).setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(uint256(1.3e18)));
        vm.stopPrank();
    }

    /// Only the hub's own keys are the hub's: every leg key, and every key no member type takes, is
    /// refused there; the pools, the debt route, the side and the referral have no key anywhere.
    function test_fixed_params_cannot_be_set() public {
        vm.startPrank(OWNER);
        for (uint256 key; key < 256; ++key) {
            bool hubKey = key >= Settings.PROFILE && key <= Settings.HUB_FEE_BUDGET;
            if (!hubKey) {
                vm.expectRevert(HubOwner.UnknownSetting.selector);
                _o(hubE).setSetting(uint8(key), bytes32(uint256(1)));
            }
        }
        vm.stopPrank();
    }

    /// No queue, apply or cancel selector answers at the hub, and no setting of another member: the
    /// hub's former three-argument setter is gone.
    function test_no_queue_selectors() public {
        bytes4[7] memory gone = [
            bytes4(keccak256("proposeSetting(uint8,uint8,bytes32)")),
            bytes4(keccak256("applySetting(uint8,uint8)")),
            bytes4(keccak256("cancelSetting(bytes32)")),
            bytes4(keccak256("pendingSetting(uint8,uint8)")),
            bytes4(keccak256("cancelFeeIncrease(uint8)")),
            bytes4(keccak256("pendingFeeIncrease(uint8)")),
            bytes4(keccak256("setSetting(uint8,uint8,bytes32)"))
        ];
        for (uint256 i; i < gone.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(hubE).call(abi.encodeWithSelector(gone[i], uint256(0), uint256(0), uint256(0)));
            assertFalse(ok);
        }
    }
}
