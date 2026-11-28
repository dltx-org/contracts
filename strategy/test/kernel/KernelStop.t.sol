// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {KernelWorld} from "./KernelWorld.sol";
import {MockStop, MockWallet1271} from "./mocks/MockLogics.sol";

/*
 * The owner's Stop at the kernel: signed for named members, each at its recorded run, its count of stops
 * and its owner generation, relayed by anyone; or called by the owner. Either runs the logic's Stop under
 * the guard and requires the count to rise. It takes no nonce.
 */
contract KernelStopTest is KernelWorld {
    event OwnerStopApplied(bytes32 digest, uint64 stopCount);

    bytes32 internal SLINE = keccak256("stop line");
    MockStop internal s1;
    MockStop internal s2;
    bytes32 internal sr1;
    address internal sm;

    function setUp() public override {
        super.setUp();
        s1 = new MockStop();
        s2 = new MockStop();
        sr1 = _listed(reg, 2, SLINE, abi.encode(uint32(1), address(s1), address(s1).codehash));
        sm = deployer.create(bytes32(uint256(100)), owner, address(reg), SLINE, sr1, abi.encode(uint64(4)));
    }

    function sk() internal view returns (Kernel) {
        return Kernel(payable(sm));
    }

    function sp() internal view returns (MockStop) {
        return MockStop(sm);
    }

    function _msg(uint256 chainId, address target, uint64 run, uint64 count)
        internal
        view
        returns (KernelMessages.Stop memory s)
    {
        s.items = new KernelMessages.StopItem[](1);
        s.items[0] = KernelMessages.StopItem(chainId, target, run, count, 0);
        s.deadline = _now() + 1 hours;
    }

    /// The Stop's digest, hashed here independently of the kernel.
    function _digest(KernelMessages.Stop memory s) internal pure returns (bytes32) {
        bytes memory packed;
        for (uint256 j = 0; j < s.items.length; ++j) {
            KernelMessages.StopItem memory i = s.items[j];
            packed = abi.encodePacked(
                packed,
                keccak256(
                    abi.encode(
                        keccak256(
                            "StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"
                        ),
                        i.chainId,
                        i.member,
                        i.runEpoch,
                        i.stopCount,
                        i.generation
                    )
                )
            );
        }
        bytes32 st = keccak256(
            abi.encode(
                keccak256(
                    "Stop(StopItem[] items,uint256 deadline)StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"
                ),
                keccak256(packed),
                s.deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domain(), st));
    }

    function _signed(KernelMessages.Stop memory s) internal view returns (bytes memory) {
        return _sign(ownerPk, _digest(s));
    }

    // ── the signed Stop ──────────────────────────────────────────────────────────────────────────────

    function test_signed_stop_stops_and_takes_no_nonce() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes32 d = _digest(s);
        vm.expectEmit(sm);
        emit OwnerStopApplied(d, 1);
        vm.prank(address(0xCAFE)); // anyone relays
        sk().ownerStopSigned(s, _sign(ownerPk, d));
        assertTrue(sp().stopped());
        assertEq(sp().stopCount(), 1);
        assertEq(sp().stopCalls(), 1);
        assertEq(sk().nonce(), 0, "the upgrade nonce untouched");
        assertEq(sk().logic(), address(s1));
    }

    /// Once applied, the count moved: the same Stop again is refused, before the logic is reached.
    function test_replay_refused_stale_stop() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        sk().ownerStopSigned(s, sig);
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(s, sig);
        // after an Allow too, which leaves the count as it is
        sp().allow();
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 1);
    }

    /// An Allow leaves the count: the next Stop names it and acts, again and again.
    function test_repeatable_after_an_allow() public {
        for (uint64 c; c < 3; ++c) {
            KernelMessages.Stop memory s = _msg(1, sm, 4, c);
            sk().ownerStopSigned(s, _signed(s));
            assertEq(sp().stopCount(), c + 1);
            sp().allow();
        }
        assertEq(sp().stopCalls(), 3);
    }

    function test_wrong_run_refused() public {
        KernelMessages.Stop memory s = _msg(1, sm, 3, 0);
        vm.expectRevert(Kernel.WrongRun.selector);
        sk().ownerStopSigned(s, _signed(s));
        // one signed for a later run is refused as well, until the member records that run
        s = _msg(1, sm, 5, 0);
        bytes memory sig = _signed(s);
        vm.expectRevert(Kernel.WrongRun.selector);
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 0);
        sp().setEpoch(5);
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 1);
    }

    function test_stale_count_refused() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 1);
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(s, _signed(s));
    }

    function test_stale_generation_refused() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        s.items[0].generation = 1;
        vm.expectRevert(Kernel.StaleGeneration.selector);
        sk().ownerStopSigned(s, _signed(s));
    }

    function test_no_run_refused() public {
        address p =
            deployer.create(bytes32(uint256(103)), owner, address(reg), SLINE, sr1, abi.encode(uint64(0)));
        KernelMessages.Stop memory s = _msg(1, p, 0, 0);
        vm.expectRevert(MockStop.NoRun.selector);
        Kernel(payable(p)).ownerStopSigned(s, _signed(s));
        vm.prank(owner);
        vm.expectRevert(MockStop.NoRun.selector);
        Kernel(payable(p)).ownerStop();
    }

    function test_not_named_refused() public {
        KernelMessages.Stop memory s = _msg(1, address(0xBEEF), 4, 0);
        vm.expectRevert(Kernel.NotNamed.selector);
        sk().ownerStopSigned(s, _signed(s));
        s = _msg(42161, sm, 4, 0);
        vm.expectRevert(Kernel.NotNamed.selector);
        sk().ownerStopSigned(s, _signed(s));
        // an empty list names no one
        s.items = new KernelMessages.StopItem[](0);
        vm.expectRevert(Kernel.NotNamed.selector);
        sk().ownerStopSigned(s, _signed(s));
        assertEq(sp().stopCalls(), 0);
    }

    function test_named_twice_refused() public {
        address other = deployer.create(bytes32(uint256(104)), owner, address(reg), SLINE, sr1, abi.encode(uint64(2)));
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](3);
        s.items[0] = KernelMessages.StopItem(1, sm, 4, 0, 0);
        s.items[1] = KernelMessages.StopItem(1, other, 2, 0, 0);
        s.items[2] = KernelMessages.StopItem(1, sm, 4, 0, 0);
        s.deadline = _now() + 1 hours;
        bytes memory sig = _signed(s);
        vm.expectRevert(Kernel.NamedTwice.selector);
        sk().ownerStopSigned(s, sig);
        // the other member it names takes its one item
        Kernel(payable(other)).ownerStopSigned(s, sig);
        assertTrue(MockStop(other).stopped());
    }

    function test_many_members_one_signature() public {
        address other = deployer.create(bytes32(uint256(104)), owner, address(reg), SLINE, sr1, abi.encode(uint64(2)));
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](3);
        s.items[0] = KernelMessages.StopItem(1, other, 2, 0, 0);
        s.items[1] = KernelMessages.StopItem(42161, sm, 9, 0, 0);
        s.items[2] = KernelMessages.StopItem(1, sm, 4, 0, 0);
        s.deadline = _now() + 1 hours;
        bytes memory sig = _signed(s);
        sk().ownerStopSigned(s, sig);
        Kernel(payable(other)).ownerStopSigned(s, sig);
        assertTrue(sp().stopped() && MockStop(other).stopped());
    }

    function test_expired_refused() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        s.deadline = _now() - 1;
        vm.expectRevert(Kernel.Expired.selector);
        sk().ownerStopSigned(s, _signed(s));
        // the deadline itself is still in time
        s.deadline = _now();
        sk().ownerStopSigned(s, _signed(s));
        assertEq(sp().stopCalls(), 1);
    }

    function test_refuses_bad_signature() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        vm.expectRevert(Kernel.NotOwner.selector);
        sk().ownerStopSigned(s, _sign(ownerPk + 1, _digest(s)));
        // a signature over another message does not carry over
        KernelMessages.Stop memory other = _msg(1, sm, 4, 1);
        vm.expectRevert(Kernel.NotOwner.selector);
        sk().ownerStopSigned(s, _signed(other));
    }

    function test_on_another_chain() public {
        vm.chainId(42161);
        KernelMessages.Stop memory s = _msg(42161, sm, 4, 0);
        sk().ownerStopSigned(s, _signed(s));
        assertTrue(sp().stopped());
    }

    function test_erc1271_owner() public {
        MockWallet1271 wallet = new MockWallet1271();
        address w =
            deployer.create(bytes32(uint256(101)), address(wallet), address(reg), SLINE, sr1, abi.encode(uint64(2)));
        KernelMessages.Stop memory s = _msg(1, w, 2, 0);
        Kernel(payable(w)).ownerStopSigned(s, hex"01");
        assertEq(MockStop(w).stopCalls(), 1);
    }

    function test_refused_on_kernel_and_uninitialised() public {
        KernelMessages.Stop memory s = _msg(1, address(kernel), 4, 0);
        bytes memory sig = _signed(s);
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.ownerStopSigned(s, sig);
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.ownerStop();
        address p = deployer.deploy(bytes32(uint256(102)));
        s = _msg(1, p, 0, 0);
        sig = _signed(s);
        vm.expectRevert(Kernel.NotOwner.selector);
        Kernel(payable(p)).ownerStopSigned(s, sig);
        vm.expectRevert(Kernel.NotOwner.selector);
        Kernel(payable(p)).ownerStop();
    }

    /// The Stop leaves the owner's upgrades alone: an upgrade signed before it still applies after it.
    function test_stop_leaves_upgrades_alone() public {
        bytes32 sr2 = _listed(reg, 2, SLINE, abi.encode(uint32(2), address(s2), address(s2).codehash));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, sm, 1, sr2, 0, 0);
        u.deadline = _now() + 1 hours;
        bytes memory usig = _sign(ownerPk, _upgradeDigest(u));
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        sk().ownerStopSigned(s, _signed(s));
        assertEq(sk().nonce(), 0);
        sk().upgradeSigned(u, usig);
        assertEq(sk().logic(), address(s2));
    }

    // ── the logic misbehaving ────────────────────────────────────────────────────────────────────────

    function test_guard_holds_in_the_stop_and_its_reads() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        uint256[3] memory words = [uint256(0), 3, 4]; // the owner, the logic's word, the generation's
        for (uint256 i; i < 3; ++i) {
            sp().setPoke(words[i]);
            sp().setMode(1, ""); // its Stop writes the word
            vm.expectRevert(Kernel.KernelChanged.selector);
            sk().ownerStopSigned(s, sig);
            sp().setMode(3, ""); // its state read writes it
            vm.expectRevert(Kernel.KernelChanged.selector);
            sk().ownerStopSigned(s, sig);
        }
        assertEq(sp().stopCalls(), 0);
        // and the same message applies once the logic behaves
        sp().setMode(0, "");
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 1);
    }

    function test_reverting_stop_or_read_reverts_all() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        sp().setMode(2, "");
        vm.expectRevert(MockStop.StopFailed.selector);
        sk().ownerStopSigned(s, sig);
        sp().setMode(4, "");
        vm.expectRevert(MockStop.StateFailed.selector);
        sk().ownerStopSigned(s, sig);
        sp().setMode(0, "");
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 1);
    }

    /// A logic whose Stop leaves the count as it was: the whole call reverts, signed or called.
    function test_count_not_raised_reverts() public {
        sp().setMode(7, "");
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        vm.expectRevert(Kernel.NotStopped.selector);
        sk().ownerStopSigned(s, sig);
        vm.prank(owner);
        vm.expectRevert(Kernel.NotStopped.selector);
        sk().ownerStop();
        assertFalse(sp().stopped());
    }

    /// The same Stop delivered again from inside its own Stop, or from inside the state read before it:
    /// the inner delivery finds the count moved, and the whole call reverts.
    function test_redelivered_from_inside_reverts_all() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        sp().setMode(5, abi.encodeCall(Kernel.ownerStopSigned, (s, sig)));
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(s, sig);
        sp().setMode(6, abi.encodeCall(Kernel.ownerStopSigned, (s, sig)));
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(s, sig);
        assertEq(sp().stopCalls(), 0);
    }

    function test_stop_cannot_upgrade() public {
        bytes32 sr2 = _listed(reg, 2, SLINE, abi.encode(uint32(2), address(s2), address(s2).codehash));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, sm, 1, sr2, 0, sk().nonce());
        u.deadline = _now() + 1 hours;
        bytes memory usig = _sign(ownerPk, _upgradeDigest(u));
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        sp().setMode(5, abi.encodeCall(Kernel.upgradeSigned, (u, usig)));
        vm.expectRevert(Kernel.KernelChanged.selector);
        sk().ownerStopSigned(s, _signed(s));
        assertEq(sp().stopCalls(), 0);
        assertEq(sk().logic(), address(s1));
    }

    function test_logic_cannot_call_reserved_stop() public {
        vm.expectRevert(Kernel.Reserved.selector);
        sp().callStop();
        assertEq(sp().stopCalls(), 0);
    }

    // ── by the owner's call ──────────────────────────────────────────────────────────────────────────

    function test_owner_stop_by_call() public {
        vm.expectRevert(Kernel.NotOwner.selector);
        sk().ownerStop();
        vm.expectEmit(sm);
        emit OwnerStopApplied(bytes32(0), 1);
        vm.prank(owner);
        sk().ownerStop();
        assertTrue(sp().stopped());
        // a member already stopped refuses; once allowed, the next call acts
        vm.prank(owner);
        vm.expectRevert(MockStop.AlreadyStopped.selector);
        sk().ownerStop();
        sp().allow();
        vm.prank(owner);
        sk().ownerStop();
        assertEq(sp().stopCount(), 2);
    }

    /// The owner's call takes no nonce: it voids a signed Stop not yet relayed only by moving the count;
    /// and no other owner call (an upgrade, which takes the upgrade nonce) voids a pending Stop.
    function test_call_voids_a_pending_stop_by_its_count_only() public {
        KernelMessages.Stop memory s = _msg(1, sm, 4, 0);
        bytes memory sig = _signed(s);
        bytes32 sr2 = _listed(reg, 2, SLINE, abi.encode(uint32(2), address(s2), address(s2).codehash));
        vm.prank(owner);
        sk().upgrade(sr2);
        assertEq(sk().nonce(), 1);
        // the upgrade took a nonce, the Stop needs none: it lands
        sk().ownerStopSigned(s, sig);
        assertEq(MockStop(sm).stopCount(), 1);
        // a pending Stop at the next count, then the owner's own call: the count moved, the Stop is stale
        MockStop(sm).allow();
        KernelMessages.Stop memory next = _msg(1, sm, 4, 1);
        bytes memory nextSig = _signed(next);
        vm.prank(owner);
        sk().ownerStop();
        assertEq(sk().nonce(), 1, "the call took no nonce");
        MockStop(sm).allow();
        vm.expectRevert(Kernel.StaleStop.selector);
        sk().ownerStopSigned(next, nextSig);
    }
}
