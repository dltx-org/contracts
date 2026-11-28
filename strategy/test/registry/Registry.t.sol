// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {IRegistry} from "../../src/registry/IRegistry.sol";
import {Registry} from "../../src/registry/Registry.sol";

contract RegistryTest is Test {
    Registry reg;
    address admin = address(0xA11CE);
    address second = address(0xC1);
    address other = address(0xB0B);
    bytes32 constant LINE = keccak256("line");

    function setUp() public {
        vm.warp(1_000_000);
        reg = new Registry(admin);
    }

    function _list(uint8 cat, bytes32 line, bytes memory data) internal returns (bytes32) {
        vm.prank(admin);
        return reg.list(cat, line, data);
    }

    function test_list_opens_at_once() public {
        uint256 t = vm.getBlockTimestamp();
        vm.prank(admin);
        vm.expectEmit(address(reg));
        emit IRegistry.Listed(keccak256(abi.encode(uint8(2), LINE, bytes("v1"))), 2, LINE, "v1");
        bytes32 id = reg.list(2, LINE, "v1");
        assertEq(reg.entry(id).listedAt, t);
        assertEq(reg.entry(id).retiredAt, 0);
        assertTrue(reg.isOpen(id));
        assertEq(reg.newest(LINE), id);
    }

    function test_only_admin_writes() public {
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.list(2, LINE, "x");
        bytes32 id = _list(2, LINE, "x");
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.retire(id);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.setExecutionKey(1, other);
    }

    function test_id_is_content_hash() public {
        bytes32 id = _list(3, LINE, "data");
        assertEq(id, keccak256(abi.encode(uint8(3), LINE, bytes("data"))));
        IRegistry.Entry memory e = reg.entry(id);
        assertEq(e.category, 3);
        assertEq(e.line, LINE);
        assertEq(e.data, bytes("data"));
    }

    function test_listing_an_existing_id_reverts() public {
        bytes32 id = _list(3, LINE, "data");
        vm.prank(admin);
        vm.expectRevert(IRegistry.Exists.selector);
        reg.list(3, LINE, "data");
        // a retired entry is never listed again
        vm.prank(admin);
        reg.retire(id);
        vm.prank(admin);
        vm.expectRevert(IRegistry.Exists.selector);
        reg.list(3, LINE, "data");
    }

    function test_unknown_entry_reverts() public {
        vm.prank(admin);
        vm.expectRevert(IRegistry.Unknown.selector);
        reg.retire(bytes32(uint256(1)));
        assertFalse(reg.isOpen(bytes32(uint256(1))));
    }

    function test_version_list_sets_newest() public {
        bytes32 a = _list(2, LINE, "a");
        assertEq(reg.newest(LINE), a);
        bytes32 b = _list(2, LINE, "b");
        assertEq(reg.newest(LINE), b);
        // an entry listed later becomes newest whatever its order: the kernel enforces order
        bytes32 c = _list(2, LINE, "0");
        assertEq(reg.newest(LINE), c);
    }

    function test_non_version_list_leaves_newest() public {
        bytes32 a = _list(2, LINE, "a");
        _list(3, LINE, "p");
        assertEq(reg.newest(LINE), a);
    }

    /// No proposal, withdrawal or canceller remains in the registry's interface.
    function test_no_proposal_or_canceller_selectors() public {
        bytes4[7] memory gone = [
            bytes4(keccak256("propose(uint8,bytes32,bytes)")),
            bytes4(keccak256("accept(bytes32)")),
            bytes4(keccak256("withdraw(bytes32)")),
            bytes4(keccak256("addCanceller(address)")),
            bytes4(keccak256("removeCanceller(address)")),
            bytes4(keccak256("canWithdraw(address,bytes32)")),
            bytes4(keccak256("LISTING_DELAY()"))
        ];
        for (uint256 i; i < gone.length; i++) {
            (bool ok,) = address(reg).call(abi.encodeWithSelector(gone[i], bytes32(0)));
            assertFalse(ok);
        }
    }

    function test_retire_newest_clears_line() public {
        bytes32 a = _list(2, LINE, "a");
        vm.prank(admin);
        reg.retire(a);
        assertEq(reg.newest(LINE), bytes32(0));
        assertFalse(reg.isOpen(a));
        assertEq(reg.entry(a).retiredAt, vm.getBlockTimestamp());
        vm.prank(admin);
        vm.expectRevert(IRegistry.Retired.selector);
        reg.retire(a);
        // a newer version restores a newest; the retired one never returns
        bytes32 b = _list(2, LINE, "b");
        assertEq(reg.newest(LINE), b);
        assertFalse(reg.isOpen(a));
    }

    function test_retire_non_version_keeps_newest() public {
        bytes32 a = _list(2, LINE, "a");
        bytes32 p = _list(3, LINE, "p");
        vm.prank(admin);
        reg.retire(p);
        assertEq(reg.newest(LINE), a);
        assertFalse(reg.isOpen(p));
    }

    function test_retire_older_keeps_newest() public {
        bytes32 a = _list(2, LINE, "a");
        bytes32 b = _list(2, LINE, "b");
        vm.prank(admin);
        reg.retire(a);
        assertEq(reg.newest(LINE), b);
    }

    function test_admin_two_steps() public {
        vm.prank(admin);
        reg.proposeAdmin(other);
        assertEq(reg.pendingAdmin(), other);
        assertEq(reg.admin(), admin);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.proposeAdmin(other);
        vm.prank(admin);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.acceptAdmin();
        vm.prank(other);
        reg.acceptAdmin();
        assertEq(reg.admin(), other);
        assertEq(reg.pendingAdmin(), address(0));
        vm.prank(admin);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.list(2, LINE, "x");
    }

    function test_fee_address_accepted_by_pending_only() public {
        address fee = address(0xFEE);
        assertEq(reg.feeAddress(), address(0));
        vm.prank(admin);
        reg.proposeFeeAddress(fee);
        assertEq(reg.pendingFeeAddress(), fee);
        vm.prank(admin);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.acceptFeeAddress();
        vm.prank(fee);
        reg.acceptFeeAddress();
        assertEq(reg.feeAddress(), fee);
        assertEq(reg.pendingFeeAddress(), address(0));
        vm.prank(fee);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.acceptFeeAddress();
    }

    function test_stopped_without_key() public {
        assertTrue(reg.stopped(7));
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        assertFalse(reg.stopped(7));
        assertEq(reg.executionKey(7), other);
    }

    function test_stopped_after_seven_days() public {
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(other);
        reg.checkIn(7);
        uint256 t1 = vm.getBlockTimestamp();
        vm.warp(t1 + 7 days);
        assertFalse(reg.stopped(7));
        vm.warp(t1 + 7 days + 1);
        assertTrue(reg.stopped(7));
        vm.prank(other);
        reg.checkIn(7);
        assertFalse(reg.stopped(7));
    }

    function test_stopped_counts_from_first_key() public {
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        uint256 t0 = vm.getBlockTimestamp();
        vm.warp(t0 + 7 days);
        assertFalse(reg.stopped(7));
        vm.warp(t0 + 7 days + 1);
        assertTrue(reg.stopped(7));
        // rotating the key does not move the first-key time
        vm.prank(admin);
        reg.setExecutionKey(7, second);
        assertTrue(reg.stopped(7));
    }

    function test_check_in_only_by_group_key() public {
        vm.prank(admin);
        reg.setExecutionKey(7, other);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.checkIn(7);
        vm.prank(other);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.checkIn(8);
        vm.prank(admin);
        vm.expectRevert(IRegistry.NotAllowed.selector);
        reg.checkIn(7);
    }

    function test_any_group_id() public {
        uint64 g = type(uint64).max;
        assertTrue(reg.stopped(g));
        vm.prank(admin);
        reg.setExecutionKey(g, other);
        assertFalse(reg.stopped(g));
        vm.prank(other);
        reg.checkIn(g);
    }

    function test_registry_interprets_nothing() public {
        for (uint8 c = 1; c <= 5; c++) {
            bytes memory data = abi.encodePacked(bytes32(uint256(c) * 0xdeadbeef), hex"ff", c);
            bytes32 id = _list(c, bytes32(uint256(c)), data);
            assertTrue(reg.isOpen(id));
        }
        bytes32 id0 = _list(9, bytes32(0), "");
        assertTrue(reg.isOpen(id0));
    }
}
