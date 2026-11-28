// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubUnwindWorld} from "./HubUnwind.t.sol";
import {MockTransmitter} from "./mocks/Mocks.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner, IHubValue} from "../src/interfaces/IHub.sol";
import {FeeMath} from "../src/lib/FeeMath.sol";
import {LegReport, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {HubParams} from "../src/Types.sol";

/*
 * What a report may do at the hub, whoever sent it: a leg's report reaches the hub by Circle's message,
 * and a bridge that forges one can say anything in it. No report moves the mark (the capital rule's own
 * suite), a counter beyond the figures' range drops the report, and a sequence number far ahead holds
 * back honest reports only until the owner resets the leg's stream.
 * The performance fee is at its most, 50 %. leg19 is link 1, on HyperEVM.
 */
contract HubReportsTest is HubUnwindWorld {

    function hubParams() internal view override returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 5_000, false));
    }

    /// A report from leg19, as Circle delivers one from it, whatever it says.
    function _deliver19(LegReport memory r) internal {
        on(Domains.ETHEREUM);
        MockTransmitter(TRANSMITTER).deliver(
            address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), StrategyMessages.report(1, r)
        );
    }

    /// A report of sequence number `seq`, observed now, settled, counting nothing.
    function _forged(uint64 seq) internal view returns (LegReport memory r) {
        r.seq = seq;
        r.observedAt = uint64(_now());
        r.observationBlock = uint64(vm.getBlockNumber());
        r.status.settled = true;
    }

    function _seq19() internal view returns (uint64) {
        return hub.reportOf(1).seq;
    }

    // ── who stores a report ──────────────────────────────────────────────────────────────────────────

    /// The value module stores reports for its hub only: the hub routes no outside call to it, and the
    /// bare module refuses.
    function test_noOneButTheHubStoresAReport() public {
        bytes memory body = StrategyMessages.report(1, _forged(1));
        vm.prank(address(leg19));
        vm.expectRevert(MemberState.Unsupported.selector);
        IHubValue(address(hub)).storeReport(1, body);
        vm.expectRevert(MemberState.NotAllowed.selector);
        valueModule.storeReport(1, body);
    }

    // ── counters within the figures' range ───────────────────────────────────────────────────────────

    /// A report counting 2^255 sent to the hub is dropped (its delivery completes); the owner's Stop then
    /// unwinds and settles, and the owner is paid.
    function test_aReportBeyondRangeIsDroppedAndTheOwnerIsPaid() public {
        _fundHub(1_000e6);
        uint64 before = _seq19();
        LegReport memory r = _forged(before + 1);
        r.sentTo[0] = 2 ** 255;
        on(Domains.ETHEREUM);
        vm.expectEmit(address(hub));
        emit HubState.ReportDropped(1, r.seq, FeeMath.ValueOutOfRange.selector);
        MockTransmitter(TRANSMITTER).deliver(
            address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), StrategyMessages.report(1, r)
        );
        assertEq(_seq19(), before, "dropped");
        assertEq(_mark(), 1_000e6);
        _stop();
        _relayMessages();
        _step();
        assertEq(_ownerBalance(), 1_000e6, "paid");
        assertFalse(_unwinding(address(hub)), "settled");
    }

    /// Every counter a report carries is held to the figures' range: one beyond it drops the report.
    function test_everyCounterBeyondRangeDropsTheReport() public {
        uint256 over = FeeMath.MAX_FIGURE + 1;
        uint64 before = _seq19();
        for (uint256 f; f < 13; ++f) {
            LegReport memory r = _forged(before + 1);
            if (f < 4) r.sentTo[f] = over;
            else if (f < 8) r.receivedFrom[f - 4] = over;
            else if (f < 12) r.feesFrom[f - 8] = over;
            else r.status.owed = over;
            _deliver19(r);
            assertEq(_seq19(), before, "dropped");
        }
        LegReport memory ok = _forged(before + 1);
        ok.sentTo[0] = FeeMath.MAX_FIGURE;
        _deliver19(ok);
        assertEq(_seq19(), before + 1, "at the range's edge: taken");
    }

    // ── the sequence ─────────────────────────────────────────────────────────────────────────────────

    /// A sequence number more than 2^16 above the last is dropped; one at most that far is taken.
    function test_aSequenceBeyondTheStepIsDropped() public {
        uint64 last = _seq19();
        LegReport memory r = _forged(last + 2 ** 16 + 1);
        on(Domains.ETHEREUM);
        vm.expectEmit(address(hub));
        emit HubState.ReportDropped(1, r.seq, HubState.TooFarAhead.selector);
        MockTransmitter(TRANSMITTER).deliver(
            address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), StrategyMessages.report(1, r)
        );
        assertEq(_seq19(), last, "beyond the step: dropped");
        _deliver19(_forged(last + 2 ** 16));
        assertEq(_seq19(), last + 2 ** 16, "within it: taken");
    }

    /// A forged report 2^16 ahead, saying leg19 unsettled, holds leg19's honest reports back and with them
    /// the unwind's end; the $60 leg19 sends home is paid at once. The owner resets leg19's stream, its
    /// next honest report lands and the unwind ends.
    function test_theOwnersResetLetsTheHonestReportsBackIn() public {
        _fundHub(100e6);
        _send(1, 60e6);
        _mintAt(address(leg19));
        _report(leg19);
        uint64 last = _seq19();
        LegReport memory r = _forged(last + 2 ** 16);
        r.receivedFrom[0] = 60e6;
        r.status.settled = false;
        _deliver19(r);
        _stop();
        _relayMessages();
        _step();
        assertEq(_ownerBalance(), 40e6);
        on(Domains.HYPEREVM);
        leg19.sendToHub(60e6);
        on(Domains.ETHEREUM);
        _mintAt(address(hub));
        _report(leg19);
        assertEq(_seq19(), last + 2 ** 16, "the honest report is below the forged one: discarded");
        _step();
        assertEq(_ownerBalance(), 100e6, "the $60 home: paid");
        assertTrue(_unwinding(address(hub)), "the forged report holds the end");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        IHubOwner(address(hub)).resetReports(1);
        vm.prank(OWNER);
        IHubOwner(address(hub)).resetReports(1);
        _report(leg19);
        assertLt(_seq19(), last + 2 ** 16, "the honest report lands");
        assertFalse(_unwinding(address(hub)), "and ends the unwind");
        assertEq(_ownerBalance(), 100e6);
        // the stream goes on from the honest report's number
        uint64 now_ = _seq19();
        _report(leg19);
        assertEq(_seq19(), now_ + 1);
    }

    /// Only a link's stream is reset.
    function test_aResetNamesALink() public {
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHubOwner(address(hub)).resetReports(3);
    }
}
