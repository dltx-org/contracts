// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/*
 * The run is the owner's signed message, in the hub's world (the real hub on Ethereum; test legs leg3 on
 * Arbitrum, leg19 on HyperEVM and leg0 on Ethereum, beside the hub). A leg records `Run` relayed by
 * anyone only past every check, in order: the deadline, exactly one item naming it on its chain, that
 * item's owner generation, the strategy's hub, a run above its own, no position open, a group the
 * registry has not stopped, and the owner's signature (over `Create` when a configuration's hash is
 * given). A refusal reverts and uses nothing. A leg and its hub may be one run apart, and every stop
 * still reaches the leg: each case below runs for the leg beside the hub and for a remote one. Each leg
 * recorded the creation's run 1; the hub's run 1 ended empty.
 */
contract RunMessageTest is HubWorld {
    uint64 internal constant G = 3;

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The owner's run `epoch` in group G, naming every leg.
    function _run(uint64 epoch) internal view returns (OwnerMessages.Run memory) {
        return _runOf(address(hub), epoch, G);
    }

    /// `r` relayed to `l` on its chain by a stranger, signed by the owner (over `Create` when `configHash`
    /// is not zero); the world then returns to its chain.
    function _relay(WorldLeg l, OwnerMessages.Run memory r, bytes32 configHash) internal {
        bytes memory sig = _runSig(r, configHash, OWNER_PK);
        uint32 back = domain;
        on(_domainOf(l));
        vm.prank(STRANGER);
        LegOwner(address(l)).recordRun(r, configHash, sig);
        on(back);
    }

    /// `r` with `sig` relayed to `l`, expected to revert with `err`; the world stays on `l`'s chain.
    function _refused(WorldLeg l, OwnerMessages.Run memory r, bytes memory sig, bytes memory err) internal {
        if (domain != _domainOf(l)) on(_domainOf(l));
        vm.prank(STRANGER);
        vm.expectRevert(err);
        LegOwner(address(l)).recordRun(r, bytes32(0), sig);
    }

    function _err(bytes4 s) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(s);
    }

    /// The hub's next run from empty, the legs not told.
    function _add() internal {
        _approveFund(10e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
    }

    /// Every message delivered, the world on Ethereum.
    function _settle() internal {
        relayAll();
        on(Domains.ETHEREUM);
    }

    function _stopCount(address m) internal view returns (uint64 q) {
        (,,,,,, q) = WorldLeg(m).control();
    }

    function _assertLeg(WorldLeg l, uint64 run, bool revoked, bool unwinding) internal view {
        assertEq(
            abi.encode(_epoch(address(l)), _revoked(address(l)), _unwinding(address(l))),
            abi.encode(run, revoked, unwinding),
            "the leg's run and stop"
        );
    }

    function _legs() internal view returns (WorldLeg[2] memory) {
        return [leg0, leg3];
    }

    // ── the checks, in order ─────────────────────────────────────────────────────────────────────────

    /// A message failing every check is refused by the first; each fixed in turn, by the next.
    function test_the_checks_in_order() public {
        WorldLeg l = leg3;
        OwnerMessages.Run memory r = _run(1); // not above
        r.members[0].generation = 5;
        r.deadline = vm.getBlockTimestamp() - 1;
        reg.setStopped(G, true);
        l.setExposure(1);
        bytes memory bad = _runSig(r, bytes32(0), KEY_B);
        _refused(l, r, bad, _err(OwnerStore.Expired.selector));
        r.deadline = vm.getBlockTimestamp() + 1 hours;
        r.members[0].chainId = 1;
        _refused(l, r, bad, _err(OwnerStore.NotNamed.selector));
        r.members[0].chainId = chainIdOf(Domains.ARBITRUM);
        r.members[1].chainId = chainIdOf(Domains.ARBITRUM);
        r.members[1].member = address(l);
        _refused(l, r, bad, _err(LegOwner.NamedTwice.selector));
        r.members[1] = OwnerMessages.RunMember(chainIdOf(Domains.HYPEREVM), address(leg19), 0);
        _refused(l, r, bad, _err(OwnerStore.StaleGeneration.selector));
        r.members[0].generation = 0;
        _refused(l, r, bad, _err(LegOwner.StaleRun.selector));
        r.runEpoch = 2;
        _refused(l, r, bad, abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        l.setExposure(0);
        _refused(l, r, bad, _err(RegistryReads.GroupStopped.selector));
        reg.setStopped(G, false);
        _refused(l, r, bad, _err(OwnerStore.NotOwner.selector));
        assertEq(_epoch(address(l)), 1, "nothing recorded by any refusal");
        bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
        vm.expectEmit(address(l));
        emit MemberState.RunRecorded(2, G);
        vm.prank(STRANGER);
        LegOwner(address(l)).recordRun(r, bytes32(0), sig);
        assertEq(abi.encode(_epoch(address(l)), _group(address(l))), abi.encode(uint64(2), G));
    }

    /// A refusal uses nothing: the same signed message, relayed again once the leg is flat, is recorded.
    /// Then it is a replay, refused (`StaleRun`).
    function test_a_refusal_uses_nothing_and_a_replay_is_refused() public {
        for (uint256 i; i < 2; ++i) {
            WorldLeg l = _legs()[i];
            OwnerMessages.Run memory r = _run(2);
            bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
            l.setExposure(1);
            _refused(l, r, sig, abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
            l.setExposure(0);
            vm.prank(STRANGER);
            LegOwner(address(l)).recordRun(r, bytes32(0), sig);
            assertEq(_epoch(address(l)), 2);
            _refused(l, r, sig, _err(LegOwner.StaleRun.selector));
            on(Domains.ETHEREUM);
        }
    }

    /// A leg that missed a run catches up in one message: the hub at run 3, the leg at 1, `Run(3)`.
    function test_a_leg_that_missed_a_run_catches_up_at_once() public {
        _add();
        _send(2, 10e6);
        leg0.setStatus(true, false, 0);
        hub.endRun();
        _add();
        assertEq(_epoch(address(hub)), 3);
        for (uint256 i; i < 2; ++i) {
            WorldLeg l = _legs()[i];
            assertEq(_epoch(address(l)), 1, "the leg missed run 2");
            _relay(l, _run(3), bytes32(0));
            assertEq(abi.encode(_epoch(address(l)), _group(address(l))), abi.encode(uint64(3), G));
        }
    }

    /// The creation's form: the owner's one signature over `Create(configHash, Run)`. A signature over
    /// the bare `Run` relayed with a configuration's hash is not the owner's, nor the reverse.
    function test_the_creations_signature() public {
        bytes32 configHash = keccak256(abi.encode(config));
        OwnerMessages.Run memory r = _run(2);
        bytes memory overRun = _runSig(r, bytes32(0), OWNER_PK);
        bytes memory overCreate = _runSig(r, configHash, OWNER_PK);
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotOwner.selector);
        LegOwner(address(leg3)).recordRun(r, configHash, overRun);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotOwner.selector);
        LegOwner(address(leg3)).recordRun(r, bytes32(0), overCreate);
        vm.prank(STRANGER);
        LegOwner(address(leg3)).recordRun(r, configHash, overCreate);
        assertEq(_epoch(address(leg3)), 2);
    }

    /// A leg records no run in a group without a key.
    function test_no_run_in_a_group_without_a_key() public {
        on(Domains.ARBITRUM);
        reg.setKey(G, address(0));
        vm.prank(OWNER);
        vm.expectRevert(RegistryReads.NoKey.selector);
        LegOwner(address(leg3)).recordRunByOwner(2, G);
        reg.setKey(G, GROUP_KEY(G));
    }

    /// The owner's call takes the same checks but the message's: above, flat, a group not stopped.
    function test_the_owners_call_checks() public {
        on(Domains.ARBITRUM);
        reg.setStopped(G, true);
        vm.prank(OWNER);
        vm.expectRevert(RegistryReads.GroupStopped.selector);
        LegOwner(address(leg3)).recordRunByOwner(2, G);
        reg.setStopped(G, false);
        vm.prank(OWNER);
        vm.expectRevert(LegOwner.StaleRun.selector);
        LegOwner(address(leg3)).recordRunByOwner(1, G);
        vm.expectEmit(address(leg3));
        emit MemberState.RunRecorded(5, G);
        vm.prank(OWNER);
        LegOwner(address(leg3)).recordRunByOwner(5, G);
    }

    // ── the leg ahead: the owner's Run(e+1) lands before the hub's Add ───────────────────────────────

    /// The hub at run 1 stops by its owner's Stop: the leg, at run 2, stops its run 2.
    function test_leg_ahead_then_the_hubs_owner_stop() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) _rebuild("again");
            WorldLeg l = _legs()[i];
            _relay(l, _run(2), bytes32(0));
            vm.prank(OWNER);
            _ownerStop(address(hub));
            _settle();
            _assertLeg(l, 2, true, true);
        }
    }

    /// The hub at run 1 stops by the hatch: the leg, at run 2, stops its run 2.
    function test_leg_ahead_then_the_hubs_hatch() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) {
                reg.setStopped(0, false);
                _rebuild("again");
            }
            WorldLeg l = _legs()[i];
            _relay(l, _run(2), bytes32(0));
            reg.setStopped(0, true); // the hub's group, not the leg's run's
            hub.stopStopped();
            _settle();
            _assertLeg(l, 2, true, true);
        }
    }

    /// The hub at run 1 stops on another leg's stop of run 1: the leg, at run 2, stops its run 2.
    function test_leg_ahead_then_the_hub_stops_on_another_legs_stop() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) _rebuild("again");
            WorldLeg l = _legs()[i];
            _relay(l, _run(2), bytes32(0));
            on(Domains.HYPEREVM);
            vm.prank(OWNER);
            _ownerStop(address(leg19));
            _settle();
            assertTrue(_revoked(address(hub)), "the hub stopped on leg19's stop");
            _assertLeg(l, 2, true, true);
        }
    }

    // ── the leg behind: the hub's Add, then its stop before Run(e+1) lands ───────────────────────────

    /// The hub at run 2 stops before the leg hears of it: the leg stops its run 1; the owner's Run(2)
    /// then lands, the leg still stopped.
    function test_leg_behind_then_the_hubs_stop() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) _rebuild("again");
            WorldLeg l = _legs()[i];
            _add();
            vm.prank(OWNER);
            _ownerStop(address(hub));
            _settle();
            _assertLeg(l, 1, true, true);
            _relay(l, _run(2), bytes32(0));
            _settle();
            _assertLeg(l, 2, true, true);
        }
    }

    // ── the leg ahead stopping first ─────────────────────────────────────────────────────────────────

    /// The leg at run 2 stops by its owner's Stop and tells its hub, still at run 1: the hub stops.
    function test_leg_ahead_stops_by_its_owner_and_the_hub_follows() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) _rebuild("again");
            WorldLeg l = _legs()[i];
            _relay(l, _run(2), bytes32(0));
            on(_domainOf(l));
            vm.prank(OWNER);
            _ownerStop(address(l));
            _settle();
            _assertLeg(l, 2, true, true);
            assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub at run 1 stopped");
            assertEq(_epoch(address(hub)), 1);
            _assertLeg(leg19, 1, true, true);
        }
    }

    /// The leg at run 2 stops by the hatch (its run's group stopped) and tells its hub, at run 1: the
    /// hub stops.
    function test_leg_ahead_stops_by_the_hatch_and_the_hub_follows() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) {
                reg.setStopped(G, false);
                _rebuild("again");
            }
            WorldLeg l = _legs()[i];
            _relay(l, _run(2), bytes32(0));
            reg.setStopped(G, true);
            on(_domainOf(l));
            l.stopStopped();
            _settle();
            _assertLeg(l, 2, true, true);
            assertTrue(_revoked(address(hub)), "the hub at run 1 stopped");
        }
    }

    // ── the leg behind stopping ──────────────────────────────────────────────────────────────────────

    /// The hub at run 2, the leg at run 1 stops by its owner: its tell of run 1 is late at the hub and
    /// ignored, the leg stopped all the same. The owner's Run(2) then lands: the leg stays stopped and
    /// tells its hub a stop of run 2, which the hub takes.
    function test_leg_behind_stops_its_tell_ignored_then_heard_with_its_run() public {
        for (uint256 i; i < 2; ++i) {
            if (i == 1) _rebuild("again");
            WorldLeg l = _legs()[i];
            _add();
            on(_domainOf(l));
            vm.prank(OWNER);
            _ownerStop(address(l));
            _settle();
            _assertLeg(l, 1, true, true);
            assertFalse(_revoked(address(hub)), "a stop of run 1 at a hub on run 2: ignored");
            assertEq(_stopCount(address(hub)), 0);
            _relay(l, _run(2), bytes32(0));
            _settle();
            _assertLeg(l, 2, true, true);
            assertTrue(_revoked(address(hub)), "the stop at run 2 reached the hub");
        }
    }

    // ── no run lifts a stop ──────────────────────────────────────────────────────────────────────────

    /// A stopped leg takes the owner's next runs, any step up, and stays revoked: only the owner's Allow
    /// lifts it.
    function test_no_run_lifts_revoked() public {
        for (uint256 i; i < 2; ++i) {
            WorldLeg l = _legs()[i];
            on(_domainOf(l));
            if (!_revoked(address(l))) {
                vm.prank(OWNER);
                _ownerStop(address(l)); // the first leg's stop stops the hub, which stops the second
            }
            l.setUnwinding(false);
            _settle();
            _relay(l, _run(2), bytes32(0));
            _relay(l, _run(5), bytes32(0));
            assertEq(_epoch(address(l)), 5);
            assertTrue(_revoked(address(l)), "still revoked");
            on(_domainOf(l));
            vm.prank(GROUP_KEY(G));
            vm.expectRevert(MemberState.Revoked.selector);
            l.work();
            on(Domains.ETHEREUM);
        }
    }
}
