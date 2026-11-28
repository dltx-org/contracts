// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {KernelWorld} from "./KernelWorld.sol";
import {IKernelLogic} from "../../src/kernel/IKernelLogic.sol";
import {MockStop, MockWallet1271} from "./mocks/MockLogics.sol";

/*
 * The transfer of a member's ownership at the kernel: one `Transfer` naming every member of the strategy, each at its owner generation, signed by the owner and by the new owner, relayed by anyone. The
 * member takes its one item at its generation when the message names exactly itself and its links (as
 * its logic reads them under the guard), then holds the new owner, one generation higher, and runs its
 * logic's transfer hook. The new owner signs by ECDSA, or by ERC-1271 only for a strategy on one chain.
 */
contract KernelTransferTest is KernelWorld {
    event OwnerTransferred(address previous, address next, uint64 generation);

    uint256 internal constant NEW_PK = 0x4E57;
    address internal constant L1 = address(0x1111);
    address internal constant L2 = address(0x2222);

    bytes32 internal TLINE = keccak256("transfer line");
    MockStop internal logic1;
    bytes32 internal tr1;
    address internal tm;
    address internal next;

    function setUp() public override {
        super.setUp();
        next = vm.addr(NEW_PK);
        logic1 = new MockStop();
        tr1 = _listed(reg, 2, TLINE, abi.encode(uint32(1), address(logic1), address(logic1).codehash));
        tm = deployer.create(bytes32(uint256(200)), owner, address(reg), TLINE, tr1, abi.encode(uint64(4)));
        // the member is its strategy's hub, with two legs on other chains
        _links(false);
    }

    function tk() internal view returns (Kernel) {
        return Kernel(payable(tm));
    }

    function tp() internal view returns (MockStop) {
        return MockStop(tm);
    }

    function _links(bool oneChain) internal {
        IKernelLogic.Link[] memory l = new IKernelLogic.Link[](2);
        (l[0], l[1]) = (IKernelLogic.Link(42161, L1), IKernelLogic.Link(999, L2));
        tp().setLinks(l, oneChain);
    }

    /// The whole strategy: the member on chain 1, its legs on Arbitrum and HyperEVM, each at generation
    /// `g`, to `to`.
    function _msg(address to, uint64 g) internal view returns (KernelMessages.Transfer memory t) {
        t.members = new KernelMessages.TransferMember[](3);
        t.members[0] = KernelMessages.TransferMember(1, tm, g);
        t.members[1] = KernelMessages.TransferMember(42161, L1, 0);
        t.members[2] = KernelMessages.TransferMember(999, L2, 0);
        t.newOwner = to;
        t.deadline = _now() + 1 hours;
    }

    /// The Transfer's digest, hashed here independently of the kernel.
    function _digest(KernelMessages.Transfer memory t) internal pure returns (bytes32) {
        bytes memory packed;
        for (uint256 j = 0; j < t.members.length; ++j) {
            KernelMessages.TransferMember memory i = t.members[j];
            packed = abi.encodePacked(
                packed,
                keccak256(
                    abi.encode(
                        keccak256("TransferMember(uint256 chainId,address member,uint64 generation)"),
                        i.chainId,
                        i.member,
                        i.generation
                    )
                )
            );
        }
        bytes32 s = keccak256(
            abi.encode(
                keccak256(
                    "Transfer(TransferMember[] members,address newOwner,uint256 deadline)TransferMember(uint256 chainId,address member,uint64 generation)"
                ),
                keccak256(packed),
                t.newOwner,
                t.deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domain(), s));
    }

    /// Relays `t` signed by `fromPk` and `toPk`; `err` its expected refusal, or none.
    function _relay(KernelMessages.Transfer memory t, uint256 fromPk, uint256 toPk, bytes4 err) internal {
        bytes32 d = _digest(t);
        if (err != bytes4(0)) vm.expectRevert(err);
        vm.prank(address(0xCAFE)); // anyone relays
        tk().transferOwner(t, _sign(fromPk, d), _sign(toPk, d));
    }

    function _unchanged() internal view {
        assertEq(tk().owner(), owner);
        assertEq(tk().generation(), 0);
        assertEq(tp().transferCalls(), 0);
    }

    // ── the transfer ─────────────────────────────────────────────────────────────────────────────────

    function test_transfer_with_both_signatures() public {
        KernelMessages.Transfer memory t = _msg(next, 0);
        vm.expectEmit(tm);
        emit OwnerTransferred(owner, next, 1);
        _relay(t, ownerPk, NEW_PK, bytes4(0));
        assertEq(tk().owner(), next);
        assertEq(tk().generation(), 1);
        assertEq(tp().transferCalls(), 1, "the logic's hook ran");
        assertEq(tk().nonce(), 0, "the upgrade nonce goes on");
        // the same message again: refused by its generation
        _relay(t, ownerPk, NEW_PK, Kernel.StaleGeneration.selector);
        // the new owner is the owner: its call acts, the previous owner's does not
        vm.prank(owner);
        vm.expectRevert(Kernel.NotOwner.selector);
        tk().ownerStop();
        vm.prank(next);
        tk().ownerStop();
        assertTrue(tp().stopped());
    }

    function test_each_signature_required() public {
        KernelMessages.Transfer memory t = _msg(next, 0);
        _relay(t, ownerPk + 1, NEW_PK, Kernel.NotOwner.selector);
        _relay(t, ownerPk, NEW_PK + 1, Kernel.NotNewOwner.selector);
        _relay(t, NEW_PK, NEW_PK, Kernel.NotOwner.selector);
        _relay(t, ownerPk, ownerPk, Kernel.NotNewOwner.selector);
        // a signature over another message does not carry over
        KernelMessages.Transfer memory other = _msg(next, 0);
        other.deadline += 1;
        bytes32 d = _digest(other);
        vm.expectRevert(Kernel.NotOwner.selector);
        tk().transferOwner(t, _sign(ownerPk, d), _sign(NEW_PK, _digest(t)));
        vm.expectRevert(Kernel.NotNewOwner.selector);
        tk().transferOwner(t, _sign(ownerPk, _digest(t)), _sign(NEW_PK, d));
        _unchanged();
    }

    function test_refusals() public {
        KernelMessages.Transfer memory t = _msg(next, 0);
        t.deadline = _now() - 1;
        _relay(t, ownerPk, NEW_PK, Kernel.Expired.selector);
        // not named on this chain, named twice
        t = _msg(next, 0);
        t.members[0].chainId = 42161;
        _relay(t, ownerPk, NEW_PK, Kernel.NotNamed.selector);
        t = _msg(next, 0);
        t.members[1] = KernelMessages.TransferMember(1, tm, 0);
        _relay(t, ownerPk, NEW_PK, Kernel.NamedTwice.selector);
        // another generation
        _relay(_msg(next, 1), ownerPk, NEW_PK, Kernel.StaleGeneration.selector);
        // no new owner, or the owner itself
        _relay(_msg(address(0), 0), ownerPk, NEW_PK, Kernel.BadNewOwner.selector);
        _relay(_msg(owner, 0), ownerPk, ownerPk, Kernel.BadNewOwner.selector);
        _unchanged();
        // at its deadline it holds
        t = _msg(next, 0);
        t.deadline = _now();
        _relay(t, ownerPk, NEW_PK, bytes4(0));
        assertEq(tk().owner(), next);
    }

    /// The items name exactly the member and its links, each once at its address on its chain, in any
    /// order.
    function test_not_whole_refused() public {
        // a link missing
        KernelMessages.Transfer memory t = _msg(next, 0);
        KernelMessages.TransferMember[] memory two = new KernelMessages.TransferMember[](2);
        (two[0], two[1]) = (t.members[0], t.members[1]);
        t.members = two;
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        // a stranger in a link's place, a link twice, one member too many
        t = _msg(next, 0);
        t.members[2].member = address(0xBEEF);
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        t = _msg(next, 0);
        t.members[2].member = L1;
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        t = _msg(next, 0);
        KernelMessages.TransferMember[] memory four = new KernelMessages.TransferMember[](4);
        (four[0], four[1], four[2]) = (t.members[0], t.members[1], t.members[2]);
        four[3] = KernelMessages.TransferMember(10, address(0xBEEF), 0);
        t.members = four;
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        // every link's address, on the wrong chains: the links themselves would never take it
        t = _msg(next, 0);
        (t.members[1].chainId, t.members[2].chainId) = (t.members[2].chainId, t.members[1].chainId);
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        t = _msg(next, 0);
        t.members[1].chainId = 1;
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        // the member itself named on another chain beside its own item: a link is then missing
        t = _msg(next, 0);
        t.members[2] = KernelMessages.TransferMember(999, tm, 0);
        _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
        _unchanged();
        // any order acts
        t = _msg(next, 0);
        (t.members[0], t.members[2]) = (t.members[2], t.members[0]);
        _relay(t, ownerPk, NEW_PK, bytes4(0));
        assertEq(tk().owner(), next);
    }

    /// A new owner that is a contract signs by ERC-1271 only when every member lives on this chain.
    function test_erc1271_new_owner_only_on_one_chain() public {
        MockWallet1271 wallet = new MockWallet1271();
        KernelMessages.Transfer memory t = _msg(address(wallet), 0);
        bytes memory ownerSig = _sign(ownerPk, _digest(t));
        vm.expectRevert(Kernel.NotNewOwner.selector);
        tk().transferOwner(t, ownerSig, hex"01");
        _unchanged();
        _links(true);
        tk().transferOwner(t, ownerSig, hex"01");
        assertEq(tk().owner(), address(wallet));
        // and the wallet, now the owner, transfers by ERC-1271 again
        t = _msg(next, 1);
        tk().transferOwner(t, hex"01", _sign(NEW_PK, _digest(t)));
        assertEq(tk().owner(), next);
        assertEq(tk().generation(), 2);
    }

    /// A → B → A: the member is back at its first owner two generations on, and no message signed for
    /// either earlier generation acts: a Stop, an upgrade, the first transfer itself.
    function test_transfer_back_revives_nothing() public {
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](1);
        s.items[0] = KernelMessages.StopItem(1, tm, 4, 0, 0);
        s.deadline = _now() + 1 hours;
        bytes memory oldStop = _sign(ownerPk, _stopDigest(s));
        bytes32 r2 = _listed(reg, 2, TLINE, abi.encode(uint32(2), address(logic1), address(logic1).codehash));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, tm, 1, r2, 0, 0);
        u.deadline = _now() + 1 hours;
        bytes memory oldUpgrade = _sign(ownerPk, _upgradeDigest(u));

        KernelMessages.Transfer memory first = _msg(next, 0);
        _relay(first, ownerPk, NEW_PK, bytes4(0));
        _relay(_msg(owner, 1), NEW_PK, ownerPk, bytes4(0));
        assertEq(tk().owner(), owner);
        assertEq(tk().generation(), 2);

        vm.expectRevert(Kernel.StaleGeneration.selector);
        tk().ownerStopSigned(s, oldStop);
        vm.expectRevert(Kernel.StaleGeneration.selector);
        tk().upgradeSigned(u, oldUpgrade);
        _relay(first, ownerPk, NEW_PK, Kernel.StaleGeneration.selector);
        assertEq(tk().owner(), owner);
        // the same messages signed at the generation now act
        s.items[0].generation = 2;
        tk().ownerStopSigned(s, _sign(ownerPk, _stopDigest(s)));
        u.items[0].generation = 2;
        tk().upgradeSigned(u, _sign(ownerPk, _upgradeDigest(u)));
        assertEq(tk().number(), 2);
    }

    /// The Stop's digest, as the kernel tests hash it.
    function _stopDigest(KernelMessages.Stop memory s) internal pure returns (bytes32) {
        KernelMessages.StopItem memory i = s.items[0];
        bytes32 item = keccak256(
            abi.encode(
                keccak256("StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"),
                i.chainId,
                i.member,
                i.runEpoch,
                i.stopCount,
                i.generation
            )
        );
        bytes32 st = keccak256(
            abi.encode(
                keccak256(
                    "Stop(StopItem[] items,uint256 deadline)StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"
                ),
                keccak256(abi.encodePacked(item)),
                s.deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domain(), st));
    }

    // ── the logic misbehaving ────────────────────────────────────────────────────────────────────────

    /// The links read and the transfer hook run under the guard: a write to any of the kernel's words
    /// there (the owner and the generation among them) reverts the whole transfer; so does a
    /// hook that reverts.
    function test_guard_holds_in_the_reads_and_the_hook() public {
        KernelMessages.Transfer memory t = _msg(next, 0);
        uint256[3] memory words = [uint256(0), 3, 4];
        for (uint256 i; i < 3; ++i) {
            tp().setPoke(words[i]);
            tp().setMode(9, "");
            _relay(t, ownerPk, NEW_PK, Kernel.KernelChanged.selector);
            tp().setMode(8, "");
            _relay(t, ownerPk, NEW_PK, Kernel.KernelChanged.selector);
        }
        tp().setMode(10, "");
        _relay(t, ownerPk, NEW_PK, MockStop.TransferFailed.selector);
        _unchanged();
        tp().setMode(0, "");
        _relay(t, ownerPk, NEW_PK, bytes4(0));
        assertEq(tk().owner(), next);
    }

    function test_refused_on_kernel_and_uninitialised() public {
        KernelMessages.Transfer memory t = _msg(next, 0);
        bytes32 d = _digest(t);
        vm.expectRevert(Kernel.NotProxied.selector);
        kernel.transferOwner(t, _sign(ownerPk, d), _sign(NEW_PK, d));
        address p = deployer.deploy(bytes32(uint256(201)));
        t.members[0].member = p;
        d = _digest(t);
        vm.expectRevert(Kernel.NotOwner.selector);
        Kernel(payable(p)).transferOwner(t, _sign(ownerPk, d), _sign(NEW_PK, d));
    }

    /// A strategy of `n` members as the member's logic reads it: the member and its `n - 1` links,
    /// and the whole transfer naming them, each link on another chain, the member at its generation.
    function _strategyOf(uint256 n) internal returns (KernelMessages.Transfer memory t) {
        IKernelLogic.Link[] memory l = new IKernelLogic.Link[](n - 1);
        t.members = new KernelMessages.TransferMember[](n);
        t.members[0] = KernelMessages.TransferMember(1, tm, tk().generation());
        for (uint256 k; k < n - 1; ++k) {
            l[k] = IKernelLogic.Link(42161 + k, address(uint160(0x5000 + k)));
            t.members[k + 1] = KernelMessages.TransferMember(l[k].chainId, l[k].member, 0);
        }
        tp().setLinks(l, false);
        t.newOwner = next;
        t.deadline = _now() + 1 hours;
    }

    /// The kernel takes as many links as the logic answers: strategies of 1, 2, 5 and 9 members, each
    /// refused with a link missing, a link twice or a member too many (as it has them), then transferred
    /// whole and back.
    function test_any_number_of_links() public {
        uint256[4] memory sizes = [uint256(1), 2, 5, 9];
        for (uint256 j; j < 4; ++j) {
            uint256 n = sizes[j];
            KernelMessages.Transfer memory whole = _strategyOf(n);
            KernelMessages.Transfer memory t;
            if (n > 1) {
                // a link missing
                t = _strategyOf(n);
                KernelMessages.TransferMember[] memory less = new KernelMessages.TransferMember[](n - 1);
                for (uint256 i; i < n - 1; ++i) {
                    less[i] = t.members[i];
                }
                t.members = less;
                _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
            }
            if (n > 1) {
                // a link at its address on another chain than its own
                t = _strategyOf(n);
                t.members[n - 1].chainId = 7;
                _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
            }
            if (n > 2) {
                // a link twice, in another link's place
                t = _strategyOf(n);
                t.members[n - 1].member = t.members[1].member;
                _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
            }
            // a member too many
            t = _strategyOf(n);
            KernelMessages.TransferMember[] memory more = new KernelMessages.TransferMember[](n + 1);
            for (uint256 i; i < n; ++i) {
                more[i] = t.members[i];
            }
            more[n] = KernelMessages.TransferMember(10, address(0xBEEF), 0);
            t.members = more;
            _relay(t, ownerPk, NEW_PK, Kernel.NotWhole.selector);
            // whole: it acts, and back again at the next generation
            uint64 g = tk().generation();
            _relay(whole, ownerPk, NEW_PK, bytes4(0));
            assertEq(tk().owner(), next);
            _relay(_msg2(owner, g + 1, whole), NEW_PK, ownerPk, bytes4(0));
            assertEq(tk().owner(), owner);
        }
    }

    /// `t` to `to`, the member at generation `g`.
    function _msg2(address to, uint64 g, KernelMessages.Transfer memory t)
        internal
        pure
        returns (KernelMessages.Transfer memory)
    {
        t.newOwner = to;
        t.members[0].generation = g;
        return t;
    }
}
