// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Builder} from "../../src/builder/Builder.sol";
import {IBuilder} from "../../src/builder/IBuilder.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {ProxyInitCode} from "../../src/ProxyInitCode.sol";
import {KindMember, MemberInit, MemberTypes, Permit, Sides, StrategyConfig} from "../../src/Types.sol";
import {MockMemberLogic, MockUSDC, MockWallet} from "./BuilderMocks.sol";
import {BuilderWorld} from "./BuilderWorld.sol";

/*
 * The builder on any hub chain: kinds with their hub on Arbitrum and on HyperEVM, `create` on the hub's
 * chain only, `createRemote` on every other chain of the kind, the creation's run relayed to each local
 * leg, and the hub funded in the token its named logic answers.
 */
contract BuilderTest is BuilderWorld {
    // ── addresses and the proxy ──────────────────────────────────────────────────────────────────────

    function test_member_address_formula() public {
        assertEq(keccak256(ProxyInitCode.INIT_CODE), ProxyInitCode.HASH);
        StrategyConfig memory c = _arbConfig();
        bytes32 h = _hash(c);
        assertEq(builder.configHashOf(c), h);
        for (uint256 i = 0; i < 3; ++i) {
            bytes32 salt = keccak256(abi.encode(owner, h, i));
            address expected = vm.computeCreate2Address(salt, ProxyInitCode.HASH, address(builder));
            assertEq(builder.memberAddress(owner, h, i), expected);
        }
        address hubAt = builder.memberAddress(owner, h, 0);
        bytes32 release = reg.newest(builder.lineOf(kindArb, 0));
        _approve(owner, AMOUNT);
        vm.expectEmit(true, true, true, true, address(builder));
        emit IBuilder.MemberCreated(hubAt, owner, h, 0, release);
        address hub = _createWith(c, AMOUNT, _noPermit());
        assertEq(hub, hubAt);
        assertGt(hub.code.length, 0);
        assertGt(builder.memberAddress(owner, h, 1).code.length, 0);
    }

    function test_line_rule() public view {
        assertEq(builder.lineOf(kindArb, 1), keccak256(abi.encode(kindArb, uint256(1))));
    }

    function test_proxy_points_at_kernel() public {
        StrategyConfig memory c = _arbConfig();
        address hub = _create(c);
        address leg = _member(c, 1);
        vm.expectRevert(IBuilder.NoKernel.selector);
        builder.proxyImplementation();
        for (uint256 i = 0; i < 2; ++i) {
            address mbr = i == 0 ? hub : leg;
            assertEq(address(uint160(uint256(vm.load(mbr, IMPL_SLOT)))), address(kernel));
            assertEq(Kernel(payable(mbr)).owner(), owner);
            assertEq(Kernel(payable(mbr)).registry(), address(reg));
            assertEq(Kernel(payable(mbr)).line(), builder.lineOf(kindArb, i));
            assertEq(Kernel(payable(mbr)).number(), 1);
            assertEq(Kernel(payable(mbr)).logic(), address(logic));
        }
    }

    // ── create: the hub's chain ──────────────────────────────────────────────────────────────────────

    /// A kind whose hub is on HyperEVM is created there: its hub and the leg beside it, initialised in
    /// order (the leg, then the hub, funded before its initialisation); the Arbitrum leg waits.
    function test_create_on_hyperevm_inits_locals_in_order() public {
        vm.chainId(HL);
        StrategyConfig memory c = _hlConfig();
        address hub = _create(c);
        address leg = _member(c, 1);
        assertEq(rec.count(), 2);
        assertEq(rec.members(0), leg);
        assertEq(rec.balances(0), 0);
        assertEq(rec.members(1), hub);
        assertEq(rec.balances(1), AMOUNT); // funded before its initialisation
        MemberInit memory h = _init(hub);
        assertEq(h.amount, AMOUNT);
        assertEq(h.group, GROUP);
        assertEq(h.index, 0);
        assertEq(h.kind, kindHl);
        assertEq(h.profile, profileData);
        assertEq(h.params, c.params[0]);
        MemberInit memory l = _init(leg);
        assertEq(l.amount, 0);
        assertEq(l.group, 0);
        assertEq(l.index, 1);
        assertEq(l.params, c.params[1]);
        assertEq(l.members.length, 3);
        assertEq(l.members[2].chainId, ARB);
        assertEq(_member(c, 2).code.length, 0); // the remote leg waits
    }

    /// `create` runs only on the hub's chain: no chain is special, Ethereum included.
    function test_create_only_on_the_hubs_chain() public {
        uint64[3] memory others = [ETH, HL, ELSEWHERE];
        for (uint256 i; i < 3; ++i) {
            vm.chainId(others[i]);
            _expectCreateRevert(_arbConfig(), IBuilder.WrongChain.selector);
            _expectCreateRevert(_spreadConfig(), IBuilder.WrongChain.selector);
        }
        others = [ETH, ARB, ELSEWHERE];
        for (uint256 i; i < 3; ++i) {
            vm.chainId(others[i]);
            _expectCreateRevert(_hlConfig(), IBuilder.WrongChain.selector);
        }
        vm.chainId(ARB);
        assertEq(Kernel(payable(_create(_arbConfig()))).owner(), owner);
        vm.chainId(HL);
        assertEq(Kernel(payable(_create(_hlConfig()))).owner(), owner);
    }

    /// Each leg made by the creation records run 1 in the run's group, by the relayed signed run; the hub
    /// records no run of a leg's.
    function test_create_records_the_run_at_each_local_leg() public {
        KindMember[] memory m = new KindMember[](4);
        m[0] = _hub(ARB);
        m[1] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, 3);
        m[2] = KindMember(MemberTypes.HYPERCORE, ARB, 3);
        m[3] = KindMember(MemberTypes.HYPERCORE, HL, 19);
        bytes32 kind = _listKind(m);
        _listReleases(kind, 4, 1);
        StrategyConfig memory c = _config(kind, 4, 1, bytes32("t"));
        address hub = _create(c);
        for (uint256 i = 1; i < 3; ++i) {
            MockMemberLogic leg = MockMemberLogic(_member(c, i));
            assertEq(leg.runsRecorded(), 1);
            assertEq(leg.recordedEpoch(), 1);
            assertEq(leg.recordedGroup(), GROUP);
        }
        assertEq(MockMemberLogic(hub).runsRecorded(), 0);
        assertEq(_member(c, 3).code.length, 0);
    }

    // ── create: funding ──────────────────────────────────────────────────────────────────────────────

    function test_create_funds_hub() public {
        StrategyConfig memory c = _arbConfig();
        Permit memory p = _permit(ownerPk, AMOUNT); // the permit alone, no prior approval
        uint256 before = usdc.balanceOf(owner);
        address hub = _createWith(c, AMOUNT, p);
        assertEq(usdc.balanceOf(hub), AMOUNT);
        assertEq(usdc.balanceOf(owner), before - AMOUNT);
        assertEq(usdc.balanceOf(address(builder)), 0);
        assertEq(usdc.allowance(owner, address(builder)), 0);
    }

    function test_create_permit_frontrun() public {
        StrategyConfig memory c = _arbConfig();
        Permit memory p = _permit(ownerPk, AMOUNT);
        vm.prank(address(0xBAD));
        usdc.permit(owner, address(builder), AMOUNT, p.deadline, p.v, p.r, p.s);
        address hub = _createWith(c, AMOUNT, p);
        assertEq(usdc.balanceOf(hub), AMOUNT);
    }

    function test_create_without_allowance_reverts() public {
        StrategyConfig memory c = _arbConfig();
        OwnerMessages.Run memory r = _run(c, owner);
        bytes memory sig = _createSig(ownerPk, c, r);
        vm.prank(owner);
        vm.expectRevert();
        builder.create(c, AMOUNT, r, _noPermit(), sig);
        // a permit for less than the amount
        Permit memory p = _permit(ownerPk, AMOUNT - 1);
        vm.prank(owner);
        vm.expectRevert();
        builder.create(c, AMOUNT, r, p, sig);
        assertEq(_member(c, 0).code.length, 0);
    }

    /// The hub is funded in the token its named logic answers, not in a token the builder knows.
    function test_create_funds_in_the_releases_token() public {
        MockUSDC other = new MockUSDC();
        other.mint(owner, AMOUNT);
        vm.prank(owner);
        other.approve(address(builder), AMOUNT);
        MockMemberLogic otherLogic = new MockMemberLogic(rec, address(other));
        bytes memory v = abi.encode(uint32(2), address(otherLogic), address(otherLogic).codehash);
        bytes32 hubRelease = _list(2, builder.lineOf(kindArb, 0), v);
        StrategyConfig memory c = _arbConfig();
        c.releases[0] = hubRelease;
        uint256 usdcBefore = usdc.balanceOf(owner);
        address hub = _createWith(c, AMOUNT, _noPermit());
        assertEq(other.balanceOf(hub), AMOUNT);
        assertEq(other.balanceOf(owner), 0);
        assertEq(usdc.balanceOf(hub), 0);
        assertEq(usdc.balanceOf(owner), usdcBefore);
        assertEq(Kernel(payable(hub)).logic(), address(otherLogic));
    }

    /// A hub release whose logic's code is not its listed hash: the kernel refuses it at the hub's
    /// initialisation, and the whole creation reverts.
    function test_create_refuses_a_hub_logic_whose_code_differs() public {
        bytes memory v = abi.encode(uint32(2), address(logic), keccak256("other code"));
        bytes32 hubRelease = _list(2, builder.lineOf(kindArb, 0), v);
        StrategyConfig memory c = _arbConfig();
        c.releases[0] = hubRelease;
        _expectCreateRevert(c, Kernel.CodeChanged.selector);
        assertEq(_member(c, 1).code.length, 0);
    }

    // ── create: the run ──────────────────────────────────────────────────────────────────────────────

    /// The creation's run must be run 1 of this strategy, naming every leg in the kind's order on its chain
    /// at generation 0, within its deadline; each refusal is signed by the owner, so only the run fails.
    function test_create_refuses_a_bad_run() public {
        StrategyConfig memory c = _spreadConfig();
        OwnerMessages.Run memory r;
        uint64[2] memory epochs = [uint64(0), 2];
        for (uint256 i; i < 2; ++i) {
            r = _run(c, owner);
            r.runEpoch = epochs[i];
            _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        }
        r = _run(c, owner);
        r.deadline = _now() - 1;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // another owner's strategy of the same configuration
        r = _run(c, address(0xCAFE));
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // a leg missing, a leg too many, the legs out of order
        r = _run(c, owner);
        OwnerMessages.RunMember[] memory one = new OwnerMessages.RunMember[](1);
        one[0] = r.members[0];
        r.members = one;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        r = _run(c, owner);
        OwnerMessages.RunMember[] memory three = new OwnerMessages.RunMember[](3);
        (three[0], three[1], three[2]) = (r.members[0], r.members[1], r.members[1]);
        r.members = three;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        r = _run(c, owner);
        (r.members[0], r.members[1]) = (r.members[1], r.members[0]);
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // an item's chain, address or generation
        r = _run(c, owner);
        r.members[1].chainId = ARB;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        r = _run(c, owner);
        r.members[0].member = address(0xB0);
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        r = _run(c, owner);
        r.members[1].generation = 1;
        _expectCreateRevert(c, r, IBuilder.BadRun.selector);
        // the deadline now is accepted
        r = _run(c, owner);
        r.deadline = _now();
        _approve(owner, AMOUNT);
        bytes memory sig = _createSig(ownerPk, c, r);
        vm.prank(owner);
        builder.create(c, AMOUNT, r, _noPermit(), sig);
    }

    // ── create: the listings ─────────────────────────────────────────────────────────────────────────

    function test_create_refuses_not_newest() public {
        // a release no line lists
        _expectCreateRevert(_config(kindArb, 2, 2, bytes32("e")), IBuilder.NotListed.selector);
        // the leg's line moves on to 2: the leg's named release 1 is no longer its line's newest, and the
        // hub's line has no release 2
        _release(kindArb, 1, 2);
        _expectCreateRevert(_config(kindArb, 2, 1, bytes32("e")), IBuilder.NotNewest.selector);
        _expectCreateRevert(_config(kindArb, 2, 2, bytes32("e")), IBuilder.NotListed.selector);
        // the hub's named release retired
        _retire(reg.newest(builder.lineOf(kindSpread, 0)));
        _expectCreateRevert(_spreadConfig(), IBuilder.NotListed.selector);
    }

    function test_create_refuses_a_release_of_another_line_or_category() public {
        StrategyConfig memory c = _arbConfig();
        c.releases[1] = c.releases[0]; // the hub's release named for the leg
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        c = _arbConfig();
        c.releases[1] = kindArb;
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        // one release per member
        c = _arbConfig();
        c.releases = new bytes32[](1);
        _expectCreateRevert(c, IBuilder.BadConfig.selector);
        c.releases = new bytes32[](3);
        _expectCreateRevert(c, IBuilder.BadConfig.selector);
    }

    function test_create_refuses_release_zero() public {
        // a line whose newest release is number 0: its member could not hear a bridged Stop
        _listReleases(kindArb, 2, 0);
        _expectCreateRevert(_config(kindArb, 2, 0, bytes32("z")), IBuilder.NotNewest.selector);
    }

    function test_create_refuses_closed_kind_or_profile() public {
        _retire(kindArb);
        _expectCreateRevert(_arbConfig(), IBuilder.NotListed.selector);
        _retire(profile);
        _expectCreateRevert(_spreadConfig(), IBuilder.NotListed.selector);
    }

    function test_create_refuses_unlisted_or_miscategorised() public {
        // a kind never listed
        bytes32 pending = keccak256(abi.encode(uint8(1), bytes32(0), abi.encode(_arbMembers(), uint256(1))));
        _expectCreateRevert(_config(pending, 2, 1, bytes32("e")), IBuilder.NotListed.selector);
        // a profile id naming the kind entry, and a kind id naming the profile entry
        StrategyConfig memory c = _arbConfig();
        c.profile = kindArb;
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        c = _arbConfig();
        c.kind = profile;
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        // a kind listed on another line than the zero line
        bytes32 offLine = _list(1, bytes32(uint256(1)), abi.encode(_arbMembers()));
        _expectCreateRevert(_config(offLine, 2, 1, bytes32("e")), IBuilder.NotListed.selector);
    }

    function test_create_refuses_other_builder() public {
        StrategyConfig memory c = _arbConfig();
        c.builder = address(0xB11D);
        _expectCreateRevert(c, IBuilder.BadConfig.selector);
    }

    /// The builder refuses only a kind of no member or of more members than a byte indexes; every other
    /// rule of a kind's shape is its logics' (`BuilderShapesTest`).
    function test_create_refuses_bad_kind() public {
        KindMember[] memory m = new KindMember[](0);
        _expectCreateRevert(_config(_listKind(m), 0, 1, bytes32("e")), IBuilder.BadConfig.selector);
        m = new KindMember[](257);
        m[0] = _hub(ARB);
        for (uint256 i = 1; i < 257; ++i) {
            m[i] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, uint32(i));
        }
        _expectCreateRevert(_config(_listKind(m), 257, 1, bytes32("e")), IBuilder.BadConfig.selector);
        // params not one per member
        _expectCreateRevert(_config(kindArb, 1, 1, bytes32("e")), IBuilder.BadConfig.selector);
        _expectCreateRevert(_config(kindArb, 3, 1, bytes32("e")), IBuilder.BadConfig.selector);
    }

    function test_create_twice_reverts() public {
        StrategyConfig memory c = _arbConfig();
        _create(c);
        _expectCreateRevert(c, IBuilder.AlreadyCreated.selector);
    }

    // ── create: the owner's signature ────────────────────────────────────────────────────────────────

    /// A kind with a member off its hub's chain takes only the owner's ECDSA signature of its creation.
    function test_multichain_kind_needs_ecdsa() public {
        StrategyConfig memory c = _spreadConfig();
        OwnerMessages.Run memory r = _run(c, owner);
        _approve(owner, AMOUNT);
        bytes[4] memory bad = [
            bytes(""),
            _createSig(0xDEAD, c, r),
            // the owner's signature over another configuration, and over another run
            _createSig(ownerPk, _config(kindSpread, 3, 1, bytes32("x")), r),
            _createSig(ownerPk, c, _run(c, address(0xCAFE)))
        ];
        for (uint256 i; i < 4; ++i) {
            vm.prank(owner);
            vm.expectRevert(IBuilder.BadSignature.selector);
            builder.create(c, AMOUNT, r, _noPermit(), bad[i]);
        }
        vm.prank(owner);
        address hub = builder.create(c, AMOUNT, r, _noPermit(), _createSig(ownerPk, c, r));
        assertEq(Kernel(payable(hub)).owner(), owner);
    }

    function test_contract_owner_multichain_kind_refused() public {
        MockWallet wallet = new MockWallet();
        usdc.mint(address(wallet), AMOUNT);
        wallet.exec(USDC, abi.encodeCall(MockUSDC.approve, (address(builder), AMOUNT)));
        StrategyConfig memory c = _spreadConfig();
        OwnerMessages.Run memory r = _run(c, address(wallet));
        bytes[2] memory sigs = [bytes(""), _createSig(ownerPk, c, r)];
        for (uint256 i = 0; i < 2; ++i) {
            vm.expectRevert(IBuilder.BadSignature.selector);
            wallet.exec(address(builder), abi.encodeCall(Builder.create, (c, AMOUNT, r, _noPermit(), sigs[i])));
        }
    }

    /// A kind on one chain takes the owner's ERC-1271 signature there, here on Arbitrum: the wallet owns
    /// every member, and the leg beside the hub checks the same signature itself.
    function test_contract_owner_one_chain_kind_on_arbitrum() public {
        MockWallet wallet = new MockWallet();
        usdc.mint(address(wallet), AMOUNT);
        wallet.exec(USDC, abi.encodeCall(MockUSDC.approve, (address(builder), AMOUNT)));
        StrategyConfig memory c = _arbConfig();
        OwnerMessages.Run memory r = _run(c, address(wallet));
        bytes memory ret = wallet.exec(address(builder), abi.encodeCall(Builder.create, (c, AMOUNT, r, _noPermit(), "")));
        address hub = abi.decode(ret, (address));
        assertEq(hub, builder.memberAddress(address(wallet), _hash(c), 0));
        assertEq(Kernel(payable(hub)).owner(), address(wallet));
        assertEq(usdc.balanceOf(hub), AMOUNT);
        MockMemberLogic leg = MockMemberLogic(builder.memberAddress(address(wallet), _hash(c), 1));
        assertEq(leg.recordedEpoch(), 1);
        assertEq(leg.recordedGroup(), GROUP);
    }

    /// A kind on one chain still needs the owner's signature: none, or another key's, is refused.
    function test_one_chain_kind_needs_the_owners_signature() public {
        StrategyConfig memory c = _arbConfig();
        OwnerMessages.Run memory r = _run(c, owner);
        _approve(owner, AMOUNT);
        bytes[2] memory bad = [bytes(""), _createSig(0xDEAD, c, r)];
        for (uint256 i; i < 2; ++i) {
            vm.prank(owner);
            vm.expectRevert(IBuilder.BadSignature.selector);
            builder.create(c, AMOUNT, r, _noPermit(), bad[i]);
        }
    }

    // ── createRemote ─────────────────────────────────────────────────────────────────────────────────

    /// A kind whose hub is on Arbitrum: its Ethereum and HyperEVM members are made by `createRemote`, which
    /// is refused on the hub's chain and on a chain without a member.
    function test_create_remote_on_every_other_chain() public {
        StrategyConfig memory c = _spreadConfig();
        _create(c);
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert(IBuilder.WrongChain.selector);
            builder.createRemote(owner, c, i);
        }
        vm.chainId(ELSEWHERE);
        vm.expectRevert(IBuilder.WrongChain.selector);
        builder.createRemote(owner, c, 1);
        uint64[2] memory chains = [ETH, HL];
        for (uint256 k; k < 2; ++k) {
            vm.chainId(chains[k]);
            // the hub, the other chain's member and an index past the kind are refused
            vm.expectRevert(IBuilder.WrongChain.selector);
            builder.createRemote(owner, c, 0);
            vm.expectRevert(IBuilder.WrongChain.selector);
            builder.createRemote(owner, c, 2 - k);
            vm.expectRevert(IBuilder.BadConfig.selector);
            builder.createRemote(owner, c, 3);
            address made = builder.createRemote(owner, c, k + 1);
            assertEq(made, _member(c, k + 1));
            assertEq(Kernel(payable(made)).owner(), owner);
            assertEq(Kernel(payable(made)).number(), 1);
            assertEq(Kernel(payable(made)).line(), builder.lineOf(kindSpread, k + 1));
            MemberInit memory r = _init(made);
            assertEq(r.index, k + 1);
            assertEq(r.amount, 0);
            assertEq(r.group, 0);
            assertEq(r.params, c.params[k + 1]);
            vm.expectRevert(IBuilder.AlreadyCreated.selector);
            builder.createRemote(owner, c, k + 1);
        }
    }

    /// A leg made by `createRemote` records no run: the creation's run and signature are relayed to it
    /// afterwards, as they were to the legs beside the hub.
    function test_create_remote_then_the_relayed_run() public {
        StrategyConfig memory c = _hlConfig();
        vm.chainId(HL);
        OwnerMessages.Run memory r = _run(c, owner);
        bytes memory sig = _createSig(ownerPk, c, r);
        _approve(owner, AMOUNT);
        vm.prank(owner);
        builder.create(c, AMOUNT, r, _noPermit(), sig);
        vm.chainId(ARB);
        MockMemberLogic leg = MockMemberLogic(builder.createRemote(owner, c, 2));
        assertEq(leg.runsRecorded(), 0);
        vm.prank(address(0xBEEF));
        leg.recordRun(r, _hash(c), sig);
        assertEq(leg.recordedEpoch(), 1);
        assertEq(leg.recordedGroup(), GROUP);
    }

    /// A release listed on the remote member's line after the hub's creation changes nothing: the
    /// remote member is created on the release its configuration names.
    function test_create_remote_creates_the_named_release() public {
        StrategyConfig memory c = _spreadConfig();
        _create(c);
        _release(kindSpread, 2, 2);
        vm.chainId(HL);
        address made = builder.createRemote(owner, c, 2);
        assertEq(Kernel(payable(made)).number(), 1, "the named release");
        // a configuration naming a release its line does not list
        vm.expectRevert(IBuilder.NotListed.selector);
        builder.createRemote(owner, _config(kindSpread, 3, 3, bytes32("a")), 2);
    }

    /// A remote member's named release retired before `createRemote`: the member cannot be created.
    function test_create_remote_refuses_a_retired_release() public {
        StrategyConfig memory c = _spreadConfig();
        _create(c);
        _release(kindSpread, 2, 2);
        _retire(c.releases[2]);
        vm.chainId(HL);
        vm.expectRevert(IBuilder.NotListed.selector);
        builder.createRemote(owner, c, 2);
    }

    function test_create_remote_refuses_release_zero() public {
        StrategyConfig memory c = _spreadConfig();
        _create(c);
        _release(kindSpread, 2, 0);
        vm.chainId(HL);
        StrategyConfig memory zero = _config(kindSpread, 3, 0, bytes32("z"));
        vm.expectRevert(IBuilder.NotNewest.selector);
        builder.createRemote(owner, zero, 2);
    }

    function test_create_remote_after_retire() public {
        StrategyConfig memory c = _spreadConfig();
        _create(c);
        _retire(kindSpread);
        _retire(profile);
        vm.chainId(ETH);
        address made = builder.createRemote(owner, c, 1);
        assertEq(Kernel(payable(made)).owner(), owner);
    }

    function test_create_remote_refuses_unlisted() public {
        bytes32 pending = keccak256(abi.encode(uint8(1), bytes32(0), abi.encode(_spreadMembers(), uint256(1))));
        vm.chainId(HL);
        vm.expectRevert(IBuilder.NotListed.selector);
        builder.createRemote(owner, _config(pending, 3, 1, bytes32("r")), 2);
    }

    function test_create_remote_refuses_zero_owner_or_other_builder() public {
        vm.chainId(HL);
        vm.expectRevert(Kernel.NotOwner.selector);
        builder.createRemote(address(0), _spreadConfig(), 2);
        StrategyConfig memory c = _spreadConfig();
        c.builder = address(0xB11D);
        vm.expectRevert(IBuilder.BadConfig.selector);
        builder.createRemote(owner, c, 2);
    }

    function test_member_init_links() public {
        StrategyConfig memory c = _spreadConfig();
        address hub = _create(c);
        vm.chainId(ETH);
        address eth = builder.createRemote(owner, c, 1);
        vm.chainId(HL);
        address hl = builder.createRemote(owner, c, 2);
        bytes32 h = _hash(c);
        address[3] memory all =
            [builder.memberAddress(owner, h, 0), builder.memberAddress(owner, h, 1), builder.memberAddress(owner, h, 2)];
        address[3] memory each = [hub, eth, hl];
        for (uint256 j = 0; j < 3; ++j) {
            MemberInit memory mi = _init(each[j]);
            assertEq(mi.addresses.length, 3);
            for (uint256 i = 0; i < 3; ++i) {
                assertEq(mi.addresses[i], all[i]);
            }
            assertEq(keccak256(abi.encode(mi.members)), keccak256(abi.encode(_spreadMembers())));
        }
    }
}
