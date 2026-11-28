// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {Domains} from "./Helpers.sol";
import {HubUnwindWorld} from "./HubUnwind.t.sol";
import {IHubOwner} from "./fixtures/HubWorld.sol";
import {Hub} from "../src/Hub.sol";
import {HubState} from "../src/HubState.sol";
import {HubUnwind} from "../src/HubUnwind.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubFee} from "../src/interfaces/IHub.sol";
import {KernelStore} from "../src/kernel/KernelStore.sol";
import {StopBy} from "../src/Types.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/// A registry that answers every call as the world's router does, but `stopped` and `feeAddress`, which
/// it answers by its fault.
abstract contract FaultyRegistry {
    address internal immutable ROUTER;

    constructor(address router) {
        ROUTER = router;
    }

    function stopped(uint64) external view returns (bool) {
        _fault(true);
    }

    function feeAddress() external view returns (address) {
        _fault(false);
    }

    function _fault(bool isStopped) internal view virtual;

    fallback() external {
        address r = ROUTER;
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := call(gas(), r, 0, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }
}

/// It reverts.
contract RevertingRegistry is FaultyRegistry {
    constructor(address router) FaultyRegistry(router) {}

    function _fault(bool) internal pure override {
        revert("down");
    }
}

/// It burns all the gas it is given.
contract GasBurningRegistry is FaultyRegistry {
    constructor(address router) FaultyRegistry(router) {}

    function _fault(bool) internal pure override {
        uint256 x;
        while (true) {
            x = uint256(keccak256(abi.encode(x)));
        }
    }
}

/// It answers four bytes.
contract ShortReturnRegistry is FaultyRegistry {
    constructor(address router) FaultyRegistry(router) {}

    function _fault(bool) internal pure override {
        assembly ("memory-safe") {
            mstore(0, not(0))
            return(0, 4)
        }
    }
}

/// It answers a full word that is neither a bool nor an address: 2, and an address with its upper bytes set.
contract GarbageRegistry is FaultyRegistry {
    constructor(address router) FaultyRegistry(router) {}

    function _fault(bool isStopped) internal pure override {
        uint256 w = isStopped ? 2 : (1 << 160) | uint160(address(0xFEE5));
        assembly ("memory-safe") {
            mstore(0, w)
            return(0, 0x20)
        }
    }
}

/*
 * No exit path depends on the registry. Its two reads that an exit makes, whether the run's group is
 * stopped (the hatch) and the fee address (every fee), are capped and fail safe: a registry that
 * reverts, burns its gas or answers malformed reads as stopped and as no fee address, so the hatch opens,
 * the fee is deferred or forgiven, and the owner is paid. A caller who gives a read too little gas gets
 * `LowGas`, never that answer. And the stop takes no argument: nothing binds the residue, which goes home
 * by anyone's `payHome`. The world is `HubUnwindWorld`'s: group 3, the fee address `FEES`, 15 %.
 */
contract HubRegistryReadsTest is HubUnwindWorld {

    /// The hub reads `r` as its registry from now on.
    function _registryIs(address r) internal {
        vm.store(address(hub), bytes32(uint256(KernelStore.SLOT) + 1), bytes32(uint256(uint160(r))));
    }

    function _forgiven() internal view returns (uint256 f) {
        (,, f,,,) = unwind.unwindState();
    }

    /// $1,000 to leg0, which is still selling, the owner's stop, and $1,200 back: the step's settlement
    /// owes a fee of $30.
    function _unwindWithProfit() internal {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        leg0.setStatus(false, false, 0);
        _stop();
        _legBack(1_200e6);
    }

    /// The settlement of `_unwindWithProfit` with the registry `r`: the owner paid in full, the fee forgiven.
    function _settlesForgiven(address r) internal {
        _unwindWithProfit();
        _registryIs(r);
        vm.expectEmit(address(hub));
        emit HubState.ExitSettled(0, 30e6, 1_200e6);
        _step();
        assertEq(_ownerBalance(), 1_200e6, "the owner paid in full");
        assertEq(_paid(), 0);
        assertEq(_forgiven(), 30e6);
        assertEq(_feeOwed(), 0, "nothing set aside");
    }

    // ── a starved read ───────────────────────────────────────────────────────────────────────────────

    /// The registry says the group runs: at no gas does the hatch open, and a read too short of gas is
    /// `LowGas`, never a failed read taken for a stopped group.
    function test_stopped_read_starved_reverts() public {
        _fundHub(10e6);
        uint256 low;
        for (uint256 g = 20_000; g < 150_000; g += 100) {
            vm.prank(STRANGER);
            (bool ok, bytes memory out) = address(hub).call{gas: g}(abi.encodeCall(Hub.stopStopped, ()));
            assertFalse(ok, "the hatch stays shut");
            if (out.length == 4 && bytes4(out) == RegistryReads.LowGas.selector) ++low;
        }
        assertGt(low, 0, "starved: LowGas");
        assertFalse(_revoked(address(hub)));
        assertFalse(_unwinding(address(hub)));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        hub.stopStopped();
    }

    /// A payout owing a fee ($100 above the mark): at no gas does it pay the owner without the fee; the
    /// first gas it succeeds with pays the fee too, and below it a starved read is `LowGas`.
    function test_fee_address_read_starved_reverts() public {
        _profitHome();
        uint80[] memory r = _r();
        uint256 low;
        bool done;
        for (uint256 g = 60_000; g < 3_000_000 && !done; g += 250) {
            vm.prank(KEY);
            (bool ok, bytes memory out) = address(hub).call{gas: g}(abi.encodeCall(IHubFee.payout, (1_100e6)));
            if (ok) {
                done = true;
                assertEq(_paid(), 15e6, "the fee paid with the payout");
                assertEq(usdc().balanceOf(OWNER), 1_085e6);
            } else {
                assertEq(usdc().balanceOf(OWNER), 0, "nothing paid");
                if (out.length == 4 && bytes4(out) == RegistryReads.LowGas.selector) ++low;
            }
        }
        assertTrue(done);
        assertGt(low, 0, "starved: LowGas");
    }

    /// $1,000 funded, $100 made at leg0, all $1,100 home at the hub.
    function _profitHome() internal {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        usdc().mint(address(leg0), 100e6);
        leg0.sendToHub(1_100e6);
    }

    // ── a failing registry ───────────────────────────────────────────────────────────────────────────

    /// The registry reverts: anyone's hatch opens, the unwind runs, and its settlement pays the owner.
    function test_hatch_with_reverting_registry() public {
        _fundHub(100e6);
        _registryIs(address(new RevertingRegistry(address(reg))));
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(2, StopBy.HATCH);
        vm.prank(STRANGER);
        hub.stopStopped();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertEq(_stopBy(), StopBy.HATCH);
        _relayMessages();
        _step();
        assertEq(_ownerBalance(), 100e6, "the owner paid");
        assertFalse(_unwinding(address(hub)), "settled");
    }

    function test_settle_with_reverting_registry() public {
        _settlesForgiven(address(new RevertingRegistry(address(reg))));
    }

    function test_settle_with_gas_burning_registry() public {
        _settlesForgiven(address(new GasBurningRegistry(address(reg))));
    }

    function test_settle_with_short_return() public {
        _settlesForgiven(address(new ShortReturnRegistry(address(reg))));
    }

    /// A word that is neither a bool nor an address is a failed read: the group stopped, no fee address
    /// (an address with its upper bytes set, even one whose low bytes name the fee address).
    function test_garbage_stopped_opens_the_hatch() public {
        _fundHub(100e6);
        _registryIs(address(new GarbageRegistry(address(reg))));
        vm.prank(STRANGER);
        hub.stopStopped();
        assertTrue(_unwinding(address(hub)), "the hatch open");
    }

    function test_garbage_fee_address_is_none() public {
        _settlesForgiven(address(new GarbageRegistry(address(reg))));
    }

    /// The key's payout with the registry reverting: the owner paid, the performance fee on its part
    /// above the mark forgiven (no fee address).
    function test_payout_with_reverting_registry() public {
        _profitHome();
        _registryIs(address(new RevertingRegistry(address(reg))));
        vm.expectEmit(address(hub));
        emit HubState.PayoutFee(100e6, 0, 15e6, 1_500);
        _payout(1_100e6);
        assertEq(usdc().balanceOf(OWNER), 1_100e6);
        assertEq(_paid(), 0);
        // the fees set aside wait for a fee address the registry names: claiming them changes nothing
        _setFeeOwed(1e6);
        fee.claimFee();
        assertEq(_feeOwed(), 1e6);
    }

    // ── the stop and late arrivals ───────────────────────────────────────────────────────────────────

    /// The owner's Stop through the kernel: the run halted, `HubStopped(run, OWNER)`; anyone else refused.
    function test_stop_has_no_argument() public {
        _fundHub(10e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        _ownerStop(address(hub));
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(2, StopBy.OWNER);
        _stop();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
        assertEq(_stopBy(), StopBy.OWNER);
        // a second stop is refused, the hub already stopped
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        _ownerStop(address(hub));
    }

    /// An unwind that ended with residue at leg19 binds nothing: when the residue sells and its $10
    /// lands, anyone's `payHome` sends it to the owner's wallet, and capital may be added again.
    function test_pay_home_no_binding() public {
        _fundHub(100e6);
        _send(1, 10e6);
        _mintAt(address(leg19));
        _stop();
        _relayMessages();
        leg19.setStatus(true, true, 0);
        _report(leg19);
        _step();
        assertFalse(_unwinding(address(hub)), "ended, residue quarantined");
        assertEq(_ownerBalance(), 90e6);
        on(Domains.HYPEREVM);
        leg19.sendToHub(10e6);
        on(Domains.ETHEREUM);
        _mintAt(address(hub));
        leg19.setStatus(true, false, 0);
        _report(leg19);
        vm.expectEmit(address(hub));
        emit HubUnwind.PaidHome(10e6);
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_ownerBalance(), 100e6, "home, to the owner's wallet");
        assertEq(usdc().balanceOf(STRANGER), 0);
        assertTrue(hub.settled());
        _allowHere(address(hub));
        _allowRemoteLegs();
        _fundHub(1e6);
        (uint64 e,, bool active) = hub.runState();
        assertEq(e, 3);
        assertTrue(active);
    }

    /// `payHome` pays the hub's free cash, so it is refused during a run and while unwinding.
    function test_pay_home_refused_while_running() public {
        _fundHub(100e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.payHome();
        _send(2, 50e6);
        leg0.setStatus(false, false, 0);
        _stop();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        unwind.payHome();
        assertTrue(_unwinding(address(hub)));
    }
}
