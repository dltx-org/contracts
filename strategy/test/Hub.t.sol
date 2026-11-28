// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {decodedReport} from "./fixtures/ReportDecoding.sol";
import {Domains} from "./Helpers.sol";
import {HubWorld, IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {Hub} from "../src/Hub.sol";
import {HubReportStore, HubState} from "../src/HubState.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {IHubFee, IHubUnwind} from "../src/interfaces/IHub.sol";
import {LegReport, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Assets, Holding, MemberTypes, StopBy} from "../src/Types.sol";

/*
 * The hub on Ethereum, with legs on Arbitrum, HyperEVM and its own chain: the owner's seam, adding
 * capital and runs from empty, the execution key's send, reports and stops from legs, and the settlement
 * predicate. Its creation's checks are `HubCreation.t.sol`'s.
 */
/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCool {
    function cool(address target) external;
}

contract HubTest is HubWorld {

    // ── the owner ────────────────────────────────────────────────────────────────────────────────────

    /// Every owner function refuses anyone but the owner: a stranger and a group key alike.
    function test_onlyTheOwnerDrivesTheHub() public {
        IHubOwner h = IHubOwner(address(hub));
        address[2] memory callers = [STRANGER, GROUP_KEY(3)];
        for (uint256 i; i < 2; ++i) {
            address who = callers[i];
            usdc().mint(who, 1e6);
            vm.prank(who);
            usdc().approve(address(hub), 1e6);
            vm.prank(who);
            vm.expectRevert(MemberState.NotOwner.selector);
            h.addCapital(1e6, 3);
            vm.prank(who);
            vm.expectRevert(MemberState.NotOwner.selector);
            _ownerStop(address(hub));
            vm.prank(who);
            vm.expectRevert(MemberState.NotOwner.selector);
            h.allow(1, 0);
        }
        (uint64 e,, bool active) = hub.runState();
        assertEq(e, 1, "the creation's run, closed");
        assertFalse(active);
        assertEq(usdc().balanceOf(address(hub)), 0);
    }

    /// The hub answers every function the owner calls through its own code and its modules' (it declares
    /// no interface): each one called on a real hub as the owner calls it.
    function test_theSeamOnARealHub() public {
        IHubOwner h = IHubOwner(address(hub));
        address[] memory all = h.members();
        assertEq(all.length, 4);
        assertTrue(h.settled());
        usdc().mint(OWNER, 100e6);
        vm.prank(OWNER);
        usdc().approve(address(hub), 100e6);
        vm.prank(OWNER);
        h.addCapital(100e6, 3);
        assertEq(usdc().balanceOf(address(hub)), 100e6);
        assertFalse(h.settled());
        vm.prank(OWNER);
        _ownerStop(address(hub));
        assertTrue(_unwinding(address(hub)));
        (uint64 e,,,,,, uint64 stops) = hub.control();
        vm.prank(OWNER);
        h.allow(e, stops);
        assertFalse(_revoked(address(hub)));
    }

    function test_fundPullsExactlyAndRaisesTheMarkWithoutFee() public {
        _fund(1_000e6, 3);
        assertEq(usdc().balanceOf(address(hub)), 1_000e6);
        assertEq(usdc().balanceOf(OWNER), 0);
        assertEq(usdc().allowance(OWNER, address(hub)), 0);
        assertEq(_mark(), 1_000e6);
        assertEq(_booked(), 1_000e6);
        assertEq(_feeOwed(), 0);
        // money that reached the hub outside its moves is capital too, at the next addition of capital
        usdc().mint(address(hub), 5e6);
        _approveFund(10e6);
        vm.expectEmit(address(hub));
        emit HubState.CapitalIn(5e6);
        vm.expectEmit(address(hub));
        emit HubState.CapitalAdded(10e6, 3, 2);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, 3);
        assertEq(_mark(), 1_015e6);
        assertEq(_booked(), 1_015e6);
    }

    /// A first addition starts a run and tells no leg, by call or by message: each leg records the
    /// owner's signed run, relayed once the run started.
    function test_aFirstAddCapitalStartsARunAndTellsNoLeg() public {
        _approveFund(100e6);
        uint256 sent = MockTransmitter(TRANSMITTER).sentCount();
        vm.expectEmit(address(hub));
        emit HubState.RunStarted(2, 3);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(100e6, 3);
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(2), uint64(3), true));
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent, "no message");
        assertEq(_epoch(address(leg0)), 1, "the leg on the hub's chain not told either");
        assertEq(_epoch(address(leg3)), 1);
        _relayRun(address(hub));
        assertEq(abi.encode(_epoch(address(leg0)), _group(address(leg0))), abi.encode(uint64(2), uint64(3)));
        assertEq(abi.encode(_epoch(address(leg3)), _group(address(leg3))), abi.encode(uint64(2), uint64(3)));
        assertEq(abi.encode(_epoch(address(leg19)), _group(address(leg19))), abi.encode(uint64(2), uint64(3)));
    }

    function test_addingMoneyKeepsTheGroupAndRefusesAnother() public {
        _fund(100e6, 3);
        usdc().mint(OWNER, 1e6);
        vm.prank(OWNER);
        usdc().approve(address(hub), 1e6);
        vm.prank(OWNER);
        vm.expectRevert(HubState.WrongGroup.selector);
        IHubOwner(address(hub)).addCapital(1e6, 4);
        uint256 sent = MockTransmitter(TRANSMITTER).sentCount();
        _fund(1e6, 3);
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(e, 2, "the same run");
        assertEq(g, 3);
        assertTrue(active);
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent, "no leg told again");
        assertEq(_mark(), 101e6);
    }

    /// A run starts with Circle blocked and with a leg exposed: the hub needs neither, and an exposed
    /// leg refuses only the owner's run, staying on its own until it is flat.
    function test_aRunStartsWhateverCircleAndTheLegsSay() public {
        blockCircle(true);
        leg0.setExposure(1);
        _approveFund(100e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(100e6, 3);
        (uint64 e,,) = hub.runState();
        assertEq(e, 2);
        OwnerMessages.Run memory r = _runOf(address(hub), 2, 3);
        bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        LegOwner(address(leg0)).recordRun(r, bytes32(0), sig);
        leg0.setExposure(0);
        _relayRun(address(hub));
        assertEq(_epoch(address(leg0)), 2);
        assertEq(_epoch(address(leg3)), 2);
        assertEq(_group(address(leg19)), 3);
    }

    function test_fundRefusedWhileUnwindingOrRevoked() public {
        vm.prank(OWNER);
        _ownerStop(address(hub));
        usdc().mint(OWNER, 10e6);
        vm.startPrank(OWNER);
        usdc().approve(address(hub), 10e6);
        vm.expectRevert(MemberState.Unwinding.selector);
        IHubOwner(address(hub)).addCapital(1e6, 3);
        vm.stopPrank();
        // the unwind clears itself once settled; the stop stays until the owner allows
        IHubUnwind(address(hub)).finishIfSettled();
        assertFalse(_unwinding(address(hub)));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.Revoked.selector);
        IHubOwner(address(hub)).addCapital(1e6, 3);
        _allowHere(address(hub));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.ZeroAmount.selector);
        IHubOwner(address(hub)).addCapital(0, 3);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(1e6, 15);
        (uint64 e, uint64 g,) = hub.runState();
        assertEq(e, 2);
        assertEq(g, 15);
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// The run's key sends what the hub holds free, never the fees set aside nor before a run; a send
    /// is counted for the pair and leaves the booked balance.
    function test_sendNeverSpendsWhatIsSetAside() public {
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.NoRun.selector);
        hub.send(0, 1e6, false, 0);
        _fund(100e6, 3);
        vm.prank(GROUP_KEY(4));
        vm.expectRevert(MemberState.NotExecution.selector);
        hub.send(0, 1e6, false, 0);
        _setFeeOwed(30e6);
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(HubState.NeedUsdc.selector);
        hub.send(0, 71e6, false, 0);
        _send(0, 70e6);
        (uint256[4] memory sent,,) = hub.counters();
        assertEq(sent[0], 70e6);
        assertEq(_booked(), 30e6);
        _setFeeOwed(0);
        _send(2, 0.01e6);
        assertEq(_booked(), 29.99e6);
        assertEq(leg0.booked(), 0);
        assertEq(usdc().balanceOf(address(leg0)), 0.01e6);
    }

    /// A leg on another chain receives no money from the hub before its READY arrived there.
    function test_aRemoteLegGetsNoMoneyBeforeItsReady() public {
        Part[] memory parts = new Part[](2);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), hubParams());
        parts[1] = part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, address(impl3), "");
        Hub lone = Hub(_createHome(_list(parts, profile(ETH_MAX_AGE), "lone", RELEASE)));
        assertFalse(lone.ready(0));
        usdc().mint(OWNER, 10e6);
        vm.prank(OWNER);
        usdc().approve(address(lone), 10e6);
        vm.prank(OWNER);
        IHubOwner(address(lone)).addCapital(10e6, 3);
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.NotReady.selector);
        lone.send(0, 10e6, false, 0);
        assertEq(usdc().balanceOf(address(lone)), 10e6);
    }

    /// The unwind module's entry for a leg's stop is reached only by the hub's own checks, never through
    /// its fallback.
    function test_aLegsStopEntersTheUnwindOnlyThroughTheHub() public {
        _fund(10e6, 3);
        vm.prank(address(leg0));
        vm.expectRevert(MemberState.Unsupported.selector);
        IHubUnwind(address(hub)).memberStopped(2);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwindModule.memberStopped(2);
        assertFalse(_unwinding(address(hub)));
    }

    /// The fees set aside go only to the fee address the registry names, when there is one.
    function test_claimFeePaysOnlyTheFeeAddress() public {
        _fund(10e6, 3);
        _setFeeOwed(2e6);
        IHubFee(address(hub)).claimFee();
        assertEq(_feeOwed(), 2e6, "no fee address: kept");
        reg.setFeeAddress(FEES);
        vm.prank(STRANGER);
        IHubFee(address(hub)).claimFee();
        assertEq(usdc().balanceOf(FEES), 2e6);
        assertEq(_feeOwed(), 0);
        assertEq(_booked(), 8e6);
    }

    // ── settlement ───────────────────────────────────────────────────────────────────────────────────

    function test_moneyBetweenLegsIsNeverSettled() public {
        _fund(60e6, 3);
        _relayMessages();
        _send(0, 60e6);
        _mintAt(address(leg3));
        on(Domains.ARBITRUM);
        vm.prank(GROUP_KEY(3));
        leg3.send(1, 60e6, false, 0); // leg 3 sends it all to leg 19
        // leg 3 is empty; leg 19's report predates the mint
        _report(leg3);
        _report(leg19);
        assertFalse(hub.settled(), "in flight between two legs");
        _mintAt(address(leg19));
        assertFalse(hub.settled(), "a report older than the mint");
        _report(leg19);
        assertTrue(hub.settled());
    }

    function test_aLegThatNeverReportedIsEmptyOnlyIfNothingWasSent() public {
        assertTrue(hub.settled(), "nothing anywhere");
        _fund(10e6, 3);
        assertFalse(hub.settled(), "the hub holds it");
        _relayMessages();
        _send(0, 10e6);
        assertFalse(hub.settled(), "sent to a leg that never reported");
        _mintAt(address(leg3));
        assertFalse(hub.settled(), "arrived, not yet reported");
        _report(leg3);
        assertTrue(hub.settled());
        // the leg's own status counts once known
        leg3.setStatus(false, false, 0);
        _report(leg3);
        assertFalse(hub.settled());
    }

    /// A leg on the hub's chain is read now: a status that fails or a leg not settled reads unsettled.
    function test_anUnreadableSameChainLegIsUnsettled() public {
        assertTrue(hub.settled());
        leg0.setStatusMode(1);
        assertFalse(hub.settled());
        leg0.setStatusMode(0);
        leg0.setStatus(false, false, 0);
        assertFalse(hub.settled());
        leg0.setStatus(true, false, 0);
        assertTrue(hub.settled());
    }

    /// A leg on the hub's chain whose status burns all the gas it is given, or answers too few words,
    /// reads unsettled: `settled()` answers false and never reverts, also with exactly the gas the
    /// owner's account gives it.
    function test_aStatusThatBurnsItsGasOrAnswersShortIsUnsettled() public {
        assertTrue(hub.settled());
        for (uint8 mode = 2; mode <= 3; ++mode) {
            leg0.setStatusMode(mode);
            uint256 g = gasleft();
            assertFalse(hub.settled());
            // the leg's read is capped: it never spends the gas the owner's account gives
            assertLt(g - gasleft(), 250_000);
            (bool ok, bytes memory out) = address(hub).staticcall{gas: 500_000}(abi.encodeCall(Hub.settled, ()));
            assertTrue(ok, "never reverts");
            assertFalse(abi.decode(out, (bool)));
        }
        leg0.setStatusMode(0);
        assertTrue(hub.settled());
    }

    /// A stranger's mint at a leg on another chain is the leg's cash: it stays there, and once the leg
    /// sends it home it is a counted move, in flight until it lands.
    function test_aStrangersMintAtARemoteLegIsItsCashAndGoesHomeCounted() public {
        on(Domains.HYPEREVM);
        address me = address(leg19);
        bytes memory m = abi.encodePacked(
            abi.encodePacked(
                uint32(1), uint32(3), uint32(19), bytes32(uint256(88)), _b(MESSENGER), _b(MESSENGER), _b(me), uint32(1000), uint32(1000)
            ),
            abi.encodePacked(uint32(1), _b(USDC_ARBITRUM), _b(me), uint256(0.01e6), _b(STRANGER), uint256(0), uint256(0), uint256(0))
        );
        leg19.receiveMint(m, "");
        (uint256[4] memory sent,,) = leg19.counters();
        assertEq(sent[0], 0, "kept: the leg's cash");
        assertEq(MockERC20(USDC_HYPEREVM).balanceOf(me), 0.01e6);
        leg19.sendToHub(0.01e6);
        _report(leg19);
        assertFalse(hub.settled(), "in flight to the hub");
        _mintAt(address(hub));
        (, uint256[4] memory received,) = hub.counters();
        assertEq(received[1], 0.01e6);
        assertEq(_booked(), 0.01e6);
        assertTrue(hub.settled(), "landed: dust in the hub");
    }

    /// A leg reporting residue that cannot be sold is settled, and the hub's predicate says so.
    function test_quarantinedResidueIsSettled() public {
        leg19.setStatus(true, true, 0);
        _report(leg19);
        assertTrue(hub.settled());
    }

    /// `settled()` within the gas the owner's account gives it, with two reports from other chains (each
    /// at the most holdings a report may carry) and a leg on the hub's chain, every state cold.
    function test_settledFitsHubGas() public {
        _fund(60e6, 3);
        _relayMessages();
        _send(0, 30e6);
        _send(1, 30e6);
        _mintAt(address(leg3));
        _mintAt(address(leg19));
        leg3.setExtraHoldings(15);
        leg19.setExtraHoldings(15);
        _report(leg3);
        _report(leg19);
        assertEq(hub.reportOf(0).seq, 1);
        assertEq(hub.reportOf(1).seq, 1);
        _coolAll();
        uint256 g = gasleft();
        bool done = hub.settled();
        uint256 used = g - gasleft();
        assertTrue(done, "the full predicate ran");
        assertLt(used, 500_000);
        emit log_named_uint("settled() gas, two remote reports and one same-chain leg", used);
        // and exactly as the owner's account reads it
        _coolAll();
        (bool ok, bytes memory out) = address(hub).staticcall{gas: 500_000}(abi.encodeCall(Hub.settled, ()));
        assertTrue(ok);
        assertTrue(abi.decode(out, (bool)));
    }

    function test_endRunClosesASettledRunOnly() public {
        _fund(60e6, 3);
        _relayMessages();
        vm.recordLogs();
        hub.endRun();
        assertEq(vm.getRecordedLogs().length, 0, "running with money: nothing");
        (,, bool active) = hub.runState();
        assertTrue(active);
        _send(0, 60e6);
        _mintAt(address(leg3));
        _report(leg3);
        vm.expectEmit(address(hub));
        emit HubState.RunEnded(2);
        vm.prank(STRANGER);
        hub.endRun();
        (uint64 e,, bool stillActive) = hub.runState();
        assertEq(e, 2);
        assertFalse(stillActive);
        vm.recordLogs();
        hub.endRun();
        assertEq(vm.getRecordedLogs().length, 0, "no run active: nothing");
    }

    function test_aNewRunAfterEmptyMayTakeAnotherGroup() public {
        _fund(10e6, 3);
        _relayMessages();
        _send(0, 10e6);
        _mintAt(address(leg3));
        _report(leg3);
        assertTrue(hub.settled());
        _approveFund(10e6);
        vm.expectEmit(address(hub));
        emit HubState.RunEnded(2);
        vm.expectEmit(address(hub));
        emit HubState.RunStarted(3, 5);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, 5);
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(e, 3);
        assertEq(g, 5);
        assertTrue(active);
        _relayRun(address(hub));
        assertEq(_epoch(address(leg3)), 3);
        assertEq(_group(address(leg3)), 5);
        assertEq(_group(address(leg0)), 5);
        // the old group's key no longer acts; the new one does
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.NotExecution.selector);
        hub.send(0, 1e6, false, 0);
        usdc().mint(OWNER, 1e6);
        vm.prank(OWNER);
        usdc().approve(address(hub), 1e6);
        vm.prank(OWNER);
        vm.expectRevert(HubState.WrongGroup.selector);
        IHubOwner(address(hub)).addCapital(1e6, 3);
    }

    // ── outside money is capital ─────────────────────────────────────────────────────────────────────

    /// A stranger's mint of `amount` at `member` on chain `d`: money from outside the strategy.
    function _donate(address member, uint32 d, uint256 amount, uint256 nonce) internal {
        uint32 back = domain;
        on(d);
        bytes memory m = abi.encodePacked(
            abi.encodePacked(
                uint32(1), uint32(3), d, bytes32(nonce), _b(MESSENGER), _b(MESSENGER), _b(member), uint32(1000), uint32(1000)
            ),
            abi.encodePacked(uint32(1), _b(USDC_ARBITRUM), _b(member), amount, _b(STRANGER), uint256(0), uint256(0), uint256(0))
        );
        if (member == address(hub)) IHubUnwind(address(hub)).receiveMint(m, "");
        else WorldLeg(member).receiveMint(m, "");
        on(back);
    }

    /// Every USDC of the strategy, on every chain (no leg holds anything else here).
    function _value() internal view returns (int256) {
        return int256(
            usdc().balanceOf(address(hub)) + usdc().balanceOf(address(leg0))
                + MockERC20(USDC_ARBITRUM).balanceOf(address(leg3)) + MockERC20(USDC_HYPEREVM).balanceOf(address(leg19))
        );
    }

    /// Money from a stranger at a leg on another chain is the strategy's cash, never capital: the mark
    /// stays, the value counts it, by the leg's report and once it is home alike.
    function test_aDonationToARemoteLegIsTheStrategysCash() public {
        _fund(100e6, 3);
        assertEq(_value() - _mark(), 0);
        _donate(address(leg19), Domains.HYPEREVM, 5e6, 501);
        _report(leg19);
        assertEq(_mark(), 100e6, "never capital");
        assertEq(_value() - _mark(), 5e6, "the strategy's cash above the mark");
        on(Domains.HYPEREVM);
        leg19.sendToHub(5e6);
        _mintAt(address(hub));
        _fund(1e6, 3);
        assertEq(_mark(), 101e6, "home: still never capital");
        assertEq(_value() - _mark(), 5e6);
    }

    /// The same for a leg on the hub's chain: the money stays at the leg, its cash.
    function test_aDonationToASameChainLegIsTheStrategysCash() public {
        _fund(100e6, 3);
        _donate(address(leg0), Domains.ETHEREUM, 5e6, 502);
        assertEq(usdc().balanceOf(address(leg0)), 5e6, "kept at the leg");
        _report(leg0);
        _fund(1e6, 3);
        assertEq(_mark(), 101e6);
        assertEq(_value() - _mark(), 5e6);
    }

    /// And straight to the hub: unexplained USDC is capital at the next sync.
    function test_aDonationToTheHubIsNeverProfit() public {
        _fund(100e6, 3);
        _donate(address(hub), Domains.ETHEREUM, 5e6, 503);
        _fund(1e6, 3);
        assertEq(_mark(), 106e6);
        assertEq(_value() - _mark(), 0);
    }

    // ── owner actions and execution ──────────────────────────────────────────────────────────────────

    /// The hub's Allow lifts the hub's stop only, never its unwind; the leg beside it takes its own.
    function test_allowNeverClearsUnwinding() public {
        _fund(10e6, 3);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(leg0)));
        vm.expectEmit(address(hub));
        emit MemberState.ExecutionAllowed(2);
        _allowByCall(address(hub));
        assertFalse(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertTrue(_revoked(address(leg0)), "the hub's Allow reaches no leg");
        _allowByCall(address(leg0));
        assertFalse(_revoked(address(leg0)), "the leg's own Allow");
        assertTrue(_unwinding(address(leg0)));
        // the key still cannot act while unwinding
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.Unwinding.selector);
        hub.send(0, 1e6, false, 0);
    }

    function test_membersListsTheHubFirstAndNeverZero() public view {
        address[] memory all = hub.members();
        assertEq(all.length, 4);
        assertEq(all[0], address(hub));
        assertEq(all[1], address(leg3));
        assertEq(all[2], address(leg19));
        assertEq(all[3], address(leg0));
        for (uint256 i; i < all.length; ++i) {
            assertTrue(all[i] != address(0));
        }
    }

    // ── what legs tell the hub ───────────────────────────────────────────────────────────────────────

    /// A report or a stop by call comes only from a leg on the hub's chain: never a stranger, never a
    /// leg of another chain calling as itself.
    function test_reportsAndStopsByCallOnlyFromALocalLink() public {
        _fund(10e6, 3);
        bytes memory body = _body(1, 1, false);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.BadMessage.selector);
        hub.receiveReport(body);
        vm.prank(address(leg3));
        vm.expectRevert(MemberState.BadMessage.selector);
        hub.receiveReport(body);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.BadMessage.selector);
        hub.legStopped(2);
        vm.prank(address(leg19));
        vm.expectRevert(MemberState.BadMessage.selector);
        hub.legStopped(2);
        assertFalse(_unwinding(address(hub)));
        // the leg on its chain
        _report(leg0);
        assertEq(hub.reportOf(2).seq, 1);
        vm.prank(address(leg0));
        hub.legStopped(2);
        assertTrue(_unwinding(address(hub)));
        assertTrue(_revoked(address(hub)));
    }

    /// A leg's stop or report names a run epoch the hub never adopts: a stop of an earlier run than the
    /// hub's current one changes nothing, one of a later run stops it without moving its run, and a
    /// report's epoch is never read.
    function test_aLegsInflatedEpochNeverMovesTheHub() public {
        _fund(10e6, 3);
        // a stop of an earlier run (or of none) is late: nothing
        _deliverFrom(leg19, StrategyMessages.stop(1, 1, StopBy.OWNER));
        _deliverFrom(leg19, StrategyMessages.stop(1, 0, StopBy.OWNER));
        vm.prank(address(leg0));
        hub.legStopped(1);
        assertFalse(_unwinding(address(hub)));
        assertFalse(_revoked(address(hub)));
        // a report whose status names an inflated run, settled and empty, moves nothing
        _deliverFrom(leg19, _body(1, type(uint64).max, true));
        (uint64 e,,) = hub.runState();
        assertEq(e, 2);
        // a stop of a later run (a leg ahead by its owner's run) stops the hub, its run unmoved
        _deliverFrom(leg19, StrategyMessages.stop(1, type(uint64).max, StopBy.OWNER));
        assertTrue(_unwinding(address(hub)));
        assertTrue(_revoked(address(hub)));
        (e,,) = hub.runState();
        assertEq(e, 2, "never one above a leg's");
    }

    /// Reports keep the highest sequence number; a body that is not a canonical report of at most 16
    /// holdings is refused.
    function test_reportsKeepTheHighestSequenceAndRefuseBadBodies() public {
        vm.warp(1_000);
        _deliverFrom(leg19, _body(2, 0, true));
        HubReportStore.StoredReport memory r = hub.reportOf(1);
        assertEq(r.seq, 2);
        assertEq(r.receivedAt, 1_000);
        vm.recordLogs();
        _deliverFrom(leg19, _body(1, 0, true));
        assertEq(vm.getRecordedLogs().length, 0, "an older report is ignored");
        assertEq(hub.reportOf(1).seq, 2);
        _deliverFrom(leg19, _body(3, 0, true));
        assertEq(hub.reportOf(1).seq, 3);
        // too many holdings, a non-canonical encoding, garbage
        LegReport memory big = _report19(4, 0, true);
        big.holdings = new Holding[](17);
        _deliverRefused(leg19, StrategyMessages.report(1, big));
        // the same report with a gap before it: a valid encoding, not the canonical one
        bytes memory body = _body(4, 0, true);
        bytes memory tail = new bytes(body.length - 96);
        for (uint256 i; i < tail.length; ++i) {
            tail[i] = body[96 + i];
        }
        bytes memory gapped = abi.encodePacked(StrategyMessages.REPORT, uint256(1), uint256(0x80), bytes32(0), tail);
        this.decodeReport(gapped); // it decodes
        _deliverRefused(leg19, gapped);
        _deliverRefused(leg19, abi.encode(StrategyMessages.REPORT, uint256(1), uint256(7)));
        // a sequence number at its maximum would keep its report stored for good
        _deliverRefused(leg19, _body(type(uint64).max, 0, true));
        assertEq(hub.reportOf(1).seq, 3);
    }

    /// A well-formed head with a field out of its type (a flag of 2) is refused by the decoding itself,
    /// without `BadMessage`'s data: refused all the same, and nothing is stored.
    function test_aReportWithAFieldOutOfItsTypeIsRefused() public {
        LegReport memory r = _report19(4, 0, true);
        bytes memory plain = StrategyMessages.report(1, r);
        r.status.revoked = true;
        bytes memory flagged = StrategyMessages.report(1, r);
        uint256 flagWord = type(uint256).max;
        for (uint256 w; w < plain.length / 32; ++w) {
            bytes32 a;
            bytes32 b;
            assembly ("memory-safe") {
                a := mload(add(add(plain, 0x20), mul(w, 0x20)))
                b := mload(add(add(flagged, 0x20), mul(w, 0x20)))
            }
            if (a != b) flagWord = w;
        }
        assertLt(flagWord, plain.length / 32, "the revoked flag's word");
        assembly ("memory-safe") {
            mstore(add(add(flagged, 0x20), mul(flagWord, 0x20)), 2)
        }
        on(Domains.ETHEREUM);
        vm.expectRevert(bytes(""));
        MockTransmitter(TRANSMITTER).deliver(address(hub), _domainOf(leg19), _b(address(leg19)), flagged);
        assertEq(hub.reportOf(1).seq, 0);
    }

    // ── parameters ───────────────────────────────────────────────────────────────────────────────────

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    function decodeReport(bytes calldata body) external pure returns (LegReport memory) {
        return decodedReport(body);
    }

    function _cool(address a) internal {
        VmCool(address(vm)).cool(a);
    }

    /// Every account `settled()` may touch, cold: the hub and its implementation, every leg and its
    /// implementation, USDC.
    function _coolAll() internal {
        address[9] memory all = [
            address(hub), address(hubImpl), address(leg0), address(impl0), address(leg3), address(impl3),
            address(leg19), address(impl19), USDC_ETHEREUM
        ];
        for (uint256 i; i < all.length; ++i) {
            _cool(all[i]);
        }
    }

    function _report19(uint64 seq, uint64 runEpoch, bool settled_) internal view returns (LegReport memory r) {
        r.seq = seq;
        r.observedAt = uint64(block.timestamp);
        r.holdings = new Holding[](1);
        r.holdings[0] = Holding(Assets.USD, 0);
        r.status.runEpoch = runEpoch;
        r.status.settled = settled_;
    }

    function _body(uint64 seq, uint64 runEpoch, bool settled_) internal view returns (bytes memory) {
        return StrategyMessages.report(1, _report19(seq, runEpoch, settled_));
    }

    /// Circle delivers `body` to the hub from `leg`, finalized.
    function _deliverFrom(WorldLeg leg, bytes memory body) internal {
        on(Domains.ETHEREUM);
        MockTransmitter(TRANSMITTER).deliver(address(hub), _domainOf(leg), _b(address(leg)), body);
    }

    function _deliverRefused(WorldLeg leg, bytes memory body) internal {
        on(Domains.ETHEREUM);
        vm.expectRevert(MemberState.BadMessage.selector);
        MockTransmitter(TRANSMITTER).deliver(address(hub), _domainOf(leg), _b(address(leg)), body);
    }
}
