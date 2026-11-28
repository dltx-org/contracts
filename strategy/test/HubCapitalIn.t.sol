// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {HubFeeWorld} from "./HubFee.t.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {Domains} from "./Helpers.sol";

/*
 * Each way capital comes in has its own event, so that whoever books the hub's logs never infers one
 * from where it sits: the owner's addition is `CapitalAdded` alone, the hub's own unexplained USDC
 * `CapitalIn`. Money that reaches a leg is never capital: a stranger's mint there is the leg's
 * `ReceivedFromOutside`, and the hub says nothing; when the leg sends it home it is a counted move,
 * never `CapitalIn`. leg0 is link 2, on the hub's chain; leg19 link 1, on HyperEVM.
 */
contract HubCapitalInTest is HubFeeWorld {

    /// The hub's logs among `logs` that bring capital in or store a report, in their order.
    function _ways(Vm.Log[] memory logs) internal view returns (Vm.Log[] memory out) {
        out = new Vm.Log[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hub) || logs[i].topics.length == 0) continue;
            bytes32 t = logs[i].topics[0];
            if (
                t == HubState.CapitalIn.selector || t == HubState.CapitalAdded.selector
                    || t == HubState.ReportReceived.selector
            ) out[n++] = logs[i];
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
    }

    function _count(Vm.Log[] memory w, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < w.length; ++i) {
            if (w[i].topics[0] == topic) ++n;
        }
    }

    /// How many of `logs` `emitter` emitted with topic `topic`.
    function _said(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic) ++n;
        }
    }

    function test_addCapitalTakesInWhatCameBeforeThenAddsByItsOwnEventAlone() public {
        _fundHub(1_000e6);
        usdc().mint(address(hub), 5e6);
        _approveFund(10e6);
        vm.recordLogs();
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, 3);
        Vm.Log[] memory w = _ways(vm.getRecordedLogs());
        assertEq(w.length, 2, "no CapitalIn for the pulled amount");
        assertEq(w[0].topics[0], HubState.CapitalIn.selector, "the hub's own");
        assertEq(abi.decode(w[0].data, (uint256)), 5e6);
        assertEq(w[1].topics[0], HubState.CapitalAdded.selector);
        (uint256 added,,) = abi.decode(w[1].data, (uint256, uint256, uint64));
        assertEq(added, 10e6);
        assertEq(_mark(), 1_015e6, "each taken in once");
        assertEq(_booked(), usdc().balanceOf(address(hub)), "every USDC at the hub explained");
    }

    /// A stranger's mint at a leg on the hub's chain: the leg's cash, said by the leg; the hub takes
    /// nothing in, by its sync or by the leg's report.
    function test_aStrangersMintAtALocalLegIsTheLegsCash() public {
        _fundHub(1_000e6);
        vm.recordLogs();
        _donate(address(leg0), Domains.ETHEREUM, 30e6, 802);
        Vm.Log[] memory said = vm.getRecordedLogs();
        assertEq(_said(said, address(leg0), MemberState.ReceivedFromOutside.selector), 1, "the leg says it");
        assertEq(usdc().balanceOf(address(leg0)), 30e6, "kept at the leg");
        vm.recordLogs();
        _send(2, 1e6);
        _report(leg0);
        Vm.Log[] memory w = _ways(vm.getRecordedLogs());
        assertEq(_count(w, HubState.CapitalIn.selector), 0, "never capital");
        assertEq(_mark(), 1_000e6);
    }

    /// A stranger's mint at a remote leg, sent home by the leg: a counted move, never `CapitalIn`, the
    /// mark unmoved by the mint and by the report.
    function test_aRemoteLegsCashSentHomeIsNoCapital() public {
        _fundHub(1_000e6);
        _donate(address(leg19), Domains.HYPEREVM, 20e6, 804);
        on(Domains.HYPEREVM);
        leg19.sendToHub(20e6);
        vm.recordLogs();
        _mintAt(address(hub));
        _report(leg19);
        _send(2, 1e6);
        Vm.Log[] memory w = _ways(vm.getRecordedLogs());
        assertEq(_count(w, HubState.CapitalIn.selector), 0, "the mint is no CapitalIn");
        assertEq(_mark(), 1_000e6, "the strategy's cash, not capital");
        assertEq(_booked(), usdc().balanceOf(address(hub)), "every USDC at the hub explained");
    }
}
