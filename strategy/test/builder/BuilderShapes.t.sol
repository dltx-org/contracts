// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Builder} from "../../src/builder/Builder.sol";
import {IBuilder} from "../../src/builder/IBuilder.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {MemberState} from "../../src/MemberState.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {KindMember, MemberInit, MemberTypes, Permit, Sides, StrategyConfig} from "../../src/Types.sol";
import {MockMemberLogic, MockSoloHubLogic, MockUSDC, MockWallet} from "./BuilderMocks.sol";
import {BuilderWorld} from "./BuilderWorld.sol";

/*
 * The builder takes a kind of any shape and leaves its rules to the members' logics. A kind of the hub
 * alone: the builder creates and funds it like any kind on one chain, with a hub logic written for it; on
 * the strategy made, the kernel's ownership transfer, Stop and upgrade act on the one member. The first
 * release's logics refuse a hub alone, a first member that is not their hub and a kind past their five
 * members, and nothing of such a creation remains.
 */
contract BuilderShapesTest is BuilderWorld {
    uint256 internal constant NEW_PK = 0x4E57;

    MockSoloHubLogic internal solo;
    bytes32 internal kindSolo;

    function setUp() public override {
        super.setUp();
        solo = new MockSoloHubLogic(rec, USDC);
        kindSolo = _listKind(_soloMembers());
        _list(2, builder.lineOf(kindSolo, 0), abi.encode(uint32(1), address(solo), address(solo).codehash));
    }

    function _soloMembers() internal pure returns (KindMember[] memory m) {
        m = new KindMember[](1);
        m[0] = _hub(ARB);
    }

    function _soloConfig() internal view returns (StrategyConfig memory c) {
        c = _config(kindSolo, 1, 1, bytes32("solo"));
        c.releases[0] = _releaseId(kindSolo, 0, 1, address(solo), address(solo).codehash);
    }

    function _check(StrategyConfig memory c, address who, address hub) internal view {
        assertEq(hub, builder.memberAddress(who, _hash(c), 0));
        assertEq(Kernel(payable(hub)).owner(), who);
        assertEq(Kernel(payable(hub)).logic(), address(solo));
        assertEq(Kernel(payable(hub)).line(), builder.lineOf(kindSolo, 0));
        assertEq(usdc.balanceOf(hub), AMOUNT);
        assertEq(usdc.balanceOf(address(builder)), 0);
        // the hub alone was initialised, funded before its initialisation: no leg was called
        assertEq(rec.count(), 1);
        assertEq(rec.members(0), hub);
        assertEq(rec.balances(0), AMOUNT);
        MemberInit memory mi = MockSoloHubLogic(hub).memberInit();
        assertEq(keccak256(abi.encode(mi.members)), keccak256(abi.encode(_soloMembers())));
        assertEq(mi.addresses.length, 1);
        assertEq(mi.addresses[0], hub);
        assertEq(mi.index, 0);
        assertEq(mi.kind, kindSolo);
        assertEq(mi.profile, profileData);
        assertEq(mi.params, c.params[0]);
        assertEq(mi.amount, AMOUNT);
        assertEq(mi.group, GROUP);
        assertEq(MockSoloHubLogic(hub).runEpoch(), 1);
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    function test_one_member_kind_created_by_an_ecdsa_owner() public {
        StrategyConfig memory c = _soloConfig();
        OwnerMessages.Run memory r = _run(c, owner);
        assertEq(r.members.length, 0);
        uint256 before = usdc.balanceOf(owner);
        address hub = _createWith(c, AMOUNT, _permit(ownerPk, AMOUNT));
        _check(c, owner, hub);
        assertEq(usdc.balanceOf(owner), before - AMOUNT);
        assertEq(usdc.allowance(owner, address(builder)), 0);
    }

    function test_one_member_kind_created_by_an_erc1271_owner() public {
        MockWallet wallet = new MockWallet();
        usdc.mint(address(wallet), AMOUNT);
        wallet.exec(USDC, abi.encodeCall(MockUSDC.approve, (address(builder), AMOUNT)));
        StrategyConfig memory c = _soloConfig();
        OwnerMessages.Run memory r = _run(c, address(wallet));
        bytes memory ret = wallet.exec(address(builder), abi.encodeCall(Builder.create, (c, AMOUNT, r, _noPermit(), "")));
        _check(c, address(wallet), abi.decode(ret, (address)));
        assertEq(usdc.balanceOf(address(wallet)), 0);
    }

    function test_one_member_kind_refusals() public {
        StrategyConfig memory c = _soloConfig();
        // params or releases not one per member
        StrategyConfig memory bad = _soloConfig();
        bad.params = new bytes[](2);
        _expectCreateRevert(bad, IBuilder.BadConfig.selector);
        bad = _soloConfig();
        bad.releases = new bytes32[](2);
        _expectCreateRevert(bad, IBuilder.BadConfig.selector);
        bad.releases = new bytes32[](0);
        _expectCreateRevert(bad, IBuilder.BadConfig.selector);
        // a run naming a leg the kind does not have
        OwnerMessages.Run memory r = _run(c, owner);
        r.members = new OwnerMessages.RunMember[](1);
        r.members[0] = OwnerMessages.RunMember(ARB, address(0x1E6), 0);
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // the wrong run, or a passed deadline
        r = _run(c, owner);
        r.runEpoch = 2;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        r = _run(c, owner);
        r.deadline = _now() - 1;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // a signature not the owner's
        r = _run(c, owner);
        _approve(owner, AMOUNT);
        bytes memory sig = _createSig(0xDEAD, c, r);
        vm.prank(owner);
        vm.expectRevert(IBuilder.BadSignature.selector);
        builder.create(c, AMOUNT, r, _noPermit(), sig);
        // created on another chain than the hub's
        vm.chainId(HL);
        _expectCreateRevert(c, IBuilder.WrongChain.selector);
        vm.chainId(ARB);
        assertEq(_member(c, 0).code.length, 0);
    }

    /// No member of a kind of the hub alone is made by `createRemote`, on the hub's chain or elsewhere.
    function test_create_remote_refuses_a_one_member_kind() public {
        StrategyConfig memory c = _soloConfig();
        vm.expectRevert(IBuilder.WrongChain.selector);
        builder.createRemote(owner, c, 0);
        vm.expectRevert(IBuilder.BadConfig.selector);
        builder.createRemote(owner, c, 1);
        _create(c);
        uint64[3] memory others = [ETH, HL, ELSEWHERE];
        for (uint256 i; i < 3; ++i) {
            vm.chainId(others[i]);
            vm.expectRevert(IBuilder.WrongChain.selector);
            builder.createRemote(owner, c, 0);
            vm.expectRevert(IBuilder.BadConfig.selector);
            builder.createRemote(owner, c, 1);
        }
    }

    /// The first release's hub logic, listed as release `number` of member 0's line of `kind`.
    function _listRealHub(bytes32 kind, uint32 number) internal returns (bytes32 id) {
        HubFee fee = new HubFee(USDC);
        HubUnwind unwind = new HubUnwind(USDC);
        HubOwner om = new HubOwner(USDC);
        HubValue value = new HubValue(USDC, address(0));
        Hub real = new Hub(
            USDC,
            address(fee),
            address(fee).codehash,
            address(unwind),
            address(unwind).codehash,
            address(om),
            address(om).codehash,
            address(value),
            address(value).codehash
        );
        bytes memory data = abi.encode(number, address(real), address(real).codehash);
        id = _list(2, builder.lineOf(kind, 0), data);
    }

    /// The owner's creation of `c`, by permit, refused with `err` by the first release's logic: the owner's
    /// money, allowance and permit nonce as they were, no code at any member's address, no member
    /// initialised.
    function _expectRefusedWhole(StrategyConfig memory c, bytes4 err) internal {
        OwnerMessages.Run memory r = _run(c, owner);
        bytes memory sig = _createSig(ownerPk, c, r);
        Permit memory p = _permit(ownerPk, AMOUNT);
        uint256 before = usdc.balanceOf(owner);
        vm.prank(owner);
        vm.expectRevert(err);
        builder.create(c, AMOUNT, r, p, sig);
        assertEq(usdc.balanceOf(owner), before);
        assertEq(usdc.allowance(owner, address(builder)), 0);
        assertEq(usdc.nonces(owner), 0);
        for (uint256 i; i < c.params.length; ++i) {
            assertEq(_member(c, i).code.length, 0);
        }
        assertEq(rec.count(), 0);
    }

    /// A kind of the hub alone, on the first release's hub.
    function test_release_one_hub_refuses_a_one_member_kind() public {
        // the hub alone's line moves on to the first release's hub
        bytes32 id = _listRealHub(kindSolo, 2);
        StrategyConfig memory c = _config(kindSolo, 1, 1, bytes32("real"));
        c.releases[0] = id;
        _expectRefusedWhole(c, MemberState.BadLinks.selector);
    }

    /// A kind whose first member is not a hub: the builder creates it as named, and the first release's
    /// hub, named there, refuses a place of another type.
    function test_release_one_refuses_a_first_member_not_a_hub() public {
        KindMember[] memory m = new KindMember[](2);
        m[0] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, 3);
        m[1] = KindMember(MemberTypes.HYPERCORE, HL, 19);
        bytes32 kind = _listKind(m);
        _release(kind, 1, 1);
        StrategyConfig memory c = _config(kind, 2, 1, bytes32("first"));
        c.releases[0] = _listRealHub(kind, 1);
        _expectRefusedWhole(c, MemberState.WrongMember.selector);
    }

    /// A kind of six members, past the first release's five: the builder creates its local members, and
    /// the first release's hub refuses it.
    function test_release_one_refuses_six_members() public {
        KindMember[] memory m = new KindMember[](6);
        m[0] = _hub(ARB);
        m[1] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, 3);
        for (uint256 i = 2; i < 6; ++i) {
            m[i] = KindMember(MemberTypes.HYPERCORE, HL, uint32(19 + i));
        }
        bytes32 kind = _listKind(m);
        _release(kind, 1, 1);
        StrategyConfig memory c = _config(kind, 6, 1, bytes32("six"));
        c.releases[0] = _listRealHub(kind, 1);
        _expectRefusedWhole(c, MemberState.BadLinks.selector);
    }

    /// The same six members on the mock logics, which take any shape: the builder creates them.
    function test_builder_creates_six_members() public {
        KindMember[] memory m = new KindMember[](6);
        m[0] = _hub(ARB);
        for (uint256 i = 1; i < 6; ++i) {
            m[i] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, uint32(i));
        }
        bytes32 kind = _listKind(m);
        _listReleases(kind, 6, 1);
        StrategyConfig memory c = _config(kind, 6, 1, bytes32("six"));
        address hub = _create(c);
        assertEq(rec.count(), 6);
        assertEq(rec.members(5), hub);
        assertEq(MockMemberLogic(hub).memberInit().addresses.length, 6);
        assertEq(usdc.balanceOf(hub), AMOUNT);
    }

    // ── the kernel on a strategy of one member ───────────────────────────────────────────────────────

    function _transfer(address hub, address to, uint64 g) internal view returns (KernelMessages.Transfer memory t) {
        t.members = new KernelMessages.TransferMember[](1);
        t.members[0] = KernelMessages.TransferMember(ARB, hub, g);
        t.newOwner = to;
        t.deadline = _now() + 1 hours;
    }

    function _signTransfer(KernelMessages.Transfer memory t) internal view returns (bytes memory, bytes memory) {
        bytes32 d = OwnerSig.digest(KernelMessages.hash(t));
        return (_sign(ownerPk, d), _sign(NEW_PK, d));
    }

    function _expectTransferRevert(address hub, KernelMessages.Transfer memory t, bytes4 err) internal {
        (bytes memory a, bytes memory b) = _signTransfer(t);
        vm.expectRevert(err);
        Kernel(payable(hub)).transferOwner(t, a, b);
    }

    function test_one_member_ownership_transfer() public {
        address hub = _create(_soloConfig());
        Kernel k = Kernel(payable(hub));
        address next = vm.addr(NEW_PK);
        // malformed envelopes: a member too many, the member twice, the member missing
        KernelMessages.Transfer memory t = _transfer(hub, next, 0);
        KernelMessages.TransferMember[] memory two = new KernelMessages.TransferMember[](2);
        two[0] = t.members[0];
        two[1] = KernelMessages.TransferMember(HL, address(0x1E6), 0);
        t.members = two;
        _expectTransferRevert(hub, t, Kernel.NotWhole.selector);
        two[1] = two[0];
        t.members = two;
        _expectTransferRevert(hub, t, Kernel.NamedTwice.selector);
        t.members = new KernelMessages.TransferMember[](0);
        _expectTransferRevert(hub, t, Kernel.NotNamed.selector);
        // a later generation
        _expectTransferRevert(hub, _transfer(hub, next, 1), Kernel.StaleGeneration.selector);
        // the transfer naming no other member
        t = _transfer(hub, next, 0);
        (bytes memory a, bytes memory b) = _signTransfer(t);
        vm.prank(address(0xBEEF));
        k.transferOwner(t, a, b);
        assertEq(k.owner(), next);
        assertEq(k.generation(), 1);
        assertEq(MockSoloHubLogic(hub).transfers(), 1);
        // replayed: the generation moved
        vm.expectRevert(Kernel.StaleGeneration.selector);
        k.transferOwner(t, a, b);
    }

    function test_one_member_stops() public {
        address hub = _create(_soloConfig());
        Kernel k = Kernel(payable(hub));
        // the owner's signed Stop, relayed by anyone, then replayed
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](1);
        s.items[0] = KernelMessages.StopItem(ARB, hub, 1, 0, 0);
        s.deadline = _now() + 1 hours;
        bytes memory sig = _sign(ownerPk, OwnerSig.digest(KernelMessages.hash(s)));
        vm.prank(address(0xBEEF));
        k.ownerStopSigned(s, sig);
        assertEq(MockSoloHubLogic(hub).stopCount(), 1);
        vm.expectRevert(Kernel.StaleStop.selector);
        k.ownerStopSigned(s, sig);
        // the owner's own Stop; anyone else's call is refused
        vm.prank(address(0xBEEF));
        vm.expectRevert(Kernel.NotOwner.selector);
        k.ownerStop();
        vm.prank(owner);
        k.ownerStop();
        assertEq(MockSoloHubLogic(hub).stopCount(), 2);
    }

    function test_one_member_upgrade() public {
        address hub = _create(_soloConfig());
        Kernel k = Kernel(payable(hub));
        MockSoloHubLogic next = new MockSoloHubLogic(rec, USDC);
        bytes32 release = _list(2, builder.lineOf(kindSolo, 0), abi.encode(uint32(2), address(next), address(next).codehash));
        vm.prank(address(0xBEEF));
        vm.expectRevert(Kernel.NotOwner.selector);
        k.upgrade(release);
        vm.prank(owner);
        k.upgrade(release);
        assertEq(k.number(), 2);
        assertEq(k.logic(), address(next));
        assertEq(MockSoloHubLogic(hub).upgradedFrom(), 1);
        assertEq(MockSoloHubLogic(hub).stopCount(), 0);
        assertEq(usdc.balanceOf(hub), AMOUNT);
    }
}
