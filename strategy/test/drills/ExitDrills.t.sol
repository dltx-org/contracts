// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {DrillWorld} from "../fixtures/DrillWorld.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {Hub} from "../../src/Hub.sol";
import {HubState} from "../../src/HubState.sol";
import {MemberState} from "../../src/MemberState.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {IHubOwner, IHubUnwind} from "../../src/interfaces/IHub.sol";

/*
 * The drills of the way out, end to end on the builder: DLTX's key gone silent for seven days, and the
 * owner's own withdrawal of everything. Either way every dollar reaches the owner's wallet and nothing
 * reaches anyone else.
 */
contract ExitDrillsTest is DrillWorld {
    /// The group's key checks in on every chain and then never again: until seven days have passed no
    /// one may stop the strategy; then each chain's registry calls the group stopped, anyone stops the
    /// hub and the short on its own chain, and anyone unwinds every leg; the settlement pays the owner's
    /// wallet.
    function test_drill_hatch() public {
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i; i < 3; ++i) {
            on(ds[i]);
            vm.prank(ADMIN);
            registryOf[ds[i]].setExecutionKey(3, GROUP_KEY(3));
            vm.prank(GROUP_KEY(3));
            registryOf[ds[i]].checkIn(3);
        }
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));

        vm.warp(vm.getBlockTimestamp() + 7 days);
        _mirrorStopped(3);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        hub.stopStopped();
        vm.warp(vm.getBlockTimestamp() + 1);
        _prices();
        _mirrorStopped(3);

        // anyone: the short on its chain, the hub on Ethereum
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        MemberBase(short).stopStopped();
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        hub.stopStopped();
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        _relay();
        (uint64 run,, bool revoked, bool unwinding) = _control(long, Domains.ARBITRUM);
        assertTrue(run == 1 && revoked && unwinding, "the long stopped");
        (run,, revoked, unwinding) = _control(short, Domains.HYPEREVM);
        assertTrue(run == 1 && revoked && unwinding, "the short stopped");
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.Unwinding.selector);
        hub.send(0, 1e6, false, 0);

        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        (,, bool active) = hub.runState();
        assertFalse(active, "the run ended");
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "the settlement in the owner's wallet");
        assertEq(_usdc().balanceOf(FEES), 0, "no profit, no fee");
        assertEq(_usdc().balanceOf(address(hub)), 0);
    }

    /// The owner asks for everything and stops: every leg unwinds, the money comes home, and the
    /// settlement goes to the owner's wallet; the key, DLTX's fee address, the builder, a stranger and
    /// every member hold nothing.
    function test_drill_withdraw_everything_pays_wallet() public {
        Hub hub = _create(K_ETHEREUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));
        assertEq(_usdc().balanceOf(long), 4_000e6);

        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(type(uint256).max);
        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(type(uint256).max);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relay();
        (,, bool revoked, bool unwinding) = _control(short, Domains.HYPEREVM);
        assertTrue(revoked && unwinding);

        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        assertFalse(_unwinding(address(hub)));
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "everything in the owner's wallet");
        address[6] memory nobody = [address(hub), long, GROUP_KEY(3), FEES, address(builder), STRANGER];
        for (uint256 i; i < nobody.length; ++i) {
            assertEq(_usdc().balanceOf(nobody[i]), 0, "nothing to anyone else");
        }
        assertEq(MockERC20(USDC_HYPEREVM).balanceOf(short), 0);
        assertEq(core.withdrawableOf(short), 0);
        (int256 mark,,) = hub.books();
        assertEq(mark, 0, "the mark back to 0");
    }

    /// The router answers each group's hatch as Ethereum's registry does (each chain's agrees: one key,
    /// checked in on each at the same time).
    function _mirrorStopped(uint64 g) internal {
        bool s = registryOf[Domains.ETHEREUM].stopped(g);
        assertEq(registryOf[Domains.ARBITRUM].stopped(g), s);
        assertEq(registryOf[Domains.HYPEREVM].stopped(g), s);
        reg.setStopped(g, s);
    }
}
