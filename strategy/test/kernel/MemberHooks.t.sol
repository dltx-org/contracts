// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {HubWorld} from "../fixtures/HubWorld.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {IHubUnwind} from "../../src/interfaces/IHub.sol";
import {MemberState} from "../../src/MemberState.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {StopBy} from "../../src/Types.sol";
import {RegistryReads} from "../../src/lib/RegistryReads.sol";

/*
 * The members' kernel hooks on real strategies: the owner's Stop stops the member's recorded run (the hub
 * every leg told, a leg beside it its hub told), refused for any other run or count before anything
 * changes and at a member already stopped; an upgrade applies at each member it names when relayed
 * there, and a migration reads the group of the member's recorded run.
 */
contract MemberHooksTest is HubWorld {
    uint256 internal constant DEADLINE = 1 hours;

    function _k(address member) internal pure returns (Kernel) {
        return Kernel(payable(member));
    }

    /// Release 2 of the hub's and the Ethereum leg's lines, listed; their ids.
    function _listTwo() internal returns (bytes32 hubNext, bytes32 legNext) {
        hubNext = _listRelease(config, 0, Domains.ETHEREUM, 2, address(hubImpl));
        legNext = _listRelease(config, 3, Domains.ETHEREUM, 2, address(impl0));
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    // ── the owner's Stop ─────────────────────────────────────────────────────────────────────────────

    /// The owner's signed Stop for the hub's run, relayed by anyone, stops the hub by the owner, every
    /// leg told.
    function test_signed_stop_stops_the_hub() public {
        _fund(100e6, 3);
        // the stop the kernel's Stop runs is the hub's own call only: never routed, never on the module
        vm.prank(OWNER);
        vm.expectRevert(MemberState.Unsupported.selector);
        IHubUnwind(address(hub)).ownerStopped();
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwindModule.ownerStopped();
        (uint64 run,,) = hub.runState();
        KernelMessages.Stop memory st = _stopFor(address(hub), Domains.ETHEREUM);
        bytes32 d = OwnerSig.digest(KernelMessages.hash(st));
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(run, StopBy.OWNER);
        vm.expectEmit(address(hub));
        emit Kernel.OwnerStopApplied(d, 1);
        vm.prank(STRANGER);
        _k(address(hub)).ownerStopSigned(st, _stopSig(st, OWNER_PK));
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        (,,,,,, uint8 by,) = _unwindState();
        assertEq(by, StopBy.OWNER);
        // the leg on Ethereum by the call, the others by message
        assertTrue(_revoked(address(leg0)) && _unwinding(address(leg0)));
        _relayMessages();
        assertTrue(_unwinding(address(leg3)) && _unwinding(address(leg19)));
        assertEq(_epoch(address(leg19)), run);
        // the key may not act any more
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.Unwinding.selector);
        hub.send(0, 1e6, false, 0);
    }

    /// The owner's own Stop at a leg beside its hub stops the leg's recorded run, by the owner, and the
    /// leg tells its hub, which stops in turn. A second Stop of the leg, revoked, is refused.
    function test_stop_at_a_leg_stops_its_run_and_tells_the_hub() public {
        _fund(100e6, 3);
        vm.prank(OWNER);
        _ownerStop(address(leg0));
        assertTrue(_revoked(address(leg0)) && _unwinding(address(leg0)));
        assertEq(leg0.tellPending(), 0, "the hub told");
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        (,,,,,, uint8 by,) = _unwindState();
        assertEq(by, StopBy.MEMBER);
        vm.recordLogs();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        _k(address(leg0)).ownerStop();
        assertEq(vm.getRecordedLogs().length, 0);
    }

    /// A Stop for another run than the one recorded, or at another count of stops, is refused before
    /// anything changes.
    function test_stop_other_run_or_count_refused() public {
        _fund(100e6, 3);
        address[2] memory ms = [address(hub), address(leg0)];
        for (uint256 i; i < 2; ++i) {
            KernelMessages.Stop memory st = _stopFor(ms[i], Domains.ETHEREUM);
            uint64 run = st.items[0].runEpoch;
            uint64[3] memory others = [run - 1, run + 1, 0];
            for (uint256 j; j < 3; ++j) {
                st.items[0].runEpoch = others[j];
                vm.expectRevert(Kernel.WrongRun.selector);
                _k(ms[i]).ownerStopSigned(st, _stopSig(st, OWNER_PK));
            }
            st.items[0].runEpoch = run;
            st.items[0].stopCount += 1;
            vm.expectRevert(Kernel.StaleStop.selector);
            _k(ms[i]).ownerStopSigned(st, _stopSig(st, OWNER_PK));
        }
        assertFalse(_revoked(address(hub)) || _unwinding(address(hub)));
        assertFalse(_revoked(address(leg0)) || _unwinding(address(leg0)));
    }

    // ── upgrades and migrations on real members ─────────────────────────────────────────────────────

    /// One signed envelope naming the hub and its leg on Ethereum: relayed to each, each moves at once;
    /// the hub's upgrade never moves its leg by itself.
    function test_one_envelope_moves_each_member_named() public {
        (bytes32 hubNext, bytes32 legNext) = _listTwo();
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](2);
        u.items[0] = KernelMessages.UpgradeItem(1, address(hub), 1, hubNext, 0, 0);
        u.items[1] = KernelMessages.UpgradeItem(1, address(leg0), 1, legNext, 0, 0);
        u.deadline = _now() + DEADLINE;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(KernelMessages.hash(u)));
        bytes memory sig = abi.encodePacked(r, s, v);
        vm.expectEmit(address(hub));
        emit Kernel.UpgradeApplied(1, hubNext, 1);
        vm.prank(STRANGER);
        _k(address(hub)).upgradeSigned(u, sig);
        assertEq(_k(address(hub)).number(), 2);
        assertEq(_k(address(leg0)).number(), 1, "the leg waits for its own item");
        vm.prank(STRANGER);
        _k(address(leg0)).upgradeSigned(u, sig);
        assertEq(_k(address(leg0)).number(), 2);
        // a replay at either is refused
        vm.expectRevert(Kernel.BadNonce.selector);
        _k(address(hub)).upgradeSigned(u, sig);
        vm.expectRevert(Kernel.BadNonce.selector);
        _k(address(leg0)).upgradeSigned(u, sig);
        // the members on other chains are untouched
        on(Domains.ARBITRUM);
        assertEq(_k(address(leg3)).number(), 1);
        on(Domains.ETHEREUM);
    }

    /// A successor registry with no key for the run's group: nobody there could protect it, and the hub
    /// and its leg refuse to move there; once the group has its key there, each moves.
    function test_migration_reads_the_run_group() public {
        _fund(100e6, 3);
        Registry fresh = new Registry(ADMIN);
        _list(registryOf[Domains.ETHEREUM], 4, bytes32(0), abi.encode(address(fresh), address(fresh).codehash));
        vm.startPrank(OWNER);
        vm.expectRevert(RegistryReads.NoKey.selector);
        _k(address(hub)).migrate(address(fresh));
        vm.expectRevert(RegistryReads.NoKey.selector);
        _k(address(leg0)).migrate(address(fresh));
        vm.stopPrank();
        vm.prank(ADMIN);
        fresh.setExecutionKey(4, STRANGER);
        vm.prank(OWNER);
        vm.expectRevert(RegistryReads.NoKey.selector);
        _k(address(hub)).migrate(address(fresh));
        vm.prank(ADMIN);
        fresh.setExecutionKey(3, STRANGER);
        vm.startPrank(OWNER);
        _k(address(hub)).migrate(address(fresh));
        _k(address(leg0)).migrate(address(fresh));
        vm.stopPrank();
        assertEq(_k(address(hub)).registry(), address(fresh));
        assertEq(_k(address(leg0)).registry(), address(fresh));
    }

    function _unwindState()
        internal
        view
        returns (int256, int256, uint256, uint256, uint256, uint256, uint8 stopBy, uint8 tellPending)
    {
        (,,,, stopBy, tellPending) = HubUnwind(address(hub)).unwindState();
    }
}
