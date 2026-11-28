// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IRegistry} from "../../src/registry/IRegistry.sol";
import {Registry} from "../../src/registry/Registry.sol";

/// The stop hatch after a cleared key, and every write's event.
contract RegistryRulesTest is Test {
    event Listed(bytes32 indexed id, uint8 indexed category, bytes32 indexed line, bytes data);
    event RetiredEntry(bytes32 indexed id, bytes32 indexed line);
    event AdminProposed(address indexed current, address indexed next);
    event AdminSet(address indexed previous, address indexed next);
    event FeeAddressProposed(address indexed current, address indexed next);
    event FeeAddressSet(address indexed previous, address indexed next);
    event ExecutionKeySet(uint64 indexed group, address indexed previous, address indexed next);
    event CheckedIn(uint64 indexed group, uint256 checkedInAt);

    Registry reg;
    address admin = address(0xA11CE);
    address other = address(0xB0B);
    bytes32 constant LINE = keccak256("line");

    function setUp() public {
        vm.warp(1_000_000);
        reg = new Registry(admin);
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    // ── the stop hatch ───────────────────────────────────────────────────────────────────────────────

    function test_cleared_key_stops_after_seven_days() public {
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        uint256 first = _now();
        vm.warp(first + 2 days);
        vm.prank(other);
        reg.checkIn(7);
        uint256 last = _now();
        vm.warp(last + 1 days);
        vm.prank(admin);
        reg.setExecutionKey(7, address(0));
        assertEq(reg.executionKey(7), address(0));
        // clearing opens nothing at once: the clock runs from the last check-in
        assertFalse(reg.stopped(7));
        vm.warp(last + 7 days);
        assertFalse(reg.stopped(7));
        vm.warp(last + 7 days + 1);
        assertTrue(reg.stopped(7));
        // and a cleared key cannot check in
        vm.prank(other);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.checkIn(7);
    }

    function test_cleared_key_without_check_in_counts_from_first_key() public {
        vm.prank(admin);
        reg.setExecutionKey(9, other);
        uint256 first = _now();
        vm.warp(first + 1 hours);
        vm.prank(admin);
        reg.setExecutionKey(9, address(0));
        assertFalse(reg.stopped(9));
        vm.warp(first + 7 days);
        assertFalse(reg.stopped(9));
        vm.warp(first + 7 days + 1);
        assertTrue(reg.stopped(9));
    }

    // ── every write's event ──────────────────────────────────────────────────────────────────────────

    function test_entry_events() public {
        bytes32 id = keccak256(abi.encode(uint8(2), LINE, bytes("v")));
        vm.expectEmit(address(reg));
        emit Listed(id, 2, LINE, "v");
        vm.prank(admin);
        reg.list(2, LINE, "v");
        vm.expectEmit(address(reg));
        emit RetiredEntry(id, LINE);
        vm.prank(admin);
        reg.retire(id);
    }

    function test_admin_and_fee_events() public {
        vm.expectEmit(address(reg));
        emit AdminProposed(admin, other);
        vm.prank(admin);
        reg.proposeAdmin(other);
        vm.expectEmit(address(reg));
        emit AdminSet(admin, other);
        vm.prank(other);
        reg.acceptAdmin();

        address fee = address(0xFEE);
        vm.expectEmit(address(reg));
        emit FeeAddressProposed(address(0), fee);
        vm.prank(other);
        reg.proposeFeeAddress(fee);
        vm.expectEmit(address(reg));
        emit FeeAddressSet(address(0), fee);
        vm.prank(fee);
        reg.acceptFeeAddress();
    }

    function test_key_events() public {
        vm.expectEmit(address(reg));
        emit ExecutionKeySet(7, address(0), other);
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        vm.expectEmit(address(reg));
        emit CheckedIn(7, _now());
        vm.prank(other);
        reg.checkIn(7);
        vm.expectEmit(address(reg));
        emit ExecutionKeySet(7, other, address(0));
        vm.prank(admin);
        reg.setExecutionKey(7, address(0));
    }

    function test_constructor_emits_admin_set() public {
        vm.expectEmit();
        emit AdminSet(address(0), admin);
        new Registry(admin);
    }
}
