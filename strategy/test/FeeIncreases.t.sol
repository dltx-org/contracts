// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HubFeeWorld} from "./HubFee.t.sol";
import {HubUnwindWorld} from "./HubUnwind.t.sol";
import {IHubOwner} from "./fixtures/HubWorld.sol";
import {Hub} from "../src/Hub.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {HubState} from "../src/HubState.sol";
import {HubUnwind} from "../src/HubUnwind.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";

/// The owner's calls at its hub, as the fee tests reach them.
abstract contract FeeRaiseHelpers is HubFeeWorld {
    function _owner() internal view returns (IHubOwner) {
        return IHubOwner(address(hub));
    }

    /// When the performance raise waiting was set.
    function _pendingAt() internal view returns (uint64) {
        return uint64(uint256(_feeWord(3)) >> 16);
    }
}

/*
 * The performance fee's raise (15 % signed) in the hub's world: due at once, it applies from the first
 * charge on a value whose snapshot is at or after it that leaves no earlier profit uncharged; a stop
 * before then discards it, and no raise is taken while unwinding. No one cancels it. The owner module
 * answers the owner's other calls unchanged. Amounts are USDC units; a usable value lands 90 s after its
 * snapshot.
 */
contract FeeIncreasesTest is FeeRaiseHelpers {
    /// A value snapshotted before the raise, charged right after it: $50 at the old 15 % ($7.50), the
    /// raise still waiting; the next charge, on a value from after the raise, takes the $30 more at 15 %
    /// ($4.50) and switches; from there 30 % ($9 on $30). Earlier profit never takes the new rate.
    function test_raise_due_at_once_charged_on_a_later_value() public {
        _fundHub(10_000e6);
        _warp(1 days - 90);
        _value(50);
        uint256 t = _now();
        assertLt(snapAt, t);
        vm.expectEmit(address(hub));
        emit HubState.FeeRatePending(1_500, 3_000, ADMIN);
        _setRate(3_000);
        assertEq(abi.encode(_pending(), _pendingAt()), abi.encode(uint16(3_000), uint64(t)));
        _crystallize();
        assertEq(_paid(), 7_500_000, "15 %: the value is from before the raise");
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_500), uint16(3_000)));
        _warp(1 days - 90);
        _value(80); // $9,992.50 at the hub + $80: $30 above the mark $10,042.50
        assertGt(snapAt, t);
        vm.expectEmit(address(hub));
        emit HubState.FeeRateSet(1_500, 3_000, address(hub));
        _crystallize();
        assertEq(_paid(), 12e6, "15 % to the switch");
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(3_000), uint16(0)));
        _warp(1 days - 90);
        _value(110); // $9,988 + $110: $30 above the mark $10,068
        _crystallize();
        assertEq(_paid(), 21e6, "30 % only on what came after the switch");
    }

    /// A snapshot taken earlier in the same block as the raise never switches it: $40 reaches leg0 between
    /// the snapshot and the raise (a balance the snapshot's steadiness check does not read), the charge on
    /// that snapshot finds nothing and keeps 15 %, and the next value, from after the raise, takes the $40
    /// at 15 % ($6) and switches.
    function test_raise_needs_a_snapshot_strictly_after_it() public {
        _fundHub(10_000e6);
        _warp(1 days);
        _ethPrice(price);
        _snap();
        usdc().mint(address(leg0), 40e6);
        _setRate(3_000);
        assertEq(_pendingAt(), snapAt, "the raise in the snapshot's block");
        _reportAt(leg3, snapAt + 60);
        _reportAt(leg19, snapAt + 90);
        _crystallize();
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_500), uint16(3_000)), "no switch");
        _warp(1 days - 90);
        _value(0);
        _crystallize();
        assertEq(_paid(), 6e6, "the $40 earned before the raise at 15 %");
        assertEq(_rate(), 3_000);
    }

    /// A value from after the raise, cleanly charged, switches in the same charge: raised to 50 % at
    /// `t`, $40 above the mark at `t + 3.5 days`, charged then at 15 % ($6); only the $20 earned after
    /// that charge takes 50 % ($10).
    function test_raise_never_reaches_profit_before_its_switch() public {
        _fundHub(10_000e6);
        _warp(1 days);
        _setRate(5_000);
        _warp(12 hours);
        _value(40);
        _warp(3 days);
        _value(40);
        vm.expectEmit(address(hub));
        emit HubState.FeeCharged(10_040e6, 10_000e6, 40e6, 6e6, 10_034e6, 1_500, uint64(snapAt), _seqs());
        _crystallize();
        assertEq(_paid(), 6e6, "the profit to the switch at 15 %");
        assertEq(_rate(), 5_000);
        _warp(1 days - 90);
        _value(60); // $9,994 + $60: $20 above the mark $10,034
        _crystallize();
        assertEq(_paid(), 16e6, "50 % only on the $20 earned after the switch");
    }

    /// A raise replaces the one waiting: 30 %, then 40 % before any charge; the first clean charge on a
    /// value from after the second switches to 40 %.
    function test_second_raise_replaces_the_first() public {
        _fundHub(10_000e6);
        _warp(1 days);
        _setRate(3_000);
        _warp(20 hours);
        uint256 t2 = _now();
        _setRate(4_000);
        assertEq(abi.encode(_pending(), _pendingAt()), abi.encode(uint16(4_000), uint64(t2)));
        _warp(1 days - 90);
        _value(50);
        _crystallize();
        assertEq(_paid(), 7_500_000, "15 % to the switch");
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(4_000), uint16(0)));
    }

    /// A cut applies at once and clears a raise waiting; a stop discards a raise not yet applied, and a
    /// raise is refused while unwinding.
    function test_cut_and_stop_drop_the_raise() public {
        _fundHub(10_000e6);
        _warp(1 days);
        _setRate(3_000);
        _setRate(1_000);
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_000), uint16(0)), "the cut at once");
        _setRate(3_000);
        assertEq(_pending(), 3_000);
        _stopHub();
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_000), uint16(0)), "the stop discards it");
        vm.prank(ADMIN);
        vm.expectRevert(HubState.BadRate.selector);
        fee.setFeeRate(3_000);
    }

    /// `addCapital`, `requestWithdraw` and `allow` reach the owner module through the hub, the
    /// owner's only; the module refuses a direct call, and a hub refuses an owner module not of its hash.
    function test_hub_routes_owner_module() public {
        assertEq(Hub(address(hub)).OWNER_MODULE(), address(ownerModule));
        _approveFund(10e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _owner().addCapital(10e6, 3);
        vm.expectEmit(address(hub));
        emit HubState.CapitalAdded(10e6, 3, 2);
        vm.prank(OWNER);
        _owner().addCapital(10e6, 3);
        (, uint256 booked,) = hub.books();
        assertEq(booked, 10e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _owner().requestWithdraw(1);
        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(4e6);
        vm.prank(OWNER);
        _owner().requestWithdraw(4e6);
        _stopHub();
        (uint64 e,,,,,, uint64 stops) = hub.control();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _owner().allow(e, stops);
        vm.expectEmit(address(hub));
        emit MemberState.ExecutionAllowed(2);
        vm.prank(OWNER);
        _owner().allow(e, stops);
        (,,, bool revoked,) = _control(address(hub));
        assertFalse(revoked);
        // the module alone holds no hub
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        ownerModule.requestWithdraw(1);
        HubOwner other = new HubOwner(USDC_ETHEREUM);
        vm.expectRevert(MemberBase.BadModule.selector);
        new Hub(
            USDC_ETHEREUM,
            address(feeModule),
            address(feeModule).codehash,
            address(unwindModule),
            address(unwindModule).codehash,
            address(other),
            bytes32(uint256(1)), address(valueModule), address(valueModule).codehash
        );
    }
}

/*
 * Fees set aside stay booked across a late arrival: the unwind's fee to a frozen fee address is set aside,
 * outside money that reaches the hub after the unwind goes home to the owner by `payHome`, and the fee set
 * aside is still there, unpaid to the owner, for `claimFee`.
 */
contract PayHomeFeesSetAsideTest is HubUnwindWorld {

    function test_pay_home_keeps_the_fees_set_aside() public {
        _fundHub(1_000e6);
        _legBack(100e6); // $100 of profit home from leg0, a counted move
        usdc().setFrozen(FEES, true);
        _stop();
        _step();
        assertFalse(_unwinding(address(hub)), "the unwind ended");
        assertEq(_feeOwed(), 15e6, "15 % of $100 set aside");
        uint256 owner = _ownerBalance();
        assertEq(owner, 1_085e6);
        usdc().mint(address(hub), 3e6); // outside money, after the end
        vm.expectEmit(address(hub));
        emit HubUnwind.PaidHome(3e6);
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_ownerBalance(), owner + 3e6, "the outside money home");
        assertEq(_feeOwed(), 15e6, "the fee set aside stays");
        assertEq(usdc().balanceOf(address(hub)), 15e6, "and its cash with it");
        (, uint256 booked,) = hub.books();
        assertEq(booked, 15e6, "booked");
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_ownerBalance(), owner + 3e6, "nothing more for the owner");
        usdc().setFrozen(FEES, false);
        fee.claimFee();
        assertEq(_paid(), 15e6);
        assertEq(_feeOwed(), 0);
    }
}
