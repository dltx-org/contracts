// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console} from "forge-std/console.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelStore} from "../../src/kernel/KernelStore.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {IKernelLogic} from "../../src/kernel/IKernelLogic.sol";
import {KernelWorld} from "./KernelWorld.sol";
import {MockCounter, MockSlotWriter, SlotHelper, MockBadInit} from "./mocks/MockLogics.sol";

/// Initialisation, delegation and the guard.
contract KernelTest is KernelWorld {
    // ── initialisation ───────────────────────────────────────────────────────────────────────────────

    function test_initialize_sets_namespace_and_calls_hook() public view {
        assertEq(k().owner(), owner);
        assertEq(k().registry(), address(reg));
        assertEq(k().line(), LINE);
        assertEq(k().logic(), address(v1));
        assertEq(k().number(), 1);
        assertEq(k().nonce(), 0);
        assertEq(k().generation(), 0);
        assertEq(m().initValue(), 5);
        assertEq(m().count(), 5);
        assertEq(vm.load(member, IMPL_SLOT), bytes32(uint256(uint160(address(kernel)))));
    }

    function test_initialize_once() public {
        vm.expectRevert(Kernel.AlreadyInitialised.selector);
        k().initialize(address(0xBAD), address(reg), LINE, r1, abi.encode(uint256(1)));
    }

    /// The builder names the release; the kernel takes any open release of the member's line.
    function test_initialize_takes_an_open_release_not_the_newest() public {
        _version(2, address(v2));
        address p = deployer.create(bytes32(uint256(2)), owner, address(reg), LINE, r1, abi.encode(uint256(1)));
        assertEq(Kernel(payable(p)).number(), 1);
        assertEq(Kernel(payable(p)).logic(), address(v1));
    }

    function test_initialize_refuses_a_release_not_open_on_its_line() public {
        // no release at all
        vm.expectRevert(Kernel.NotOpen.selector);
        deployer.create(bytes32(uint256(3)), owner, address(reg), keccak256("empty"), bytes32(0), "");
        // a release of another line
        vm.expectRevert(Kernel.NotOpen.selector);
        deployer.create(bytes32(uint256(4)), owner, address(reg), keccak256("other line"), r1, "");
        // an entry of another category on the line
        bytes32 notVersion = _listed(reg, 1, LINE, abi.encode(uint32(2), address(v2), address(v2).codehash));
        vm.expectRevert(Kernel.NotOpen.selector);
        deployer.create(bytes32(uint256(5)), owner, address(reg), LINE, notVersion, "");
        // never listed
        bytes32 pending =
            keccak256(abi.encode(uint8(2), LINE, abi.encode(uint32(3), address(v3), address(v3).codehash)));
        vm.expectRevert(Kernel.NotOpen.selector);
        deployer.create(bytes32(uint256(6)), owner, address(reg), LINE, pending, "");
        // retired
        vm.prank(admin);
        reg.retire(r1);
        vm.expectRevert(Kernel.NotOpen.selector);
        deployer.create(bytes32(uint256(7)), owner, address(reg), LINE, r1, abi.encode(uint256(1)));
    }

    function test_initialize_refuses_changed_codehash() public {
        bytes32 bad = _listed(reg, 2, LINE, abi.encode(uint32(2), address(v2), keccak256("other code")));
        vm.expectRevert(Kernel.CodeChanged.selector);
        deployer.create(bytes32(uint256(2)), owner, address(reg), LINE, bad, abi.encode(uint256(1)));
    }

    function test_initialize_refuses_codeless_logic() public {
        address eoa = address(0xE0A);
        vm.deal(eoa, 1); // an existing account with no code
        bytes32 bad = _listed(reg, 2, LINE, abi.encode(uint32(2), eoa, eoa.codehash));
        vm.expectRevert(Kernel.CodeChanged.selector);
        deployer.create(bytes32(uint256(2)), owner, address(reg), LINE, bad, "");
    }

    function test_initialize_refuses_zero_owner() public {
        vm.expectRevert(Kernel.NotOwner.selector);
        deployer.create(bytes32(uint256(2)), address(0), address(reg), LINE, r1, abi.encode(uint256(1)));
    }

    function test_guard_holds_in_init_hook() public {
        MockBadInit bad = new MockBadInit(KernelStore.SLOT);
        bytes32 r = _version(2, address(bad));
        vm.expectRevert(Kernel.KernelChanged.selector);
        deployer.create(bytes32(uint256(2)), owner, address(reg), LINE, r, "");
    }

    function test_kernel_refuses_own_address() public {
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.initialize(owner, address(reg), LINE, r1, abi.encode(uint256(1)));
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.upgrade(r1);
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.migrate(address(reg));
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.owner();
        vm.expectRevert(Kernel.NotProxied.selector);
        MockCounter(address(kernel)).inc();
    }

    function test_fallback_before_initialise_refused() public {
        address p = deployer.deploy(bytes32(uint256(9)));
        vm.expectRevert(Kernel.NotInitialised.selector);
        MockCounter(p).inc();
    }

    // ── delegation ───────────────────────────────────────────────────────────────────────────────────

    function test_delegates_to_logic() public {
        m().inc{value: 3}();
        assertEq(m().count(), 6);
        assertEq(member.balance, 3);
        assertEq(v1.count(), 0);
        bytes memory big = new bytes(1000);
        big[999] = 0x07;
        assertEq(m().echo(big), big);
    }

    function test_delegated_revert_bubbles() public {
        vm.expectRevert(abi.encodeWithSelector(MockCounter.Boom.selector, uint256(42)));
        m().fail();
    }

    function test_plain_transfer_reverts() public {
        (bool ok,) = member.call{value: 1}("");
        // an empty call reaches the logic's dispatcher, which has no receive: refused
        assertFalse(ok);
    }

    function test_reserved_selectors_refused() public {
        bytes[7] memory calls = [
            abi.encodeCall(IKernelLogic.kernelInit, ("")),
            abi.encodeCall(IKernelLogic.kernelUpgraded, (uint32(0))),
            abi.encodeCall(IKernelLogic.kernelStop, ()),
            abi.encodeCall(IKernelLogic.kernelStopState, ()),
            abi.encodeCall(IKernelLogic.kernelGroup, ()),
            abi.encodeCall(IKernelLogic.kernelLinks, ()),
            abi.encodeCall(IKernelLogic.kernelTransferred, ())
        ];
        for (uint256 i = 0; i < 7; ++i) {
            (bool ok, bytes memory ret) = member.call(calls[i]);
            assertFalse(ok);
            assertEq(ret, abi.encodeWithSelector(Kernel.Reserved.selector));
        }
        // the bare selector, with no arguments, too
        (bool ok2, bytes memory ret2) = member.call(abi.encodePacked(IKernelLogic.kernelInit.selector));
        assertFalse(ok2);
        assertEq(ret2, abi.encodeWithSelector(Kernel.Reserved.selector));
        assertEq(m().initValue(), 5);
    }

    // ── the guard ────────────────────────────────────────────────────────────────────────────────────

    function test_layout_words_pinned() public {
        bytes32 r2 = _version(2, address(v2));
        vm.prank(owner);
        k().upgrade(r2);
        // every fixed word but the generation (0 until a transfer) now holds something; the namespace has
        // no word after them
        for (uint256 i = 0; i < 4; ++i) {
            assertTrue(vm.load(member, _slot(i)) != bytes32(0), "fixed word empty");
        }
        assertEq(vm.load(member, _slot(5)), bytes32(0));
        assertEq(vm.load(member, _slot(0)), bytes32(uint256(uint160(owner))));
        assertEq(vm.load(member, _slot(1)), bytes32(uint256(uint160(address(reg)))));
        assertEq(vm.load(member, _slot(2)), LINE);
        assertEq(
            vm.load(member, _slot(3)),
            bytes32(uint256(uint160(address(v2))) | (uint256(2) << 160) | (uint256(1) << 192))
        );
        // the owner's generation, alone in the fifth word
        assertEq(vm.load(member, _slot(4)), bytes32(0));
    }

    function test_guard_refuses_slot_write() public {
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeSlot(IMPL_SLOT, bytes32(uint256(uint160(address(v1)))));
    }

    function test_guard_refuses_owner_write() public {
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeSlot(_slot(0), bytes32(uint256(0xBAD)));
    }

    function test_guard_refuses_nonce_write() public {
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeSlot(_slot(3), vm.load(member, _slot(3)) ^ bytes32(uint256(1) << 192));
    }

    function test_guard_covers_every_word() public {
        for (uint256 i = 0; i < 5; ++i) {
            bytes32 cur = vm.load(member, _slot(i));
            vm.expectRevert(Kernel.KernelChanged.selector);
            m().writeSlot(_slot(i), cur ^ bytes32(uint256(1) << 255));
            vm.expectRevert(Kernel.KernelChanged.selector);
            m().writeSlot(_slot(i), cur ^ bytes32(uint256(1)));
        }
        // a write that leaves a word as it was passes, and so does a write outside the namespace
        m().writeSlot(_slot(0), vm.load(member, _slot(0)));
        m().writeSlot(bytes32(uint256(100)), bytes32(uint256(1)));
        assertEq(vm.load(member, bytes32(uint256(100))), bytes32(uint256(1)));
    }

    function test_guard_refuses_indirect_write() public {
        SlotHelper helper = new SlotHelper();
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeVia(address(helper), _slot(3), bytes32(uint256(0xBAD)));
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeVia(address(helper), IMPL_SLOT, bytes32(uint256(0xBAD)));
    }

    /// The owner's generation is the fifth word: a logic writing it is refused.
    function test_guard_refuses_generation_write() public {
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().writeSlot(_slot(4), bytes32(uint256(1)));
        assertEq(k().generation(), 0);
    }

    function test_guard_refuses_reentrant_upgrade() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.KernelChanged.selector);
        m().relay(u, sig);
        assertEq(k().nonce(), 0);
        assertEq(k().logic(), address(v1));
        // the same message relayed from outside is accepted
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 1);
        assertEq(k().logic(), address(v2));
    }

    function test_upgrade_signed_before_initialise_refused() public {
        address p = deployer.deploy(bytes32(uint256(10)));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, p, 1, r1, 0, 0);
        u.deadline = _now() + 1 hours;
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotOwner.selector);
        Kernel(payable(p)).upgradeSigned(u, sig);
    }

    function test_static_read_through_guard() public view {
        assertEq(m().count(), 5);
    }

    // ── cost, for the record ─────────────────────────────────────────────────────────────────────────

    function test_gas_overhead() public {
        MockSlotWriter plain = new MockSlotWriter();
        vm.store(address(plain), bytes32(0), bytes32(uint256(5))); // the same counter state as the member
        plain.inc();
        uint256 direct = vm.lastCallGas().gasTotalUsed;
        m().inc();
        uint256 proxied = vm.lastCallGas().gasTotalUsed;
        console.log("inc, first call, direct", direct);
        console.log("inc, first call, member", proxied);
        console.log("first-call overhead (proxy + kernel + guard)", proxied - direct);
        plain.inc();
        direct = vm.lastCallGas().gasTotalUsed;
        m().inc();
        proxied = vm.lastCallGas().gasTotalUsed;
        console.log("inc, warm call, direct", direct);
        console.log("inc, warm call, member", proxied);
        console.log("warm-call overhead", proxied - direct);

        deployer.deploy(bytes32(uint256(20)));
        uint256 bare = vm.lastCallGas().gasTotalUsed;
        deployer.create(bytes32(uint256(21)), owner, address(reg), LINE, r1, abi.encode(uint256(1)));
        uint256 full = vm.lastCallGas().gasTotalUsed;
        console.log("proxy creation alone", bare);
        console.log("creation + initialize", full);
        console.log("initialize (incl. the logic's hook)", full - bare);
    }
}
