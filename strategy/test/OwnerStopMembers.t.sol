// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {MemberState} from "../src/MemberState.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {StopBy, StrategyConfig} from "../src/Types.sol";

/*
 * The owner's one Stop through the kernel at every member of a real strategy (the hub on Ethereum, leg3
 * on Arbitrum, leg19 on HyperEVM, leg0 beside the hub): one signature naming any members, each item at
 * the member's recorded run, its count of stops and its owner generation, relayed by anyone on the
 * member's chain; or the owner's own call there. A member already stopped refuses it, a leg with no run
 * takes it at run 0, an Allow makes it act again, and a Stop once applied is stale. The run's group is 3.
 */
contract OwnerStopMembersTest is HubWorld {
    uint64 internal constant G = 3;

    function setUp() public virtual override {
        super.setUp();
        _fund(10e6, G);
        _relayMessages();
    }

    function _stops(address m) internal view returns (uint64 q) {
        (,,,,,, q) = WorldLeg(m).control();
    }

    /// A leg on another chain than its hub: stopped by the owner's signed Stop on its chain, by the owner,
    /// the run unmoved and no owner nonce used; its hub told by message, which stops in turn.
    function test_signed_stop_at_a_remote_leg() public {
        uint64 e = _epoch(address(leg19));
        assertGt(e, 0, "a run recorded");
        on(Domains.HYPEREVM);
        KernelMessages.Stop memory st = _stopFor(address(leg19), Domains.HYPEREVM);
        vm.expectEmit(address(leg19));
        emit MemberState.Stopped(e, StopBy.OWNER);
        vm.prank(STRANGER);
        Kernel(payable(address(leg19))).ownerStopSigned(st, _stopSig(st, OWNER_PK));
        assertTrue(_revoked(address(leg19)) && _unwinding(address(leg19)));
        assertEq(_epoch(address(leg19)), e, "the epoch never moves");
        assertEq(leg19.stopBy(), StopBy.OWNER);
        assertEq(_stops(address(leg19)), 1);
        assertEq(LegOwner(address(leg19)).lastOwnerNonce(), 0, "no nonce used");
        assertFalse(_revoked(address(hub)), "not yet told");
        _relayMessages();
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub told, and stopped");
        assertTrue(_unwinding(address(leg3)) && _unwinding(address(leg0)), "and every other leg");
    }

    /// One signature naming the hub and both remote legs, relayed at each on its chain, stops each by the
    /// owner before the hub's own stop reaches it.
    function test_one_signature_every_member() public {
        address[3] memory ms = [address(hub), address(leg3), address(leg19)];
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        KernelMessages.Stop memory st;
        st.items = new KernelMessages.StopItem[](3);
        for (uint256 i; i < 3; ++i) {
            KernelMessages.Stop memory one = _stopFor(ms[i], ds[i]);
            st.items[i] = one.items[0];
            st.deadline = one.deadline;
        }
        bytes memory sig = _stopSig(st, OWNER_PK);
        for (uint256 i; i < 3; ++i) {
            on(ds[i]);
            vm.prank(STRANGER);
            Kernel(payable(ms[i])).ownerStopSigned(st, sig);
            assertTrue(_revoked(ms[i]), "stopped");
        }
        on(Domains.HYPEREVM);
        assertEq(leg19.stopBy(), StopBy.OWNER, "by the owner, not by its hub's message");
        _relayMessages();
        assertTrue(_revoked(address(leg0)), "the leg beside the hub stopped by the hub");
    }

    /// Stop, Allow, Stop: the Allow leaves the count, so the next Stop names it and acts; each Stop once
    /// applied is stale, so a replay is refused before the leg is reached.
    function test_repeatable_after_an_allow() public {
        on(Domains.ARBITRUM);
        KernelMessages.Stop memory first = _stopFor(address(leg3), Domains.ARBITRUM);
        bytes memory firstSig = _stopSig(first, OWNER_PK);
        vm.prank(STRANGER);
        Kernel(payable(address(leg3))).ownerStopSigned(first, firstSig);
        _ownerAllow(address(leg3), Domains.ARBITRUM);
        assertFalse(_revoked(address(leg3)));
        assertEq(_stops(address(leg3)), 1, "the Allow leaves the count");
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.StaleStop.selector);
        Kernel(payable(address(leg3))).ownerStopSigned(first, firstSig);
        KernelMessages.Stop memory second = _stopFor(address(leg3), Domains.ARBITRUM);
        vm.prank(STRANGER);
        Kernel(payable(address(leg3))).ownerStopSigned(second, _stopSig(second, OWNER_PK));
        assertTrue(_revoked(address(leg3)));
        assertEq(_stops(address(leg3)), 2);
    }

    /// The hub: stopped, allowed again by its owner, stopped again by a Stop at its count now.
    function test_hub_repeatable_after_its_allow() public {
        _ownerStopSigned(address(hub), Domains.ETHEREUM);
        assertTrue(_revoked(address(hub)));
        _allowHere(address(hub));
        assertFalse(_revoked(address(hub)));
        _ownerStopSigned(address(hub), Domains.ETHEREUM);
        assertTrue(_revoked(address(hub)));
        assertEq(_stops(address(hub)), 2);
    }

    /// A member already stopped (here by its hub's bridged stop) refuses the owner's Stop, signed or
    /// called: no relayed Stop is a no-op at DLTX's cost.
    function test_already_stopped_refused() public {
        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relayMessages();
        assertTrue(_revoked(address(leg19)));
        on(Domains.HYPEREVM);
        uint64 stops = _stops(address(leg19));
        KernelMessages.Stop memory st = _stopFor(address(leg19), Domains.HYPEREVM);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(address(leg19))).ownerStopSigned(st, _stopSig(st, OWNER_PK));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(address(leg19))).ownerStop();
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(address(hub))).ownerStop();
        assertEq(_stops(address(leg19)), stops, "the count unmoved");
    }

    /// A leg that records no run yet (made before its hub, the owner's run not yet relayed) takes the
    /// owner's Stop at run 0, by its call or its signature: the owner may always stop a member it owns.
    function test_no_run_stops_at_run_0() public {
        Part[] memory parts = _parts();
        StrategyConfig memory c = _list(parts, profile(ETH_MAX_AGE), "no run yet", RELEASE);
        _createOn(Domains.ARBITRUM, c);
        address[] memory m = _addresses(c, parts.length);
        on(Domains.ARBITRUM);
        assertEq(_epoch(m[1]), 0, "no run recorded");
        KernelMessages.Stop memory st = _stopFor(m[1], Domains.ARBITRUM);
        assertEq(st.items[0].runEpoch, 0);
        bytes memory sig = _stopSig(st, OWNER_PK);
        vm.expectEmit(m[1]);
        emit MemberState.Stopped(0, StopBy.OWNER);
        vm.prank(STRANGER);
        Kernel(payable(m[1])).ownerStopSigned(st, sig);
        assertTrue(_revoked(m[1]) && _unwinding(m[1]), "stopped at run 0");
        assertEq(_epoch(m[1]), 0, "the run unmoved");
        assertEq(_stops(m[1]), 1);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(m[1])).ownerStop();
        _ownerAllow(m[1], Domains.ARBITRUM);
        assertFalse(_revoked(m[1]), "the owner's Allow at run 0 lifts it");
        vm.prank(OWNER);
        Kernel(payable(m[1])).ownerStop();
        assertTrue(_revoked(m[1]), "and the owner's call stops it again");
        assertEq(_stops(m[1]), 2);
    }

    /// The owner's own call takes no nonce: a signed Allow at the next nonce still lands after it.
    function test_call_uses_no_owner_nonce() public {
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(leg3));
        assertEq(LegOwner(address(leg3)).lastOwnerNonce(), 0);
        _ownerAllow(address(leg3), Domains.ARBITRUM);
        assertEq(LegOwner(address(leg3)).lastOwnerNonce(), 1, "the Allow at nonce 1 landed");
    }
}
