// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {DrillWorld} from "../fixtures/DrillWorld.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubState} from "../../src/HubState.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../../src/AaveV3LegMarket.sol";
import {AaveV3LegState} from "../../src/AaveV3LegState.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {IHubFee, IHubOwner} from "../../src/interfaces/IHub.sol";
import {Settings} from "../../src/Types.sol";

/*
 * The drills of the owner's settings, DLTX's fees and a registry that does not answer, end to end on the
 * builder. The profit run: $10,000 in group 3, $2,500 to the long beside the hub on Ethereum, which buys
 * 1 WETH and supplies it; AAVE's interest then adds 0.04 WETH ($100 at $2,500), two days on. The hub's
 * performance fee is 20 %.
 */
contract SettingsDrillsTest is DrillWorld {
    uint64 internal constant G = 3;

    // ── a registry that does not answer ──────────────────────────────────────────────────────────────

    /// The owner's Stop on the profit run, then the unwind and its settlement while the registry's
    /// fee address reverts: the owner's wallet gets every dollar the strategy holds, the profit's fee
    /// forgiven, nothing to DLTX's fee address and nothing left at the hub.
    function test_drill_fee_address_reverts_during_settlement() public {
        (Hub hub,) = _profitRun();
        uint256 worth = _worth(hub);
        assertGt(worth, 10_000e6, "the run made a profit");
        _ownerStops(_one(address(hub)));
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub stopped");

        vm.mockCallRevert(address(reg), abi.encodeWithSignature("feeAddress()"), "down");
        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        uint256 paid = _usdc().balanceOf(OWNER);
        assertGe(paid, worth - 1e6, "the owner paid in full, within the sale's slippage");
        assertGt(paid, 10_000e6, "the profit included");
        (, uint256 feePaid, uint256 forgiven,,,) = HubUnwind(address(hub)).unwindState();
        assertEq(feePaid, 0);
        assertGt(forgiven, 0, "the fee forgiven, never held back");
        assertEq(_usdc().balanceOf(FEES), 0);
        assertEq(_usdc().balanceOf(address(hub)), 0);
        vm.clearMockedCalls();
    }

    /// Every read of the registry reverts on every chain from the moment the run is open, for seven days:
    /// DLTX's key can act nowhere, and the owner's money is not held by it. Anyone stops the short on
    /// HyperEVM and the hub on Ethereum, and anyone unwinds every leg; the settlement pays the owner's
    /// wallet, and nothing reaches anyone else.
    function test_drill_hatch_registry_down() public {
        Hub hub = _create(K_ETHEREUM, 10_000e6, G);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));

        vm.mockCallRevert(address(reg), "", "unreachable");
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _prices();
        vm.prank(GROUP_KEY(G));
        vm.expectRevert();
        hub.send(0, 1e6, false, 0);

        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        MemberBase(short).stopStopped();
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        hub.stopStopped();
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub stopped by anyone");
        _relay();
        (uint64 run,, bool revoked, bool unwinding) = _control(long, Domains.ETHEREUM);
        assertTrue(run == 1 && revoked && unwinding, "the long stopped with its hub");
        (run,, revoked, unwinding) = _control(short, Domains.HYPEREVM);
        assertTrue(run == 1 && revoked && unwinding, "the short stopped");

        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "the settlement in the owner's wallet");
        address[5] memory nobody = [address(hub), long, GROUP_KEY(G), FEES, STRANGER];
        for (uint256 i; i < nobody.length; ++i) {
            assertEq(_usdc().balanceOf(nobody[i]), 0, "nothing to anyone else");
        }
        assertEq(MockERC20(USDC_HYPEREVM).balanceOf(short), 0);
        vm.clearMockedCalls();
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    /// The owner raised the long's health floor to 2 (it waited its 24 hours). The owner then asks for
    /// $1,000 back, all of it in the long's collateral: the key's release of 0.4 WETH would leave a health
    /// of 1.5, under the floor, so it is refused. The owner sets a floor of 1.3, in force at once, and
    /// the release, the sale, the send home and Withdraw part go through: $1,000 in the owner's wallet.
    function test_drill_protection_change_at_once() public {
        Hub hub = _create(K_HOME, 2_500e6, G);
        _open(address(hub), 2_500e6, 0);
        (address long,) = _legs(address(hub));
        vm.startPrank(GROUP_KEY(G));
        AaveV3LegMarket(long).swap(0, false, 2_500e6, 0);
        AaveV3Leg(payable(long)).supply(eth.weth.balanceOf(long));
        vm.stopPrank();
        _setFloor(hub, 2e18);
        (uint64 floor,,,,) = AaveV3Leg(payable(long)).limits();
        assertEq(floor, 2e18);

        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(1_000e6);
        eth.aave.setHealthAfterWithdraw(1.5e18);
        vm.prank(GROUP_KEY(G));
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        AaveV3Leg(payable(long)).withdraw(address(eth.weth), 0.4e18);

        // the owner's lower floor, in force at once
        _setFloor(hub, 1.3e18);
        (floor,,,,) = AaveV3Leg(payable(long)).limits();
        assertEq(floor, 1.3e18, "the lower floor in force");

        // the release, the sale and the send home, then Withdraw part
        vm.startPrank(GROUP_KEY(G));
        AaveV3Leg(payable(long)).withdraw(address(eth.weth), 0.4e18);
        AaveV3LegMarket(long).swap(0, true, 0.4e18, 0);
        AaveV3Leg(payable(long)).send(0, _usdc().balanceOf(long), false, 0);
        vm.stopPrank();
        _relay();
        assertGe(_usdc().balanceOf(address(hub)), 1_000e6 - 1e6);
        uint256 amount = _usdc().balanceOf(address(hub));
        vm.prank(GROUP_KEY(G));
        IHubFee(address(hub)).payout(amount);
        assertEq(_usdc().balanceOf(OWNER), amount, "Withdraw part in the owner's wallet");
    }

    // ── DLTX's fees ──────────────────────────────────────────────────────────────────────────────────

    /// DLTX's admin raises the performance fee from 20 % to 30 % right after the key's snapshot: the
    /// charge on that snapshot takes the old 20 %, the raise still waiting for a value from after it.
    function test_drill_fee_raise_after_the_snapshot() public {
        Hub hub = _create(K_HOME, 10_000e6, G);
        _profitOn(hub);
        int256 profit = int256(_worth(hub)) - 10_000e6;
        assertGt(profit, 0);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(ADMIN);
        IHubFee(address(hub)).setFeeRate(3_000);
        uint80[] memory r = _rounds();
        vm.prank(GROUP_KEY(G));
        IHubFee(address(hub)).crystallize(r);
        assertEq(_usdc().balanceOf(FEES), uint256(profit) * 2_000 / 10_000, "the old 20 %");
    }

    /// The owner sets collect. On the profit run nothing is collectable before a charge; the charge pays
    /// the fee to DLTX's fee address, then the key collects the profit net of it, fee-free, to the
    /// owner's wallet, and nothing more is collectable.
    function test_drill_collect_mode() public {
        Hub hub = _create(K_HOME, 10_000e6, G);
        vm.prank(OWNER);
        IHubOwner(address(hub)).setPayout(true);
        _profitOn(hub);
        uint256 profit = _worth(hub) - 10_000e6;
        uint256 fee = profit * 2_000 / 10_000;
        uint256 net = profit - fee;
        assertGt(net, 0, "a profit to collect");

        _refusedCollect(hub, 1, HubFee.AboveProfit.selector);
        uint80[] memory r = _rounds();
        vm.prank(GROUP_KEY(G));
        IHubFee(address(hub)).crystallize(r);
        assertEq(_usdc().balanceOf(FEES), fee, "the fee at the charge");
        _refusedCollect(hub, net + 1, HubFee.AboveProfit.selector);
        vm.expectEmit(address(hub));
        emit HubState.Payout(OWNER, net);
        vm.expectEmit(address(hub));
        emit HubFee.Collected(net);
        vm.prank(GROUP_KEY(G));
        IHubFee(address(hub)).collect(net);
        assertEq(_usdc().balanceOf(FEES), fee, "no fee at the collect");
        assertEq(_usdc().balanceOf(OWNER), net, "the profit net of it to the owner's wallet");
        (int256 mark,,) = hub.books();
        assertEq(mark, 10_000e6, "the mark back at the capital");
        _refusedCollect(hub, 1, HubFee.AboveProfit.selector);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The profit run, on a new strategy.
    function _profitRun() internal returns (Hub hub, address long) {
        hub = _create(K_HOME, 10_000e6, G);
        long = _profitOn(hub);
    }

    /// The profit run on `hub`, a snapshot taken by the key at its end.
    function _profitOn(Hub hub) internal returns (address long) {
        _open(address(hub), 2_500e6, 0);
        (long,) = _legs(address(hub));
        vm.startPrank(GROUP_KEY(G));
        AaveV3LegMarket(long).swap(0, false, 2_500e6, 0);
        AaveV3Leg(payable(long)).supply(eth.weth.balanceOf(long));
        vm.stopPrank();
        eth.aWeth.mint(long, 0.04e18); // AAVE's interest
        vm.warp(vm.getBlockTimestamp() + 2 days);
        _prices();
        vm.prank(GROUP_KEY(G));
        IHubFee(address(hub)).snapshot();
    }

    /// The strategy's value now, which must be usable.
    function _worth(Hub hub) internal view returns (uint256) {
        (bool ok, int256 v, bytes4 why,) = IHubFee(address(hub)).valuation(_rounds());
        assertTrue(ok, string(abi.encodePacked(why)));
        return uint256(v);
    }

    function _rounds() internal view returns (uint80[] memory r) {
        r = new uint80[](1);
        r[0] = ethUsd.latest();
    }

    function _refusedCollect(Hub hub, uint256 amount, bytes4 why) internal {
        vm.prank(GROUP_KEY(G));
        vm.expectRevert(why);
        IHubFee(address(hub)).collect(amount);
    }

    /// The owner's health floor `floor` for the long beside the hub, set at once at the long itself.
    function _setFloor(Hub hub, uint256 floor) internal {
        (address long,) = _legs(address(hub));
        vm.prank(OWNER);
        LegOwner(long).setSetting(Settings.AAVE_HEALTH_FLOOR, bytes32(floor));
    }
}
