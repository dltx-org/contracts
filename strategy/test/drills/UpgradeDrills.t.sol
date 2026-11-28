// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {DrillWorld, HostileLogic} from "../fixtures/DrillWorld.sol";
import {Hub} from "../../src/Hub.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {IHubOwner, IHubUnwind} from "../../src/interfaces/IHub.sol";
import {StopBy, StrategyConfig} from "../../src/Types.sol";

/*
 * The drills of a strategy's upgrades, end to end on the builder: one signed envelope moving every
 * member of two strategies on three chains, applied in any order with the reports still landing; and a
 * hostile release, which the kernel keeps from taking the strategy while the owner moves away from it.
 */
contract UpgradeDrillsTest is DrillWorld {
    /// Two strategies (an AAVE long on Arbitrum, and one beside its hub on Ethereum, each with a
    /// Hyperliquid short), one `Upgrade` envelope naming all six members: whether it reaches the hubs
    /// first, the remote legs first, or the two interleaved, every member ends on release 2 and every
    /// report is stored at every step between.
    function test_drill_upgrade_every_order() public {
        Hub a = _create(K_ARBITRUM, 10_000e6, 3);
        Hub b = _create(K_ETHEREUM, 10_000e6, 4);
        _createRemote(address(a));
        _createRemote(address(b));
        _relay();
        _open(address(a), 1_000e6, 1_000e6);
        _open(address(b), 1_000e6, 1_000e6);
        _reportsLand();
        uint8[3] memory orders = [HUB_FIRST, REMOTE_FIRST, INTERLEAVED];
        uint256 snap = vm.snapshotState();
        for (uint256 o; o < orders.length; ++o) {
            _upgradeAll(2, orders[o]);
            (address[] memory ms, uint32[] memory ds) = _allMembers();
            assertEq(ms.length, 6);
            for (uint256 i; i < ms.length; ++i) {
                on(ds[i]);
                assertEq(_k(ms[i]).number(), 2, "every member on the new release");
                (,, uint32 number,,,) = MemberBase(ms[i]).memberInfo();
                assertEq(number, 2, "the logic reads the kernel's number");
            }
            on(Domains.ETHEREUM);
            (uint64 e,, bool active) = a.runState();
            assertTrue(e == 1 && active && !_revoked(address(a)), "the run goes on");
            vm.revertToState(snap);
        }
    }

    /// A hostile release listed on the hub's line, whose every call writes the kernel's owner: the owner
    /// moves to it; then every call through the hub reverts `KernelChanged`, the money stays where it is,
    /// and the owner's Stop, which the logic runs, reverts too, unspent. The kernel's own paths still
    /// answer the owner alone: a repair applied by the owner at once, after which the same signed Stop
    /// stops the run.
    function test_drill_hostile_version() public {
        Hub hub = _create(K_HOME, 1_000e6, 3);
        (address long,) = _legs(address(hub));
        StrategyConfig memory c = _configOf(address(hub));
        (KernelMessages.Stop memory em, bytes memory sig) = _signStop(_one(address(hub)), _chain1());
        HostileLogic hostile = new HostileLogic();
        bytes32 bad = _listRelease(c, 0, Domains.ETHEREUM, 2, address(hostile));
        vm.prank(OWNER);
        _k(address(hub)).upgrade(bad);
        assertEq(_k(address(hub)).logic(), address(hostile));
        assertEq(_k(address(hub)).number(), 2);
        assertEq(_k(long).number(), 1, "the leg stays");

        // every ordinary call through the hub: refused, whoever makes it
        _usdc().mint(OWNER, 1e6);
        vm.startPrank(OWNER);
        _usdc().approve(address(hub), 1e6);
        vm.expectRevert(Kernel.KernelChanged.selector);
        IHubOwner(address(hub)).addCapital(1e6, 3);
        vm.expectRevert(Kernel.KernelChanged.selector);
        IHubOwner(address(hub)).requestWithdraw(1);
        vm.expectRevert(Kernel.KernelChanged.selector);
        _ownerStop(address(hub));
        vm.stopPrank();
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(Kernel.KernelChanged.selector);
        hub.send(0, 1e6, false, 0);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.KernelChanged.selector);
        hub.endRun();
        assertEq(_k(address(hub)).owner(), OWNER);
        assertEq(_usdc().balanceOf(address(hub)), 1_000e6, "nothing moved");

        // the owner's Stop is the logic's: it reverts, and the signed Stop stays unspent
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.KernelChanged.selector);
        _k(address(hub)).ownerStopSigned(em, sig);

        // the way out is the kernel's: a repair listed, applied by the owner alone
        bytes32 repair = _listRelease(c, 0, Domains.ETHEREUM, 3, address(hubImpl));
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.NotOwner.selector);
        _k(address(hub)).upgrade(repair);
        vm.prank(OWNER);
        _k(address(hub)).upgrade(repair);
        assertEq(_k(address(hub)).logic(), address(hubImpl));
        assertEq(_k(address(hub)).number(), 3);

        // the same signed Stop now stops the run, its leg with it
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(1, StopBy.OWNER);
        vm.prank(STRANGER);
        _k(address(hub)).ownerStopSigned(em, sig);
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        (,, bool revoked, bool unwinding) = _control(long, Domains.ETHEREUM);
        assertTrue(revoked && unwinding);
        (, uint256 booked,) = hub.books();
        assertEq(booked, 1_000e6, "the money still the owner's, at the hub");
    }

    function _chain1() internal pure returns (uint256[] memory x) {
        x = new uint256[](1);
        x[0] = 1;
    }
}
