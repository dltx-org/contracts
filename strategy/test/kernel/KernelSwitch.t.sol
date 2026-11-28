// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {KernelLine} from "../../src/lib/KernelLine.sol";
import {KernelWorld} from "./KernelWorld.sol";
import {Kernel2, Kernel3, HeavyNumberKernel} from "./mocks/NextKernels.sol";

/// The owner's switch of a member to the kernel line's newest kernel, and every refusal.
contract KernelSwitchTest is KernelWorld {
    event Upgraded(address indexed implementation);
    event KernelSwitched(uint32 fromNumber, uint32 toNumber, address kernel);

    Kernel2 internal k2;
    Kernel3 internal k3;

    function setUp() public virtual override {
        super.setUp();
        k2 = new Kernel2();
        k3 = new Kernel3();
    }

    function _kernelEntry(uint32 n, address kern, bytes32 codeHash) internal returns (bytes32) {
        return _listed(reg, 2, KernelLine.LINE, abi.encode(n, kern, codeHash));
    }

    function _kernelEntry(uint32 n, address kern) internal returns (bytes32) {
        return _kernelEntry(n, kern, kern.codehash);
    }

    function _impl() internal view returns (address) {
        return address(uint160(uint256(vm.load(member, IMPL_SLOT))));
    }

    function _switch(bytes32 id, bytes4 err) internal {
        vm.prank(owner);
        if (err != bytes4(0)) vm.expectRevert(err);
        k().switchKernel(id);
    }

    // ── the number ───────────────────────────────────────────────────────────────────────────────────

    function test_kernel_number_at_its_address_and_through_a_member() public view {
        assertEq(kernel.kernelNumber(), 1);
        assertEq(k().kernelNumber(), 1);
        assertEq(k2.kernelNumber(), 2);
        assertEq(KernelLine.LINE, keccak256("dltx.kernel.line"));
    }

    // ── the switch ───────────────────────────────────────────────────────────────────────────────────

    function test_switch_moves_the_member_to_the_newest_kernel() public {
        m().inc();
        bytes32[5] memory before;
        for (uint256 i; i < 5; ++i) {
            before[i] = vm.load(member, _slot(i));
        }
        bytes32 id = _kernelEntry(2, address(k2));
        vm.expectEmit(member);
        emit Upgraded(address(k2));
        vm.expectEmit(member);
        emit KernelSwitched(1, 2, address(k2));
        _switch(id, bytes4(0));
        assertEq(_impl(), address(k2), "the slot");
        assertEq(k().kernelNumber(), 2, "the next call served by the new kernel");
        assertEq(k().owner(), owner);
        assertEq(k().registry(), address(reg));
        assertEq(k().line(), LINE);
        assertEq(k().logic(), address(v1));
        assertEq(k().number(), 1);
        assertEq(k().nonce(), 1, "the nonce one higher");
        assertEq(k().generation(), 0);
        // only the nonce's word moved
        for (uint256 i; i < 5; ++i) {
            if (i == 3) continue;
            assertEq(vm.load(member, _slot(i)), before[i]);
        }
        // the logic's storage and calls carry over
        assertEq(m().count(), 6);
        m().inc();
        assertEq(m().count(), 7);
    }

    /// 1 to 2, then 2 to 3: each kernel's own switch moves the member on.
    function test_switch_one_two_three() public {
        _switch(_kernelEntry(2, address(k2)), bytes4(0));
        bytes32 id3 = _kernelEntry(3, address(k3));
        vm.expectEmit(member);
        emit KernelSwitched(2, 3, address(k3));
        _switch(id3, bytes4(0));
        assertEq(_impl(), address(k3));
        assertEq(k().kernelNumber(), 3);
        assertEq(k().nonce(), 2);
        // a logic upgrade under kernel 3
        bytes32 r2 = _version(2, address(v2));
        vm.prank(owner);
        k().upgrade(r2);
        assertEq(k().logic(), address(v2));
        assertEq(k().nonce(), 3);
    }

    /// A switch voids an `Upgrade` the owner signed at the nonce it used.
    function test_switch_consumes_the_nonce() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        _switch(_kernelEntry(2, address(k2)), bytes4(0));
        vm.expectRevert(Kernel.BadNonce.selector);
        k().upgradeSigned(u, sig);
        // one signed at the next nonce lands under the new kernel
        u = _one(1, r2, 1);
        k().upgradeSigned(u, _sign(ownerPk, _upgradeDigest(u)));
        assertEq(k().logic(), address(v2));
    }

    // ── refusals ─────────────────────────────────────────────────────────────────────────────────────

    function test_only_the_owner_switches() public {
        bytes32 id = _kernelEntry(2, address(k2));
        vm.expectRevert(Kernel.NotOwner.selector);
        k().switchKernel(id);
        assertEq(_impl(), address(kernel));
    }

    function test_kernel_address_refuses_the_switch() public {
        bytes32 id = _kernelEntry(2, address(k2));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.switchKernel(id);
    }

    function test_only_the_newest() public {
        bytes32 id2 = _kernelEntry(2, address(k2));
        _kernelEntry(3, address(k3));
        _switch(id2, Kernel.NotNewest.selector);
        _switch(bytes32(0), Kernel.NotNewest.selector);
        // a logic release on the member's own line is no kernel
        _switch(_version(2, address(v2)), Kernel.NotNewest.selector);
        assertEq(_impl(), address(kernel));
    }

    function test_retired_newest_leaves_no_switch() public {
        bytes32 id = _kernelEntry(2, address(k2));
        vm.prank(admin);
        reg.retire(id);
        _switch(id, Kernel.NotNewest.selector);
    }

    function test_not_newer() public {
        Kernel other = new Kernel();
        _switch(_kernelEntry(1, address(other)), Kernel.NotNewer.selector);
        assertEq(_impl(), address(kernel));
    }

    /// An older kernel listed under a higher number is never taken for a newer one.
    function test_relabelled_older_kernel() public {
        Kernel other = new Kernel();
        _switch(_kernelEntry(5, address(other)), Kernel.NumberMismatch.selector);
        _switch(_kernelEntry(6, address(k2)), Kernel.NumberMismatch.selector);
    }

    /// A number read that needs more gas than the bounded read gives is a mismatch.
    function test_number_read_is_bounded() public {
        HeavyNumberKernel heavy = new HeavyNumberKernel();
        _switch(_kernelEntry(2, address(heavy)), Kernel.NumberMismatch.selector);
    }

    function test_wrong_code_hash() public {
        _switch(_kernelEntry(2, address(k2), keccak256("other")), Kernel.CodeChanged.selector);
    }

    function test_no_code() public {
        _switch(_kernelEntry(2, address(0xC0DE), bytes32(0)), Kernel.CodeChanged.selector);
    }

    function test_eip7702_delegation() public {
        address d = address(0x7702);
        vm.etch(d, abi.encodePacked(hex"ef0100", address(k2)));
        _switch(_kernelEntry(2, d), Kernel.DelegatedCode.selector);
    }

    /// The kernel itself: its own number, so never newer; under another number, a mismatch.
    function test_the_kernel_itself() public {
        _switch(_kernelEntry(1, address(kernel)), Kernel.NotNewer.selector);
        _switch(_kernelEntry(2, address(kernel)), Kernel.NumberMismatch.selector);
    }

    // ── the guard ────────────────────────────────────────────────────────────────────────────────────

    function test_logic_writing_the_slot_reverts() public {
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeSlot(IMPL_SLOT, bytes32(uint256(uint160(address(k2)))));
        assertEq(_impl(), address(kernel));
    }

    /// A logic calling the switch from its delegated call: the member is not its own owner.
    function test_logic_calling_the_switch_is_refused() public {
        bytes32 id = _kernelEntry(2, address(k2));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotOwner.selector);
        m().callSwitch(id);
        assertEq(_impl(), address(kernel));
    }
}
