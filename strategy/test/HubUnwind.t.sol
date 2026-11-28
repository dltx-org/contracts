// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {HubFeeWorld} from "./HubFee.t.sol";
import {Domains} from "./Helpers.sol";
import {IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {Hub} from "../src/Hub.sol";
import {HubState} from "../src/HubState.sol";
import {HubUnwind} from "../src/HubUnwind.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {ILeg} from "../src/interfaces/IMember.sol";
import {StopBy} from "../src/Types.sol";

/// The hub's code with its internal `_free()` exposed beside `free()`, for a test to read both.
contract HubFreeProbe is Hub {
    constructor(address usdc, address[4] memory m, bytes32[4] memory h)
        Hub(usdc, m[0], h[0], m[1], h[1], m[2], h[2], m[3], h[3])
    {}

    function freeInternal() external view returns (uint256) {
        return _free();
    }
}

/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCooling {
    function cool(address target) external;
}

/*
 * The hub's unwind module in the hub's world (the hub on Ethereum, leg3 on Arbitrum as link 0, leg19 on
 * HyperEVM as link 1, leg0 on the hub's chain as link 2): the stop and its tells, the escape hatch, a
 * leg's stop, the routes to debtor legs on any chain, the settlement and its fee, the end of the unwind,
 * and late arrivals. The run's group is 3, the fee address `FEES`. Money a leg gained
 * reaches the hub by leg0's counted send home (`_legBack`). Amounts are USDC units (6 decimals).
 */
abstract contract HubUnwindWorld is HubFeeWorld {
    IHubUnwind internal unwind;

    function setUp() public virtual override {
        super.setUp();
        unwind = IHubUnwind(address(hub));
    }

    /// The owner stops the strategy (the world moved to Ethereum first only if it is elsewhere, so that an
    /// expected event is the hub's).
    function _stop() internal {
        if (domain != Domains.ETHEREUM) on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hub));
    }

    /// A stranger drives the unwind one step.
    function _step() internal {
        if (domain != Domains.ETHEREUM) on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        unwind.unwindStep();
    }

    /// Leg0 sends `amount` home by its counted move, holding it first (what it gains above what it held).
    function _legBack(uint256 amount) internal {
        on(Domains.ETHEREUM);
        uint256 held = usdc().balanceOf(address(leg0));
        if (held < amount) usdc().mint(address(leg0), amount - held);
        leg0.sendToHub(amount);
    }

    function _ownerBalance() internal view returns (uint256) {
        return usdc().balanceOf(OWNER);
    }

    function _pendingTells() internal view returns (uint8 p) {
        (,,,,, p) = unwind.unwindState();
    }

    function _stopBy() internal view returns (uint8 by) {
        (,,,, by,) = unwind.unwindState();
    }

    function _exitFeePaid() internal view returns (uint256 paid) {
        (, paid,,,,) = unwind.unwindState();
    }

    /// The hub's counted sends to link `k`.
    function _sentTo(uint8 k) internal view returns (uint256) {
        (uint256[4] memory sent,,) = hub.counters();
        return sent[k];
    }

    /// The hub's stop reaches the legs on other chains, then the owner's signed Allow at each: a new run
    /// starts only with every leg allowed (a leg still revoked stops it).
    function _allowRemoteLegs() internal {
        _relayMessages();
        _ownerAllow(address(leg3), Domains.ARBITRUM);
        _ownerAllow(address(leg19), Domains.HYPEREVM);
        assertFalse(_revoked(address(leg3)) || _revoked(address(leg19)));
    }

    /// The owner's stop, called with exactly `gas`.
    function _stopWithGas(uint256 gas) internal returns (bool ok, bytes memory out) {
        vm.prank(OWNER);
        (ok, out) = address(hub).call{gas: gas}(abi.encodeWithSignature("ownerStop()"));
    }

    function _coolAll() internal {
        address[14] memory all = [
            address(hub), address(hubImpl), address(unwindModule), address(feeModule), address(leg0), address(impl0),
            address(leg3), address(impl3), address(leg19), address(impl19), USDC_ETHEREUM, TRANSMITTER, address(reg),
            address(kernel)
        ];
        for (uint256 i; i < all.length; ++i) {
            VmCooling(address(vm)).cool(all[i]);
        }
    }
}

/// The performance fee at 15 %.
contract HubUnwindTest is HubUnwindWorld {

    // ── the stop ─────────────────────────────────────────────────────────────────────────────────────

    /// The owner's stop: the hub revoked and unwinding, the leg on its chain stopped by call, the legs on
    /// other chains by a fast message each.
    function test_stopRevokesUnwindsAndTellsEveryLeg() public {
        _fundHub(100e6);
        uint256 sentBefore = MockTransmitter(TRANSMITTER).sentCount();
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(2, StopBy.OWNER);
        _stop();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertEq(_stopBy(), StopBy.OWNER);
        assertTrue(_unwinding(address(leg0)), "the leg on the hub's chain, at once");
        assertTrue(_revoked(address(leg0)));
        assertFalse(_unwinding(address(leg3)));
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        assertEq(t.sentCount(), sentBefore + 2);
        for (uint256 i = sentBefore; i < sentBefore + 2; ++i) {
            assertEq(t.sent(i).minFinalityThreshold, 1000, "fast");
        }
        assertEq(_pendingTells(), 0);
        _relayMessages();
        assertTrue(_unwinding(address(leg3)));
        assertTrue(_revoked(address(leg3)));
        assertTrue(_unwinding(address(leg19)));
        assertEq(_epoch(address(leg19)), 2, "the run the hub stopped");
        // the execution key may not act any more
        vm.prank(KEY);
        vm.expectRevert(MemberState.Unwinding.selector);
        hub.send(0, 1e6, false, 0);
    }

    /// The owner's Stop of a stopped hub is refused: it says nothing and tells no one again.
    function test_aSecondStopIsRefused() public {
        _fundHub(10e6);
        _stop();
        uint256 sent = MockTransmitter(TRANSMITTER).sentCount();
        (,,,,,, uint64 queue) = hub.control();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        _ownerStop(address(hub));
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent, "no tell again");
        (,,,,,, uint64 queueAfter) = hub.control();
        assertEq(queueAfter, queue, "a refused stop voids nothing");
    }

    /// A hub that unwound already (stopped, not unwinding) refuses a Stop; allowed again, a Stop unwinds it.
    function test_aStopOfAnUnwoundHubUnwindsAgainOnceAllowed() public {
        _fundHub(100e6);
        _stop();
        _step();
        assertTrue(hub.settled(), "unwound: settled, not unwinding");
        _allowHere(address(hub));
        _stop();
        assertTrue(_unwinding(address(hub)) && !hub.settled(), "allowed, then stopped: it unwinds again");
        _step();
        assertTrue(hub.settled());
    }

    /// A leg on the hub's chain whose residue is the last to settle (read live, no report to end the
    /// unwind): the strategy reads unsettled while unwinding, and anyone's end ends it.
    function test_aSameChainLegSettlingLastEndsByAnyonesFinish() public {
        _fundHub(100e6);
        _send(2, 50e6);
        leg0.setStatus(false, false, 0);
        _stop();
        _step();
        assertEq(_ownerBalance(), 50e6);
        leg0.setStatus(true, true, 0); // its $50 now unsellable residue
        assertTrue(_unwinding(address(hub)));
        assertFalse(hub.settled(), "unwinding: never settled");
        vm.prank(STRANGER);
        unwind.finishIfSettled();
        assertFalse(_unwinding(address(hub)));
        assertTrue(hub.settled());
    }

    /// With two legs on other chains and one on the hub's chain, the stop fits the owner account's
    /// HUB_GAS (500,000) with everything cold. With Circle's transmitter mocked (its outbox unmetered) this
    /// is a regression guard; the fork drill measures it against Circle's own contracts.
    function test_stopWithTwoRemoteLegsAndOneLocalFitsHubGas() public {
        _fundHub(100e6);
        _coolAll();
        uint256 g = gasleft();
        (bool ok,) = _stopWithGas(500_000);
        uint256 used = g - gasleft();
        assertTrue(ok, "within HUB_GAS");
        assertTrue(_unwinding(address(hub)));
        assertEq(_pendingTells(), 0, "both told");
        emit log_named_uint("stop() gas, two remote legs and one on the hub's chain, through the kernel", used);
        assertLt(used, 500_000);
    }

    /// With less gas than its messages need, the stop reverts whole: never a skipped tell. Short of a
    /// message's try it says `GasTooLow`; shorter still it runs out before, and reverts all the same.
    function test_stopUnderGasRevertsNeverSkips() public {
        _fundHub(100e6);
        (bool ok, bytes memory out) = _stopWithGas(250_000);
        assertFalse(ok);
        assertEq(bytes4(out), MemberState.GasTooLow.selector);
        (ok,) = _stopWithGas(150_000);
        assertFalse(ok);
        assertFalse(_unwinding(address(hub)));
        assertFalse(_revoked(address(hub)));
        assertFalse(_unwinding(address(leg0)));
    }

    /// A stop Circle refuses is pending for each leg on another chain, never skipped; anyone tells it
    /// later, once, and only while unwinding.
    function test_aCircleRefusedStopIsPendingAndRetried() public {
        _fundHub(10e6);
        blockCircle(true);
        vm.expectEmit(address(hub));
        emit HubUnwind.StopTellPending(0);
        vm.expectEmit(address(hub));
        emit HubUnwind.StopTellPending(1);
        _stop();
        assertTrue(_unwinding(address(hub)));
        assertTrue(_unwinding(address(leg0)));
        assertEq(_pendingTells(), 3);
        vm.prank(STRANGER);
        vm.expectRevert();
        unwind.tellStop(0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.tellStop(2);
        blockCircle(false);
        vm.expectEmit(address(hub));
        emit HubUnwind.StopTold(0);
        vm.prank(STRANGER);
        unwind.tellStop(0);
        assertEq(_pendingTells(), 2);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.tellStop(0);
        _relayMessages();
        assertTrue(_unwinding(address(leg3)));
        assertFalse(_unwinding(address(leg19)));
        // once the unwind ended a stop still pending is told while the stop holds, never after an allow
        _step();
        assertFalse(_unwinding(address(hub)));
        assertTrue(_revoked(address(hub)));
        assertEq(_pendingTells(), 2);
        uint256 snap = vm.snapshotState();
        unwind.tellStop(1);
        _relayMessages();
        assertTrue(_unwinding(address(leg19)));
        vm.revertToState(snap);
        _allowHere(address(hub));
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.tellStop(1);
    }

    /// A leg that stopped the run by itself (here its escape hatch) stops the hub, which tells the other
    /// legs and never the one that told it.
    function test_aLegsStopStopsTheHubAndTheOtherLegs() public {
        _fundHub(10e6);
        reg.setStopped(3, true);
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        leg19.stopStopped();
        on(Domains.ETHEREUM);
        assertTrue(_unwinding(address(leg19)));
        assertFalse(_revoked(address(hub)));
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        uint256 before = t.sentCount();
        _relayMessages();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertEq(_stopBy(), StopBy.MEMBER);
        assertTrue(_unwinding(address(leg0)));
        assertTrue(_unwinding(address(leg3)), "told, and relayed");
        for (uint256 i = before; i < t.sentCount(); ++i) {
            assertTrue(t.sent(i).destinationDomain != Domains.HYPEREVM, "never back to the leg that told it");
        }
        assertEq(t.sentCount(), before + 1, "one message, to leg3");
    }

    /// The escape hatch: refused before the registry stopped the run's group (its check-ins stopped) and
    /// before any run; then anyone's, and the hub stops as the owner's stop does.
    /// A stop of an earlier run still reaches the hub: leg19's escape hatch stops it in run 1 while Circle
    /// refuses its tell (kept pending), the hub empties and starts run 2; leg19, still revoked, records
    /// run 2 and tells the hub a stop of it, so the hub never runs with a leg that stopped.
    function test_aLegStillRevokedStopsTheHubsNextRun() public {
        leg0.setStatus(true, false, 0);
        _fundHub(100e6);
        MockTransmitter(TRANSMITTER).setPaused(true);
        reg.setStopped(3, true);
        on(Domains.HYPEREVM);
        leg19.stopStopped();
        on(Domains.ETHEREUM);
        reg.setStopped(3, false);
        assertTrue(_revoked(address(leg19)));
        assertEq(leg19.tellPending(), StopBy.HATCH, "its tell refused: pending");
        MockTransmitter(TRANSMITTER).setPaused(false);
        _payout(100e6);
        assertTrue(hub.settled());
        _fundHub(10e6);
        (uint64 e,,) = hub.runState();
        assertEq(e, 3, "a new run");
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "stopped by the leg still revoked");
        assertEq(_stopBy(), StopBy.MEMBER);
        assertEq(leg19.tellPending(), 0, "the hub told: nothing pending");
    }

    function test_theHatchUnwindsWhenCheckInsStop() public {
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector); // the creation's run, closed
        hub.stopStopped();
        _fundHub(10e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        hub.stopStopped();
        reg.setStopped(3, true);
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(2, StopBy.HATCH);
        vm.prank(STRANGER);
        hub.stopStopped();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertEq(_stopBy(), StopBy.HATCH);
        assertTrue(_unwinding(address(leg0)));
        _relayMessages();
        assertTrue(_unwinding(address(leg3)));
        assertTrue(_unwinding(address(leg19)));
        // a second hatch changes nothing: no message, no state
        uint256 sent = MockTransmitter(TRANSMITTER).sentCount();
        (,,,,,, uint64 queue) = hub.control();
        vm.recordLogs();
        vm.prank(STRANGER);
        hub.stopStopped();
        assertEq(vm.getRecordedLogs().length, 0);
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent);
        (,,,,,, uint64 queueAfter) = hub.control();
        assertEq(queueAfter, queue);
        // once the unwind ended, the hatch on the idle hub does nothing either
        _step();
        assertFalse(_unwinding(address(hub)));
        vm.recordLogs();
        vm.prank(STRANGER);
        hub.stopStopped();
        assertEq(vm.getRecordedLogs().length, 0);
        assertFalse(_unwinding(address(hub)));
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent);
    }

    // ── the unwind's steps ───────────────────────────────────────────────────────────────────────────

    /// A leg on another chain that reports a debt receives it by a standard burn, less what is already
    /// on its way to it; one that never reported receives nothing; the rest goes to the owner.
    function test_unwindRoutesToARemoteDebtorLessInFlight() public {
        _fundHub(500e6);
        leg3.setStatus(false, false, 300e6);
        _report(leg3);
        _stop();
        _relayMessages();
        _step();
        assertEq(_sentTo(0), 300e6);
        assertEq(_sentTo(1), 0, "never reported: nothing");
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        MockTokenMessenger.Burn memory b = mm.burn(mm.burnCount() - 1);
        assertEq(b.minFinalityThreshold, 2000, "standard");
        assertEq(b.destinationCaller, _b(address(leg3)), "only the leg completes it");
        assertEq(_ownerBalance(), 200e6, "the rest home");
        _fundless(100e6); // cash at the hub again: still nothing for the debt already on its way
        _step();
        assertEq(_sentTo(0), 300e6, "in flight: nothing more");
        assertEq(_ownerBalance(), 300e6);
        // landed and repaid: nothing owed, nothing more
        // landed, not yet repaid: its debt net of what it holds is 0, nothing more
        _mintAt(address(leg3));
        _report(leg3);
        _fundless(10e6);
        _step();
        assertEq(_sentTo(0), 300e6);
        // a debt above what it holds once the money landed: the rest owed, so sent
        leg3.setStatus(false, false, 350e6);
        _report(leg3);
        _fundless(60e6);
        _step();
        assertEq(_sentTo(0), 350e6);
    }

    /// USDC for the hub from outside, during the unwind: the owner's capital.
    function _fundless(uint256 amount) internal {
        usdc().mint(address(hub), amount);
    }

    /// A leg on the hub's chain that owes receives what its `owed()` says, by a counted transfer, up to
    /// the free USDC.
    function test_unwindRoutesToALocalDebtor() public {
        _fundHub(100e6);
        leg0.setStatus(false, false, 40e6);
        _stop();
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 40e6);
        assertEq(_sentTo(2), 40e6);
        assertEq(_ownerBalance(), 60e6);
        // more owed than the hub holds: all of it
        leg0.setStatus(false, false, 1_000e6);
        _fundless(30e6);
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 70e6);
        assertEq(_ownerBalance(), 60e6);
    }

    /// A leg on the hub's chain whose debt the hub's money reached but which has not repaid it yet is not
    /// sent the money again: its `owed()` is net of what it holds.
    function test_aLandedDebtNotYetRepaidIsNotRoutedAgain() public {
        _fundHub(100e6);
        leg0.setStatus(false, false, 40e6);
        _stop();
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 40e6);
        _fundless(50e6);
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 40e6, "not again");
        assertEq(_sentTo(2), 40e6);
        assertEq(_ownerBalance(), 110e6);
    }

    /// A leg on the hub's chain that cannot be read nor stopped is logged; the step goes on.
    /// A leg beside the hub that refuses its stop never holds back the hub's own: the hub stops and tells
    /// the legs on other chains, the refusal is logged, and the unwind's step stops that leg later.
    function test_aLegBesideTheHubRefusingItsStopIsLoggedAndTheHubStops() public {
        _fundHub(100e6);
        vm.mockCallRevert(address(leg0), abi.encodeWithSelector(ILeg.stopFromHub.selector), "refused");
        vm.recordLogs();
        _stop();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, HubUnwind.UnwindStopFailed.selector), 1);
        assertEq(_count(logs, HubUnwind.StopTold.selector), 2, "both legs on other chains told");
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        assertFalse(_revoked(address(leg0)), "the refusal logged");
        vm.clearMockedCalls();
        _step();
        assertTrue(_revoked(address(leg0)), "stopped by the step");
    }

    function test_aRefusedStopOfALocalLegIsLoggedAndTheStepGoesOn() public {
        _fundHub(100e6);
        _stop();
        leg0.setStatusMode(1);
        vm.mockCallRevert(address(leg0), abi.encodeWithSelector(ILeg.stopFromHub.selector), "refused");
        vm.recordLogs();
        _step();
        assertEq(_count(vm.getRecordedLogs(), HubUnwind.UnwindStopFailed.selector), 1);
        assertEq(_ownerBalance(), 100e6, "the rest went home");
    }

    /// A route that fails (USDC refuses the leg) is logged and rolls back alone; the debt's cash stays.
    function test_aFailingRouteIsLoggedAndTheRestGoesHome() public {
        _fundHub(100e6);
        leg0.setStatus(false, false, 40e6);
        _stop();
        usdc().setFrozen(address(leg0), true);
        vm.recordLogs();
        _step();
        assertEq(_count(vm.getRecordedLogs(), HubUnwind.UnwindRouteFailed.selector), 1);
        assertEq(_ownerBalance(), 60e6, "the settlement ran, the debt's $40 kept");
        assertEq(_sentTo(2), 0, "the failed route rolled back");
    }

    /// A settlement USDC refuses (the owner's account frozen) is logged, and nothing of it is kept.
    function test_aFailingSettlementIsLoggedAndChangesNothing() public {
        _fundHub(100e6);
        _stop();
        usdc().setFrozen(OWNER, true);
        vm.recordLogs();
        _step();
        assertEq(_count(vm.getRecordedLogs(), HubUnwind.UnwindSettleFailed.selector), 1);
        assertEq(usdc().balanceOf(address(hub)), 100e6);
        assertEq(_mark(), 100e6);
        (uint256 paid,,,,,) = unwind.unwindState();
        assertEq(paid, 0);
        usdc().setFrozen(OWNER, false);
        _step();
        assertEq(_ownerBalance(), 100e6);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic) ++n;
        }
    }

    /// The steps are anyone's, only while unwinding; a route and the settlement are the hub's own calls.
    function test_theStepsAreAnyonesWhileUnwindingOnly() public {
        _fundHub(10e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.unwindStep();
        _stop();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.unwindRoute(0);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.unwindSettle();
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwindModule.unwindStep();
        _step();
        assertEq(_ownerBalance(), 10e6);
    }

    /// A step short of the gas a route or the settlement is admitted with reverts whole.
    function test_aStepShortOfGasReverts() public {
        _fundHub(10e6);
        _stop();
        vm.prank(STRANGER);
        (bool ok,) = address(hub).call{gas: 500_000}(abi.encodeCall(IHubUnwind.unwindStep, ()));
        assertFalse(ok);
        assertEq(_ownerBalance(), 0);
    }

    /// A leg on the hub's chain that is neither unwinding nor revoked is stopped by the step (an allow
    /// during the unwind lifts only `revoked`, and the leg's unwind then cleared by itself).
    function test_theStepStopsALocalLegNotUnwinding() public {
        _fundHub(10e6);
        _stop();
        _allowHere(address(hub));
        leg0.setUnwinding(false);
        assertFalse(_unwinding(address(leg0)));
        assertFalse(_revoked(address(leg0)));
        _step();
        assertTrue(_unwinding(address(leg0)));
        assertTrue(_revoked(address(leg0)));
    }

    /// A leg on the hub's chain stopped at the hub's run whose own unwind has ended is left as it is: a
    /// stop would only start its unwind again, and the next run's key would find it unwinding.
    function test_theStepLeavesALegWhoseUnwindEnded() public {
        _fundHub(10e6);
        _stop();
        leg0.setUnwinding(false);
        assertTrue(_revoked(address(leg0)));
        (,,,,,, uint64 queueBefore) = leg0.control();
        _step();
        assertFalse(_unwinding(address(leg0)), "not stopped again");
        (,,,,,, uint64 queueAfter) = leg0.control();
        assertEq(queueAfter, queueBefore, "no stop applied");
    }

    /// A leg on the hub's chain the step skipped (stopped at the hub's run, its own unwind ended) that then
    /// receives a stranger's USDC keeps it as its cash; sent home, it keeps the strategy unsettled until
    /// it is paid out.
    function test_aSkippedLegThatReceivesUsdcKeepsTheHubUnsettledUntilItGoesHome() public {
        _fundHub(10e6);
        _stop();
        leg0.setUnwinding(false);
        _step();
        _relayMessages();
        on(Domains.ETHEREUM);
        _donate(address(leg0), Domains.ETHEREUM, 5e6, 91);
        assertEq(usdc().balanceOf(address(leg0)), 5e6, "the leg's cash");
        leg0.sendToHub(5e6);
        assertFalse(hub.settled(), "at the hub, not yet home");
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_ownerBalance(), 15e6 - 0.75e6, "home, the $5 profit charged 15 %");
        assertTrue(hub.settled());
    }

    // ── the settlement and its fee ───────────────────────────────────────────────────────────────────

    /// $1,200 back over a mark of $1,000 at 15 %: the owner $1,170, DLTX's fee address $30, nobody else.
    function test_unwindPaysOnlyTheOwnerWithTheFee() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        leg0.setStatus(false, false, 0); // still selling: the unwind goes on
        _stop();
        _legBack(1_200e6);
        _step();
        assertEq(_ownerBalance(), 1_170e6);
        assertEq(_paid(), 30e6);
        assertEq(_exitFeePaid(), 30e6);
        assertEq(usdc().balanceOf(address(hub)), 0);
        assertEq(usdc().balanceOf(address(leg0)), 0);
        assertEq(usdc().balanceOf(STRANGER), 0, "the step's caller gets nothing");
        assertEq(_mark(), 0);
        // what arrives later in the unwind is profit too, at the same rate
        _legBack(100e6);
        _step();
        assertEq(_paid(), 45e6);
        assertEq(_ownerBalance(), 1_255e6);
    }

    /// The unwind's end leaves the mark and the owner where a payout of the same cash leaves them: with a
    /// profit (the fee charged, the mark at 0) and with a loss (no fee, the loss carried in the mark).
    function test_unwindMarkMatchesAFullPayout() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        _legBack(1_030e6);
        _warp(7 days);
        uint256 snap = vm.snapshotState();
        _stop();
        _step();
        int256 markA = _mark();
        uint256 paidA = _ownerBalance();
        uint256 feeA = _paid();
        vm.revertToState(snap);
        _instant();
        _payout(1_030e6); // the same gross: the fee on its part above the mark
        assertEq(_mark(), markA, "the mark");
        assertEq(_ownerBalance(), paidA, "the owner");
        assertEq(_paid(), feeA, "the fee");
        assertEq(markA, 0);
        assertEq(feeA, 4_500_000);
    }

    function test_aLosingUnwindCarriesTheLossInTheMarkAsAPayoutDoes() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        usdc().burn(address(leg0), 200e6); // the loss
        _legBack(800e6);
        _warp(7 days);
        uint256 snap = vm.snapshotState();
        _stop();
        _step();
        int256 markA = _mark();
        uint256 paidA = _ownerBalance();
        vm.revertToState(snap);
        _instant();
        _payout(800e6);
        assertEq(_mark(), markA);
        assertEq(_ownerBalance(), paidA);
        assertEq(markA, 200e6);
        assertEq(_paid(), 0);
    }

    /// A performance rate raise waiting when the unwind begins is discarded; a raise during it is
    /// refused; a cut applies to the cash not yet handled. $10,000; +$2,000 at 15 % = $300; cut to 10 %,
    /// +$1,000 = $100.
    function test_aPendingRaiseIsDiscardedWhenTheUnwindBegins() public {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        leg0.setStatus(false, false, 0);
        _setRate(5_000);
        assertEq(_pending(), 5_000);
        _stop();
        assertEq(_pending(), 0, "discarded at the entry");
        assertEq(_rate(), 1_500);
        vm.prank(ADMIN);
        vm.expectRevert(HubState.BadRate.selector);
        fee.setFeeRate(1_501);
        _legBack(12_000e6);
        _step();
        assertEq(_paid(), 300e6);
        _setRate(1_000);
        _legBack(1_000e6);
        _step();
        assertEq(_paid(), 400e6);
        assertEq(_ownerBalance(), 13_000e6 - 400e6);
    }

    /// Each unwind starts its own fee from 0 and from the mark it finds: a reused strategy's second
    /// unwind charges nothing for the first one's profit.
    function test_eachUnwindStartsItsFeeAgain() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        _stop();
        _legBack(1_200e6);
        _step();
        assertFalse(_unwinding(address(hub)), "settled");
        assertEq(_paid(), 30e6);
        _allowHere(address(hub));
        _allowRemoteLegs();
        _fundHub(1_000e6);
        (uint64 e,,) = hub.runState();
        assertEq(e, 3);
        _send(2, 1_000e6);
        _stop();
        (uint256 paid, uint256 feePaid,,,,) = unwind.unwindState();
        assertEq(paid, 0);
        assertEq(feePaid, 0);
        _legBack(1_100e6);
        _step();
        assertEq(_paid(), 45e6, "15 % of the second unwind's $100 only");
    }

    /// No fee address: the unwind's fee is forgiven, the owner keeps it; a frozen one sets it aside.
    function test_theUnwindsFeeForgivenWithoutAFeeAddressSetAsideWhenFrozen() public {
        reg.setFeeAddress(address(0));
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        leg0.setStatus(false, false, 0);
        _stop();
        _legBack(1_200e6);
        _step();
        assertEq(_ownerBalance(), 1_200e6);
        (,, uint256 forgiven,,,) = unwind.unwindState();
        assertEq(forgiven, 30e6);
        reg.setFeeAddress(FEES);
        usdc().setFrozen(FEES, true);
        _legBack(100e6);
        _step();
        assertEq(_feeOwed(), 15e6, "set aside");
        assertEq(_ownerBalance(), 1_285e6);
        assertEq(usdc().balanceOf(address(hub)), 15e6);
    }

    // ── the end ──────────────────────────────────────────────────────────────────────────────────────

    /// The unwind clears itself once settled, and the run ends with it; the stop stays until the owner
    /// allows again, and the strategy runs again from empty.
    function test_unwindingClearsItselfAtSettlement() public {
        _fundHub(100e6);
        _send(1, 60e6);
        _mintAt(address(leg19));
        _stop();
        _relayMessages();
        _step();
        assertEq(_ownerBalance(), 40e6);
        assertTrue(_unwinding(address(hub)), "money at a leg");
        on(Domains.HYPEREVM);
        leg19.sendToHub(60e6);
        on(Domains.ETHEREUM);
        _mintAt(address(hub));
        _report(leg19);
        vm.expectEmit(address(hub));
        emit MemberState.Unwound(2);
        vm.expectEmit(address(hub));
        emit HubState.RunEnded(2);
        _step();
        assertEq(_ownerBalance(), 100e6);
        assertFalse(_unwinding(address(hub)));
        (,, bool active) = hub.runState();
        assertFalse(active);
        assertTrue(_revoked(address(hub)));
        assertTrue(hub.settled());
        _allowHere(address(hub));
        _fundHub(10e6);
        (uint64 e,, bool again) = hub.runState();
        assertEq(e, 3);
        assertTrue(again);
    }

    /// A leg's report may be the one that settles: the hub ends the unwind as it stores it. The $60 leg19
    /// sends home is paid once it lands; the unwind waits for the report that counts it as sent and says
    /// leg19 is settled, which ends it.
    function test_aReportEndsTheUnwind() public {
        _fundHub(100e6);
        _send(1, 60e6);
        _mintAt(address(leg19));
        leg19.setStatus(false, false, 0);
        _stop();
        _relayMessages();
        _step();
        on(Domains.HYPEREVM);
        leg19.sendToHub(60e6);
        on(Domains.ETHEREUM);
        _mintAt(address(hub));
        _step(); // pays the $60
        assertEq(usdc().balanceOf(address(hub)), 0);
        assertEq(_ownerBalance(), 100e6);
        assertTrue(_unwinding(address(hub)), "no report counts it as sent yet");
        _report(leg19);
        assertTrue(_unwinding(address(hub)), "leg19 still says it is not settled");
        leg19.setStatus(true, false, 0);
        _report(leg19);
        assertFalse(_unwinding(address(hub)), "ended by the report");
    }

    // ── late arrivals ────────────────────────────────────────────────────────────────────────────────

    /// After the run ended, money a leg sends home goes to the owner by anyone's `payHome` as a payout: on
    /// a mark of 0 it is profit, its 15 % fee taken. Money to the hub is capital, home fee-free. Refused
    /// while a run is active or unwinding.
    function test_lateArrivalsGoHomeAsAPayout() public {
        vm.prank(STRANGER);
        unwind.payHome(); // nothing: nothing happens
        _fundHub(100e6);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.payHome();
        _stop();
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.payHome();
        _step();
        assertFalse(_unwinding(address(hub)));
        assertEq(_ownerBalance(), 100e6);
        int256 mark = _mark();
        // a late $5 from leg0 (a counted move: not capital)
        _legBack(5e6);
        vm.expectEmit(address(hub));
        emit HubUnwind.PaidHome(5e6);
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_ownerBalance(), 105e6 - 0.75e6);
        assertEq(_paid(), 0.75e6, "the late $5 is profit");
        assertEq(_mark(), mark, "never below 0 (it was 0)");
        // outside money is the owner's capital: home, the mark unchanged
        usdc().mint(address(hub), 3e6);
        unwind.payHome();
        assertEq(_ownerBalance(), 108e6 - 0.75e6, "capital: fee-free");
        assertEq(_mark(), 0);
    }

    // ── the spendable cash ───────────────────────────────────────────────────────────────────────────

    /// The hub's implementation replaced by the same code with `_free()` exposed.
    function _probeFree() internal {
        HubFreeProbe probe = new HubFreeProbe(
            USDC_ETHEREUM, [address(feeModule), address(unwindModule), address(ownerModule), address(valueModule)], [address(feeModule).codehash, address(unwindModule).codehash, address(ownerModule).codehash, address(valueModule).codehash]
        );
        vm.etch(address(hubImpl), address(probe).code);
    }

    /// `free()` is `_free()` exactly, and `want`.
    function _freeIs(uint256 want) internal view {
        assertEq(hub.free(), HubFreeProbe(address(hub)).freeInternal(), "free() is _free()");
        assertEq(hub.free(), want);
    }

    /// `free()` is `_free()` across funding, a send, a remote leg's cash sent home, and the unwind's payout
    /// home: the cash every spend is held to.
    function test_freeIsTheHubsSpendableCash() public {
        _probeFree();
        _freeIs(0);
        _fundHub(100e6);
        _freeIs(100e6);
        _send(1, 40e6);
        _freeIs(60e6);
        // a stranger's $30 at leg19, sent home: spendable once it lands, before any report
        _donate(address(leg19), Domains.HYPEREVM, 30e6, 611);
        on(Domains.HYPEREVM);
        leg19.sendToHub(30e6);
        _mintAt(address(hub));
        assertEq(usdc().balanceOf(address(hub)), 90e6);
        _freeIs(90e6);
        // the unwind pays the free cash home
        _stop();
        _step();
        assertEq(_ownerBalance(), 90e6 - _paid());
        _freeIs(0);
    }

    // ── a leg's cash at the exit ─────────────────────────────────────────────────────────────────────

    /// Leg19's own $20 gain comes home during the unwind: a step right after its mint pays it with the
    /// fee (15 % of $20), no report needed; the fee counts the unwind's cash cumulatively, so no order of
    /// steps can step around it.
    function test_aLegsCashHomeIsSettledAtOnceWithTheExitFee() public {
        _fundHub(100e6);
        _send(1, 100e6);
        _mintAt(address(leg19));
        _report(leg19);
        MockERC20(USDC_HYPEREVM).mint(address(leg19), 20e6);
        _stop();
        _relayMessages();
        on(Domains.HYPEREVM);
        leg19.sendToHub(120e6);
        on(Domains.ETHEREUM);
        _mintAt(address(hub));
        _step();
        assertEq(_ownerBalance(), 117e6);
        assertEq(_paid(), 3e6, "the exit fee on the gain");
        _report(leg19);
        assertFalse(_unwinding(address(hub)), "the report that counts the send ends it");
        assertEq(_paid(), 3e6, "charged once");
    }

    /// A stranger's $100 at leg19, sent home by the leg: the strategy's cash, profit at the exit.
    function test_aStrangersMoneyAtALegIsProfitAtTheExit() public {
        _fundHub(100e6);
        _donate(address(leg19), Domains.HYPEREVM, 100e6, 601);
        on(Domains.HYPEREVM);
        leg19.sendToHub(100e6);
        _mintAt(address(hub));
        _stop();
        _step();
        assertEq(_paid(), 15e6, "15 % of the $100");
        assertEq(_ownerBalance(), 185e6);
    }
}

