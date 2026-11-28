// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelStore} from "../../src/kernel/KernelStore.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {KernelWorld} from "./KernelWorld.sol";
import {MockBadUpgraded, MockWallet1271, MockCounter} from "./mocks/MockLogics.sol";
import {RegistryReads} from "../../src/lib/RegistryReads.sol";

/// A successor registry, keyed for every group, whose `stopped` answers false only with more gas than a
/// bounded read gives, or reverts: read as stopped.
contract HeavyRegistry {
    bool internal reverts;

    constructor(bool reverts_) {
        reverts = reverts_;
    }

    function executionKey(uint64) external pure returns (address) {
        return address(0xE7EC);
    }

    function stopped(uint64) external view returns (bool) {
        require(!reverts, "no");
        uint256 x;
        for (uint256 i; i < 1_000; ++i) {
            x ^= uint256(keccak256(abi.encode(i, x)));
        }
        return x == 1;
    }
}

/// Upgrades and registry migrations, applied when the owner calls or its signature is relayed.
contract KernelUpgradeTest is KernelWorld {
    event UpgradeApplied(uint8 what, bytes32 target, uint32 fromNumber);

    uint64 internal constant GROUP = 9;

    /// A registry with `GROUP`'s key set, so it has not stopped the member's group.
    function _keyed() internal returns (Registry next) {
        next = new Registry(admin);
        vm.prank(admin);
        next.setExecutionKey(GROUP, address(0xE7EC));
    }

    // ── by the owner's call ──────────────────────────────────────────────────────────────────────────

    function test_upgrade_applies_in_the_call() public {
        bytes32 r2 = _version(2, address(v2));
        vm.expectEmit(member);
        emit UpgradeApplied(1, r2, 1);
        vm.prank(owner);
        k().upgrade(r2);
        assertEq(k().logic(), address(v2));
        assertEq(k().number(), 2);
        assertEq(k().nonce(), 1);
        // the logic's storage carries over
        assertEq(m().count(), 5);
        m().inc();
        assertEq(m().count(), 6);
    }

    function test_only_owner_calls() public {
        bytes32 r2 = _version(2, address(v2));
        vm.expectRevert(Kernel.NotOwner.selector);
        k().upgrade(r2);
        vm.expectRevert(Kernel.NotOwner.selector);
        k().migrate(address(0x1234));
        assertEq(k().number(), 1);
    }

    function test_kernel_upgraded_hook_called() public {
        bytes32 r2 = _version(2, address(v2));
        vm.prank(owner);
        k().upgrade(r2);
        assertEq(m().upgradedFrom(), 1);
        assertEq(m().upgradedCalls(), 1);
    }

    function test_guard_holds_in_upgraded_hook() public {
        MockBadUpgraded bad = new MockBadUpgraded(bytes32(uint256(KernelStore.SLOT) + 1));
        bytes32 r2 = _version(2, address(bad));
        vm.prank(owner);
        vm.expectRevert(Kernel.KernelChanged.selector);
        k().upgrade(r2);
        assertEq(k().logic(), address(v1));
        assertEq(k().nonce(), 0);
    }

    function test_upgrade_refuses_not_newest() public {
        bytes32 r2 = _version(2, address(v2));
        bytes32 r3 = _version(3, address(v3));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewest.selector);
        k().upgrade(r2);
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotNewest.selector);
        k().upgradeSigned(u, sig);
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewest.selector);
        k().upgrade(bytes32(0));
        // once the newest is retired, the line has no newest at all
        vm.prank(admin);
        reg.retire(r3);
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewest.selector);
        k().upgrade(r3);
        assertEq(k().nonce(), 0);
        assertEq(k().logic(), address(v1));
    }

    function test_upgrade_refuses_older_number() public {
        bytes32 r2 = _version(2, address(v2));
        vm.prank(owner);
        k().upgrade(r2);
        // a newest entry with a number below the current one, then one equal to it, by call and signed
        bytes32 low = _version(1, address(v3));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewer.selector);
        k().upgrade(low);
        bytes32 same = _version(2, address(v3));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewer.selector);
        k().upgrade(same);
        KernelMessages.Upgrade memory u = _one(1, same, k().nonce());
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotNewer.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 1);
        assertEq(k().number(), 2);
        assertEq(k().logic(), address(v2));
    }

    function test_upgrade_refuses_wrong_codehash() public {
        bytes32 bad = _listed(reg, 2, LINE, abi.encode(uint32(2), address(v2), keccak256("other code")));
        vm.prank(owner);
        vm.expectRevert(Kernel.CodeChanged.selector);
        k().upgrade(bad);
        KernelMessages.Upgrade memory u = _one(1, bad, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.CodeChanged.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
    }

    function test_upgrade_reads_the_code_at_the_call() public {
        // a listed release whose code changed after its listing
        bytes32 r3 = _version(3, address(v3));
        vm.etch(address(v3), address(new MockCounter()).code);
        vm.prank(owner);
        vm.expectRevert(Kernel.CodeChanged.selector);
        k().upgrade(r3);
        assertEq(k().logic(), address(v1));
    }

    function test_upgrade_by_call_consumes_nonce() public {
        bytes32 r2 = _version(2, address(v2));
        bytes32 r3 = _version(3, address(v3));
        KernelMessages.Upgrade memory u = _one(1, r3, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotNewest.selector);
        k().upgrade(r2);
        vm.prank(owner);
        k().upgrade(r3);
        // the item signed for nonce 0 can no longer land after the call
        vm.expectRevert(Kernel.BadNonce.selector);
        k().upgradeSigned(u, sig);
    }

    // ── by signature ─────────────────────────────────────────────────────────────────────────────────

    /// One envelope for members on several chains: each applies its own item, on its own chain only.
    function test_upgrade_signed_applies_once_on_its_chain() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](2);
        u.items[0] = KernelMessages.UpgradeItem(42161, member, 1, r2, 0, 0);
        u.items[1] = KernelMessages.UpgradeItem(1, member, 1, r2, 0, 0);
        u.deadline = _now();
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectEmit(member);
        emit UpgradeApplied(1, r2, 1);
        vm.prank(address(0xCAFE)); // any relayer
        k().upgradeSigned(u, sig);
        assertEq(k().logic(), address(v2));
        assertEq(k().number(), 2);
        assertEq(k().nonce(), 1);
        assertEq(m().upgradedCalls(), 1);
        // its replay is refused: the nonce is used
        vm.expectRevert(Kernel.BadNonce.selector);
        k().upgradeSigned(u, sig);
        assertEq(m().upgradedCalls(), 1);
    }

    function test_upgrade_signed_for_another_chain_only_is_refused() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        u.items[0].chainId = 42161;
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotNamed.selector);
        k().upgradeSigned(u, sig);
        // the same envelope applies on the chain it names
        vm.chainId(42161);
        k().upgradeSigned(u, sig);
        assertEq(k().number(), 2);
        assertEq(k().nonce(), 1);
    }

    function test_upgrade_refuses_bad_signature() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        bytes32 d = _upgradeDigest(u);
        vm.expectRevert(Kernel.NotOwner.selector);
        k().upgradeSigned(u, _sign(ownerPk + 1, d));
        // a signature over another deadline
        bytes memory sig = _sign(ownerPk, d);
        u.deadline += 1;
        vm.expectRevert(Kernel.NotOwner.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
    }

    function test_upgrade_refuses_other_member() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        u.items[0].member = address(0xBEEF);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotNamed.selector);
        k().upgradeSigned(u, sig);
        // an empty envelope names no one
        KernelMessages.Upgrade memory e;
        e.deadline = _now();
        bytes memory sig2 = _sign(ownerPk, _upgradeDigest(e));
        vm.expectRevert(Kernel.NotNamed.selector);
        k().upgradeSigned(e, sig2);
    }

    function test_upgrade_refuses_named_twice() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](2);
        u.items[0] = KernelMessages.UpgradeItem(1, member, 1, r2, 0, 0);
        u.items[1] = KernelMessages.UpgradeItem(1, member, 2, bytes32(uint256(uint160(address(0x1234)))), 0, 0);
        u.deadline = _now();
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NamedTwice.selector);
        k().upgradeSigned(u, sig);
    }

    function test_upgrade_refuses_unknown_what() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(3, r2, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.BadItem.selector);
        k().upgradeSigned(u, sig);
        u = _one(0, r2, 0);
        sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.BadItem.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
    }

    function test_upgrade_refuses_nonce_not_next() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory ahead = _one(1, r2, 1);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(ahead));
        vm.expectRevert(Kernel.BadNonce.selector);
        k().upgradeSigned(ahead, sig);
        assertEq(k().nonce(), 0);
        assertEq(k().number(), 1);
    }

    function test_upgrade_refuses_expired() public {
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        u.deadline = _now() - 1;
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.Expired.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
    }

    function test_erc1271_owner_upgrade_on_any_chain() public {
        MockWallet1271 wallet = new MockWallet1271();
        address w =
            deployer.create(bytes32(uint256(5)), address(wallet), address(reg), LINE, r1, abi.encode(uint256(0)));
        bytes32 r2 = _version(2, address(v2));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, w, 1, r2, 0, 0);
        u.deadline = _now();
        Kernel(payable(w)).upgradeSigned(u, hex"01");
        assertEq(Kernel(payable(w)).nonce(), 1);
        assertEq(Kernel(payable(w)).number(), 2);
        // on any other chain where the wallet has code its answer counts too
        vm.chainId(999);
        u.items[0].chainId = 999;
        u.items[0].nonce = 1;
        u.items[0].target = _version(3, address(v2));
        Kernel(payable(w)).upgradeSigned(u, hex"01");
        assertEq(Kernel(payable(w)).nonce(), 2);
    }

    // ── registry migration ───────────────────────────────────────────────────────────────────────────

    function test_migration_to_listed_successor() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        _successor(reg, address(next));
        bytes32 target = bytes32(uint256(uint160(address(next))));
        vm.expectEmit(member);
        emit UpgradeApplied(2, target, 1);
        vm.prank(owner);
        k().migrate(address(next));
        assertEq(k().registry(), address(next));
        assertEq(k().line(), LINE);
        assertEq(k().number(), 1);
        assertEq(k().logic(), address(v1));
        assertEq(k().nonce(), 1);
        // upgrades now read the new registry
        bytes32 r2 = _listed(next, 2, LINE, abi.encode(uint32(2), address(v2), address(v2).codehash));
        vm.prank(owner);
        k().upgrade(r2);
        assertEq(k().number(), 2);
    }

    function test_migration_signed() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        _successor(reg, address(next));
        KernelMessages.Upgrade memory u = _one(2, bytes32(uint256(uint160(address(next)))), 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        k().upgradeSigned(u, sig);
        assertEq(k().registry(), address(next));
        vm.expectRevert(Kernel.BadNonce.selector);
        k().upgradeSigned(u, sig);
    }

    /// A fresh successor with no key for the member's group: nobody there could protect it, and the
    /// migration is refused.
    function test_migration_refuses_a_registry_without_a_key_for_the_group() public {
        m().setGroup(GROUP);
        Registry fresh = new Registry(admin);
        _successor(reg, address(fresh));
        vm.prank(owner);
        vm.expectRevert(RegistryReads.NoKey.selector);
        k().migrate(address(fresh));
        KernelMessages.Upgrade memory u = _one(2, bytes32(uint256(uint160(address(fresh)))), 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(RegistryReads.NoKey.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().registry(), address(reg));
        assertEq(k().nonce(), 0);
        // once the group has a key there, the migration applies
        vm.prank(admin);
        fresh.setExecutionKey(GROUP, address(0xE7EC));
        vm.prank(owner);
        k().migrate(address(fresh));
        assertEq(k().registry(), address(fresh));
    }

    /// The group read is the member's own: a key for another group does not open the migration.
    function test_migration_reads_the_member_group() public {
        m().setGroup(GROUP + 1);
        Registry next = _keyed();
        _successor(reg, address(next));
        vm.prank(owner);
        vm.expectRevert(RegistryReads.NoKey.selector);
        k().migrate(address(next));
        m().setGroup(GROUP);
        vm.prank(owner);
        k().migrate(address(next));
        assertEq(k().registry(), address(next));
    }

    /// The successor's `stopped` is read as the escape hatch reads it, with bounded gas: one that needs
    /// more than that, or reverts, refuses the move, whatever it would answer with more gas.
    function test_migration_refuses_a_successor_read_that_fails() public {
        m().setGroup(GROUP);
        HeavyRegistry heavy = new HeavyRegistry(false);
        assertFalse(heavy.stopped(GROUP), "false with all the gas it wants");
        HeavyRegistry reverting = new HeavyRegistry(true);
        _successor(reg, address(heavy));
        _successor(reg, address(reverting));
        vm.startPrank(owner);
        vm.expectRevert(RegistryReads.GroupStopped.selector);
        k().migrate(address(heavy));
        vm.expectRevert(RegistryReads.GroupStopped.selector);
        k().migrate(address(reverting));
        vm.stopPrank();
        assertEq(k().registry(), address(reg));
        // a caller that leaves too little gas for the read is refused as such
        Registry next = _keyed();
        _successor(reg, address(next));
        uint256 low;
        for (uint256 g = 40_000; g < 160_000; g += 2_000) {
            vm.prank(owner);
            (bool ok, bytes memory ret) = member.call{gas: g}(abi.encodeCall(Kernel.migrate, (address(next))));
            if (ok) {
                assertEq(k().registry(), address(next));
                break;
            }
            if (ret.length == 4 && bytes4(ret) == RegistryReads.LowGas.selector) ++low;
            else assertTrue(bytes4(ret) != RegistryReads.GroupStopped.selector && bytes4(ret) != RegistryReads.NoKey.selector, "a starved read is never stopped");
        }
        assertGt(low, 0, "starved: LowGas");
        if (k().registry() == address(next)) return;
        vm.prank(owner);
        k().migrate(address(next));
        assertEq(k().registry(), address(next));
    }

    function test_migration_refuses_unlisted() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(next));
        // listed on another line, or as another category
        _listed(reg, 4, LINE, abi.encode(address(next)));
        _listed(reg, 3, bytes32(0), abi.encode(address(next)));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(next));
        // a listed address with no code
        _successor(reg, address(0xC0DE));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(0xC0DE));
        // a signed target with bits above an address, once the successor is listed
        _successor(reg, address(next));
        KernelMessages.Upgrade memory u = _one(2, bytes32(uint256(uint160(address(next))) | (uint256(1) << 200)), 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
    }

    function test_migration_refuses_retired_successor() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        bytes32 id = _successor(reg, address(next));
        vm.prank(admin);
        reg.retire(id);
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(next));
        assertEq(k().registry(), address(reg));
    }

    function test_migration_refuses_current_registry() public {
        _successor(reg, address(reg));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(reg));
    }
}
