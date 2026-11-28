// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CollectWorld} from "./Collect.t.sol";
import {HubFee} from "../src/HubFee.sol";
import {IHubValue} from "../src/interfaces/IHub.sol";

/*
 * Collect pays only profit already charged: what `crystallize` counted, net of its fee, and not yet
 * collected (`collectable`), fee-free, in any parts; above it it is refused (`AboveProfit`). A valuation
 * becomes profit only through the capped, daily charge: a forged report can make that profit fictitious
 * within the cap, and its collect is then the owner's own capital back to the owner, no fee added. The
 * profit example: $10,000 of capital, $100 of profit, the fee at 20 %.
 */
contract CollectProfitTest is CollectWorld {
    /// Before any charge nothing is collectable, however much the value says.
    function test_nothingIsCollectableBeforeACharge() public {
        _profit100();
        _refusedCollect(1, HubFee.AboveProfit.selector);
        assertEq(_paid(), 0);
    }

    /// After a charge, its profit net of the fee ($80) is collected fee-free, in parts; then nothing more.
    function test_aChargedProfitIsCollectedFeeFreeInParts() public {
        _profit100();
        _crystallize();
        assertEq(_paid(), 20e6);
        _collect(30e6);
        _collect(50e6);
        assertEq(_paid(), 20e6, "no second fee");
        assertEq(usdc().balanceOf(OWNER), 80e6);
        _refusedCollect(1, HubFee.AboveProfit.selector);
    }

    /// A forged report claiming $10,000 more makes nothing collectable on its own: collect pays nothing and
    /// takes no fee. Then the capped charge, exactly a day after the last fee move, recognises the day's
    /// cap ($50, 0.5 % of the mark) as profit; at 20 % it takes $10 and $40 is collectable. Collected, it is
    /// the owner's own capital back to the owner, no fee added: the mark ends at $10,000, the cash $9,950.
    function test_aForgedValuationThroughCollectionAtTwentyPercent() public {
        _forgedDay();
        _refusedCollect(10_000e6, HubFee.AboveProfit.selector);
        _refusedCollect(1, HubFee.AboveProfit.selector);
        assertEq(_paid(), 0, "no fee on capital");
        assertEq(usdc().balanceOf(OWNER), 0);
        _crystallize();
        assertEq(_paid(), 10e6, "20 % of the day's cap, $50");
        assertEq(IHubValue(address(hub)).collectable(), 40e6);
        _refusedCollect(40e6 + 1, HubFee.AboveProfit.selector);
        _collect(40e6);
        assertEq(usdc().balanceOf(OWNER), 40e6, "the owner's own capital back");
        assertEq(_paid(), 10e6, "no fee added");
        assertEq(_mark(), 10_000e6);
        assertEq(usdc().balanceOf(address(hub)), 9_950e6);
    }

    /// The same at a rate of 0: the charge recognises $50, no fee; the collect pays the owner $50.
    function test_aForgedValuationThroughCollectionAtRateZero() public {
        _setRate(0);
        _forgedDay();
        _refusedCollect(1, HubFee.AboveProfit.selector);
        _crystallize();
        assertEq(_paid(), 0);
        assertEq(IHubValue(address(hub)).collectable(), 50e6);
        _refusedCollect(50e6 + 1, HubFee.AboveProfit.selector);
        _collect(50e6);
        assertEq(usdc().balanceOf(OWNER), 50e6, "the owner's own capital back");
        assertEq(_paid(), 0, "no fee added");
        assertEq(_mark(), 10_000e6);
        assertEq(usdc().balanceOf(address(hub)), 9_950e6);
    }

    /// $10,000 at the hub, no real profit; exactly a day after the last fee move a usable value with a
    /// forged report of $10,000 more.
    function _forgedDay() internal {
        _fundHub(10_000e6);
        uint256 t0 = _lastFeeAt();
        vm.warp(t0 + 1 days - 90);
        vm.roll(vm.getBlockNumber() + 7_200);
        _ethPrice(price);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        vm.roll(vm.getBlockNumber() + 5);
        _forge19(_usd(10_000e18), 0, 0, _now());
        (, int256 v,) = _v();
        assertEq(v, 20_000e6, "the forged value");
        assertEq(_now(), t0 + 1 days);
    }
}
