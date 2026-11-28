// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HubFeeWorld} from "./HubFee.t.sol";
import {HubFee} from "../src/HubFee.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {HubParams} from "../src/Types.sol";

/*
 * The owner's payout settings: collect (the execution key pays the profit `crystallize` charged to the
 * owner's wallet, fee-free) or compound (the profit stays). The hub signs collect and a performance fee
 * of 20 %. The profit example: $10,000 of capital, $4,000 to
 * leg3, $3,000 to leg19, $2,000 to leg0, leg3 long 1 ETH bought at $2,500, leg19 short 1 ETH sold at
 * $2,600: worth $10,100, a profit of $100, its fee $20, $1,000 free at the hub.
 */
abstract contract CollectWorld is HubFeeWorld {
    uint256 internal constant SOME = 10e6;

    bool internal compoundAtCreation;

    function hubParams() internal view override returns (bytes memory) {
        if (compoundAtCreation) return abi.encode(HubParams(10, 50, 2_000, false));
        return abi.encode(HubParams(10, 50, 2_000, true));
    }

    /// The profit example, three days on, with a usable value.
    function _profit100() internal {
        _fundHub(10_000e6);
        _send(0, 4_000e6);
        _send(1, 3_000e6);
        _send(2, 2_000e6);
        _mintAt(address(leg3));
        _mintAt(address(leg19));
        leg3.trade(1e18, -2_500e18);
        leg19.trade(-1e18, 2_600e18);
        _warp(3 days);
        _instant();
    }

    function _collect(uint256 amount) internal {
        vm.prank(KEY);
        fee.collect(amount);
    }

    function _refusedCollect(uint256 amount, bytes4 why) internal {
        vm.prank(KEY);
        vm.expectRevert(why);
        fee.collect(amount);
    }

    function _setPayout(bool collect) internal {
        vm.prank(OWNER);
        IHubOwner(address(hub)).setPayout(collect);
    }

    function _settings() internal view returns (bool collect) {
        return IHubOwner(address(hub)).payoutSettings();
    }
}

/// No management fee.
contract CollectTest is CollectWorld {

    /// Profit $100 at 20 %: the charge takes its $20 fee, its $80 collected whole, fee-free; the mark
    /// back at the capital, the value with it, nothing left to collect.
    function test_collect_pays_profit_after_fee() public {
        _profit100();
        _crystallize();
        assertEq(_paid(), 20e6, "the fee, at the charge");
        uint256 owner0 = usdc().balanceOf(OWNER);
        vm.expectEmit(address(hub));
        emit HubState.Payout(OWNER, 80e6);
        vm.expectEmit(address(hub));
        emit HubFee.Collected(80e6);
        _collect(80e6);
        assertEq(_paid(), 20e6, "no fee at the collect");
        assertEq(usdc().balanceOf(OWNER) - owner0, 80e6, "the profit net of the fee");
        assertEq(_mark(), 10_000e6, "the capital");
        (bool ok, int256 v,) = _v();
        assertTrue(ok);
        assertEq(v, 10_000e6);
        _refusedCollect(SOME, HubFee.AboveProfit.selector);
    }

    /// Any amount within the charged profit is collected, the smallest too; only 0 is refused.
    function test_collect_any_amount_but_zero() public {
        _profit100();
        _crystallize();
        _refusedCollect(0, MemberState.ZeroAmount.selector);
        _collect(1);
        assertEq(_paid(), 20e6, "the charge's fee only");
        assertEq(usdc().balanceOf(OWNER), 1);
    }

    /// At most the charged profit, $80, in parts; the fee address gone or back changes nothing.
    function test_collect_above_profit_refused() public {
        _profit100();
        _crystallize();
        _refusedCollect(80e6 + 1, HubFee.AboveProfit.selector);
        reg.setFeeAddress(address(0));
        _collect(SOME);
        reg.setFeeAddress(FEES);
        _refusedCollect(70e6 + 1, HubFee.AboveProfit.selector);
        _collect(70e6);
        assertEq(_paid(), 20e6);
        assertEq(usdc().balanceOf(OWNER), 80e6);
        assertEq(_mark(), 10_000e6);
    }

    /// A charge first: its $80 collectable. $50 more profit an hour on is not collectable until a later
    /// charge counts it (its $10 fee then), its $40 collected after.
    function test_collect_after_a_charge_and_new_profit() public {
        _profit100();
        _crystallize();
        assertEq(_paid(), 20e6);
        assertEq(_mark(), 10_080e6, "the profit charged, under the mark");
        leg19.trade(0, 50e18); // $50 more profit
        _warp(1 hours);
        _instant();
        _refusedCollect(80e6 + 1, HubFee.AboveProfit.selector);
        _collect(80e6);
        _refusedCollect(1, HubFee.AboveProfit.selector);
        _warp(1 days);
        _instant();
        _crystallize();
        assertEq(_paid(), 30e6, "20 % of the $50, at its charge");
        _refusedCollect(40e6 + 1, HubFee.AboveProfit.selector);
        _collect(40e6);
        assertEq(usdc().balanceOf(OWNER), 80e6 + 40e6);
        assertEq(_mark(), 10_000e6);
    }

    /// At a performance rate of 0: the charge counts all $100, no fee, all of it collected.
    function test_collect_at_rate_zero() public {
        _profit100();
        _setRate(0);
        _crystallize();
        uint256 owner0 = usdc().balanceOf(OWNER);
        _refusedCollect(100e6 + 1, HubFee.AboveProfit.selector);
        _collect(100e6);
        assertEq(_paid(), 0);
        assertEq(usdc().balanceOf(OWNER) - owner0, 100e6);
        assertEq(_mark(), 10_000e6);
    }

    /// In compound mode the key's collect is refused; `crystallize` still charges, the profit stays.
    function test_collect_refused_in_compound_mode() public {
        _setPayout(false);
        _profit100();
        _refusedCollect(80e6, HubFee.NotCollecting.selector);
        _crystallize();
        assertEq(_paid(), 20e6);
        assertEq(_mark(), 10_080e6, "the profit net of the fee compounded");
    }

    /// The owner changes the settings at once, nobody else.
    function test_set_payout_at_once() public {
        vm.expectEmit(address(hub));
        emit HubOwner.PayoutSettings(false);
        _setPayout(false);
        assertFalse(_settings());
        address[3] memory others = [STRANGER, KEY, ADMIN];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotOwner.selector);
            IHubOwner(address(hub)).setPayout(true);
        }
        _setPayout(true);
        _profit100();
        _crystallize();
        _collect(SOME);
        assertEq(usdc().balanceOf(OWNER), SOME);
        // the module itself, outside a hub, refuses
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        ownerModule.setPayout(true);
    }

    /// No recipient argument: the owner's wallet receives the collect, no one else anything (the fee
    /// address only the charge's fee); only the run's key collects.
    function test_collect_pays_only_the_owner() public {
        _profit100();
        _crystallize();
        uint256 owner0 = usdc().balanceOf(OWNER);
        uint256 hub0 = usdc().balanceOf(address(hub));
        address[3] memory others = [STRANGER, OWNER, ADMIN];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotExecution.selector);
            fee.collect(80e6);
        }
        _collect(80e6);
        assertEq(usdc().balanceOf(OWNER) - owner0, 80e6);
        assertEq(usdc().balanceOf(FEES), 20e6);
        assertEq(hub0 - usdc().balanceOf(address(hub)), 80e6);
        assertEq(usdc().balanceOf(KEY), 0);
        assertEq(usdc().balanceOf(STRANGER), 0);
        assertEq(usdc().balanceOf(ADMIN), 0);
        vm.prank(KEY);
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.collect(1);
    }

    /// `HubParams`' collect setting is in force from the creation.
    function test_create_sets_payout() public {
        assertTrue(_settings());
        compoundAtCreation = true;
        _rebuild("compound");
        assertFalse(_settings());
    }
}

