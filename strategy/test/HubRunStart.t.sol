// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubUnwindWorld} from "./HubUnwind.t.sol";
import {MockTransmitter} from "./mocks/Mocks.sol";
import {HubState, HubUnwindStore} from "../src/HubState.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {LegReport, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/*
 * What a new run starts from, and what an unwind or a reset reads afresh: a run never starts in a group
 * the registry stopped; its fee cap's window starts with it, and the owner's request to withdraw from the
 * run before is dropped; an unwind's debt readings are its own; after a reset of a report stream, a
 * report observed before it is never kept.
 */
contract HubRunStartTest is HubUnwindWorld {
    uint64 internal constant G = 3;

    function _withdrawRequested() internal view returns (uint256) {
        return uint256(_feeWord(8));
    }

    /// A key cleared after a check-in leaves the group running until its check-ins run out, but no new run
    /// starts in it: nobody could protect it.
    function test_noRunStartsInAGroupWithoutAKey() public {
        _approveFund(10e6);
        reg.setKey(G, address(0));
        vm.prank(OWNER);
        vm.expectRevert(RegistryReads.NoKey.selector);
        IHubOwner(address(hub)).addCapital(10e6, G);
        reg.setKey(G, GROUP_KEY(G));
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
    }

    function test_noRunStartsInAGroupTheRegistryStopped() public {
        _approveFund(10e6);
        reg.setStopped(G, true);
        vm.prank(OWNER);
        vm.expectRevert(RegistryReads.GroupStopped.selector);
        IHubOwner(address(hub)).addCapital(10e6, G);
        reg.setStopped(G, false);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
    }

    function test_aNewRunsFeeWindowStartsWithIt() public {
        _fund(10e6, G);
        _send(2, 10e6);
        hub.endRun();
        vm.warp(vm.getBlockTimestamp() + 10 days);
        _fund(1_000_000e6, G);
        assertEq(_lastFeeAt(), uint64(vm.getBlockTimestamp()), "the cap counts from the run's start");
    }

    function test_aNewRunDropsTheRequestToWithdrawFromTheOneBefore() public {
        _fund(10e6, G);
        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(type(uint256).max);
        _send(2, 10e6);
        hub.endRun();
        _approveFund(10e6);
        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(0);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
        assertEq(_withdrawRequested(), 0);
    }

    function test_anUnwindReadsNoDebtOfTheOneBefore() public {
        _fund(10e6, G);
        bytes32 slot = keccak256(abi.encode(uint256(2), uint256(HubUnwindStore.SLOT) + 3));
        vm.store(address(hub), slot, bytes32(uint256(50_000e6)));
        _stop();
        assertEq(uint256(vm.load(address(hub), slot)), 0, "the old reading dropped");
    }

    // ── a reset stream ───────────────────────────────────────────────────────────────────────────────

    function _deliver19(LegReport memory r) internal {
        on(Domains.ETHEREUM);
        MockTransmitter(TRANSMITTER).deliver(
            address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), StrategyMessages.report(1, r)
        );
    }

    function _reportAt(uint64 seq, uint64 observedAt) internal view returns (LegReport memory r) {
        r.seq = seq;
        r.observedAt = observedAt;
        r.observationBlock = uint64(vm.getBlockNumber());
        r.status.settled = true;
    }

    function test_afterAResetAnOlderReportDeliveredLateIsNeverKept() public {
        _report(leg19);
        _report(leg19);
        uint64 last = hub.reportOf(1).seq;
        uint64 before = uint64(vm.getBlockTimestamp());
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(OWNER);
        IHubOwner(address(hub)).resetReports(1);
        _deliver19(_reportAt(last - 1, before));
        assertEq(hub.reportOf(1).seq, last, "observed before the reset: dropped");
        _deliver19(_reportAt(last - 1, uint64(vm.getBlockTimestamp())));
        assertEq(hub.reportOf(1).seq, last - 1, "observed after it: kept, whatever its number");
    }
}
