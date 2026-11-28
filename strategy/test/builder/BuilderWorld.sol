// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Builder} from "../../src/builder/Builder.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelLine} from "../../src/lib/KernelLine.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {
    KindMember, MemberInit, MemberTypes, Permit, PricePin, Profile, Profiles, Sides, Section, StrategyConfig
} from "../../src/Types.sol";
import {InitRecorder, MockMemberLogic, MockUSDC} from "./BuilderMocks.sol";

/*
 * The builder's unit world, one registry for every chain id: kinds with their hub on Arbitrum (one on one
 * chain, one spread over three) and on HyperEVM, every member's release the mock logic, the owner's
 * creation signed here independently of the contracts.
 */
abstract contract BuilderWorld is Test {
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint64 internal constant ETH = 1;
    uint64 internal constant ARB = 42161;
    uint64 internal constant HL = 999;
    uint64 internal constant ELSEWHERE = 10;
    uint64 internal constant GROUP = 3;
    uint256 internal constant AMOUNT = 1_000e6;

    Registry internal reg;
    Kernel internal kernel;
    Builder internal builder;
    InitRecorder internal rec;
    MockMemberLogic internal logic;
    MockUSDC internal usdc = MockUSDC(USDC);

    address internal admin = address(0xA11CE);
    uint256 internal ownerPk = 0xB0B;
    address internal owner;

    bytes32 internal kindArb; // the hub and an AAVE leg on Arbitrum: one chain
    bytes32 internal kindSpread; // the hub on Arbitrum, an AAVE leg on Ethereum, a Hyperliquid leg on HyperEVM
    bytes32 internal kindHl; // the hub and a Hyperliquid leg on HyperEVM, an AAVE leg on Arbitrum
    mapping(bytes32 => KindMember[]) internal shapeOf;
    bytes internal profileData;
    bytes32 internal profile;
    bytes32 internal kernelRelease; // kernel release 1, the kernel line's newest

    function setUp() public virtual {
        vm.chainId(ARB);
        vm.warp(1_000_000);
        owner = vm.addr(ownerPk);
        reg = new Registry(admin);
        kernel = new Kernel();
        builder = new Builder(address(reg));
        rec = new InitRecorder();
        logic = new MockMemberLogic(rec, USDC);
        vm.etch(USDC, address(new MockUSDC()).code);
        usdc.mint(owner, 10 * AMOUNT);
        kernelRelease = _kernelRelease(1, address(kernel));
        vm.prank(admin);
        reg.setExecutionKey(GROUP, address(0xE7EC));

        kindArb = _listKind(_arbMembers());
        kindSpread = _listKind(_spreadMembers());
        kindHl = _listKind(_hlMembers());
        _listReleases(kindArb, 2, 1);
        _listReleases(kindSpread, 3, 1);
        _listReleases(kindHl, 3, 1);
        profileData = abi.encode(_profile());
        profile = _list(3, bytes32(0), profileData);
    }

    // ── fixtures ─────────────────────────────────────────────────────────────────────────────────────

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _list(uint8 cat, bytes32 line, bytes memory data) internal returns (bytes32 id) {
        vm.prank(admin);
        id = reg.list(cat, line, data);
    }

    function _retire(bytes32 id) internal {
        vm.prank(admin);
        reg.retire(id);
    }

    /// Lists `k` as kernel release `n` on the kernel line.
    function _kernelRelease(uint32 n, address k) internal returns (bytes32) {
        return _list(2, KernelLine.LINE, abi.encode(n, k, k.codehash));
    }

    function _listKind(KindMember[] memory members) internal returns (bytes32 id) {
        id = _list(1, bytes32(0), abi.encode(members));
        for (uint256 i; i < members.length; ++i) {
            shapeOf[id].push(members[i]);
        }
    }

    function _release(bytes32 kind, uint256 index, uint32 n) internal returns (bytes32) {
        return _list(2, builder.lineOf(kind, index), abi.encode(n, address(logic), address(logic).codehash));
    }

    function _listReleases(bytes32 kind, uint256 count, uint32 n) internal {
        for (uint256 i = 0; i < count; ++i) {
            _release(kind, i, n);
        }
    }

    function _hub(uint64 chainId) internal pure returns (KindMember memory) {
        return KindMember(MemberTypes.HUB, chainId, 0);
    }

    function _arbMembers() internal pure returns (KindMember[] memory m) {
        m = new KindMember[](2);
        m[0] = _hub(ARB);
        m[1] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, 3);
    }

    function _spreadMembers() internal pure returns (KindMember[] memory m) {
        m = new KindMember[](3);
        m[0] = _hub(ARB);
        m[1] = KindMember(MemberTypes.AAVE_V3_ETHEREUM, ETH, 0);
        m[2] = KindMember(MemberTypes.HYPERCORE, HL, 19);
    }

    function _hlMembers() internal pure returns (KindMember[] memory m) {
        m = new KindMember[](3);
        m[0] = _hub(HL);
        m[1] = KindMember(MemberTypes.HYPERCORE, HL, 19);
        m[2] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, ARB, 3);
    }

    function _profile() internal pure returns (Profile memory p) {
        p.underlying = bytes32("BTC");
        p.pins[0] = PricePin(bytes32("asset"), 1, address(0xFEED), address(0), 3600);
        p.sections = new Section[](1);
        p.sections[0] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(bytes32("BTC")), hex"01");
    }

    function _config(bytes32 kind, uint256 members, uint32 release, bytes32 salt)
        internal
        view
        returns (StrategyConfig memory c)
    {
        c.builder = address(builder);
        c.salt = salt;
        c.kind = kind;
        c.profile = profile;
        c.params = new bytes[](members);
        c.releases = new bytes32[](members);
        c.kernels = new bytes32[](members);
        for (uint256 i = 0; i < members; ++i) {
            c.kernels[i] = kernelRelease;
            c.params[i] = abi.encode(100 + i);
            c.releases[i] = _releaseId(kind, i, release, address(logic), address(logic).codehash);
        }
    }

    /// The id of release `n` of `l` (listed with `codeHash`) on member `index`'s line of `kind`, listed or
    /// not.
    function _releaseId(bytes32 kind, uint256 index, uint32 n, address l, bytes32 codeHash)
        internal
        pure
        returns (bytes32)
    {
        // the line by its rule (`test_line_rule`), not by a call: a config is built between an expected
        // revert and the call it names
        return keccak256(abi.encode(uint8(2), keccak256(abi.encode(kind, index)), abi.encode(n, l, codeHash)));
    }

    function _arbConfig() internal view returns (StrategyConfig memory) {
        return _config(kindArb, 2, 1, bytes32("a"));
    }

    function _spreadConfig() internal view returns (StrategyConfig memory) {
        return _config(kindSpread, 3, 1, bytes32("s"));
    }

    function _hlConfig() internal view returns (StrategyConfig memory) {
        return _config(kindHl, 3, 1, bytes32("h"));
    }

    function _hash(StrategyConfig memory c) internal pure returns (bytes32) {
        return keccak256(abi.encode(c));
    }

    function _sign(uint256 pk, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    /// `who`'s run 1 of `c` in `GROUP`: every leg of its kind in order, at generation 0.
    function _run(StrategyConfig memory c, address who) internal view returns (OwnerMessages.Run memory r) {
        KindMember[] storage km = shapeOf[c.kind];
        bytes32 h = _hash(c);
        r.members = new OwnerMessages.RunMember[](km.length == 0 ? 0 : km.length - 1);
        for (uint256 i = 1; i < km.length; ++i) {
            r.members[i - 1] = OwnerMessages.RunMember(km[i].chainId, builder.memberAddress(who, h, i), 0);
        }
        r.runEpoch = 1;
        r.group = GROUP;
        r.deadline = _now() + 1 hours;
    }

    /// The owner's signature of `Create(configHash, run)`, hashed here independently of the contracts.
    function _createSig(uint256 pk, StrategyConfig memory c, OwnerMessages.Run memory r)
        internal
        pure
        returns (bytes memory)
    {
        bytes32 domain = keccak256(
            abi.encode(keccak256("EIP712Domain(string name,string version)"), keccak256("DLTX Owner"), keccak256("1"))
        );
        bytes32[] memory items = new bytes32[](r.members.length);
        for (uint256 i; i < items.length; ++i) {
            items[i] = keccak256(
                abi.encode(
                    keccak256("RunMember(uint256 chainId,address member,uint64 generation)"),
                    r.members[i].chainId,
                    r.members[i].member,
                    r.members[i].generation
                )
            );
        }
        string memory runType =
            "Run(RunMember[] members,uint64 runEpoch,uint64 group,uint256 deadline)RunMember(uint256 chainId,address member,uint64 generation)";
        bytes32 run = keccak256(
            abi.encode(keccak256(bytes(runType)), keccak256(abi.encodePacked(items)), r.runEpoch, r.group, r.deadline)
        );
        bytes32 s =
            keccak256(abi.encode(keccak256(bytes(string.concat("Create(bytes32 configHash,Run run)", runType))), _hash(c), run));
        return _sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, s)));
    }

    function _permit(uint256 pk, uint256 value) internal view returns (Permit memory p) {
        address o = vm.addr(pk);
        uint256 deadline = _now() + 1 hours;
        bytes32 s = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                o,
                address(builder),
                value,
                usdc.nonces(o),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 ss) =
            vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", usdc.DOMAIN_SEPARATOR(), s)));
        p = Permit(deadline, v, r, ss);
    }

    function _noPermit() internal pure returns (Permit memory) {
        return Permit(0, 0, bytes32(0), bytes32(0));
    }

    function _approve(address who, uint256 value) internal {
        vm.prank(who);
        usdc.approve(address(builder), value);
    }

    /// The owner creates `c` on its hub's chain, on an approval, with its run 1 signed.
    function _create(StrategyConfig memory c) internal returns (address hub) {
        _approve(owner, AMOUNT);
        OwnerMessages.Run memory r = _run(c, owner);
        bytes memory sig = _createSig(ownerPk, c, r);
        vm.prank(owner);
        hub = builder.create(c, AMOUNT, r, _noPermit(), sig);
    }

    /// The owner's `create` of `c` with `p` and its run 1 signed.
    function _createWith(StrategyConfig memory c, uint256 amount, Permit memory p) internal returns (address hub) {
        OwnerMessages.Run memory r = _run(c, owner);
        bytes memory sig = _createSig(ownerPk, c, r);
        vm.prank(owner);
        hub = builder.create(c, amount, r, p, sig);
    }

    function _expectCreateRevert(StrategyConfig memory c, bytes4 err) internal {
        _expectCreateRevert(c, _run(c, owner), err);
    }

    /// The owner's `create` of `c` with run `r`, signed, reverting with `err`.
    function _expectCreateRevert(StrategyConfig memory c, OwnerMessages.Run memory r, bytes4 err) internal {
        _approve(owner, AMOUNT);
        bytes memory sig = _createSig(ownerPk, c, r);
        vm.prank(owner);
        vm.expectRevert(err);
        builder.create(c, AMOUNT, r, _noPermit(), sig);
    }

    function _init(address member) internal view returns (MemberInit memory) {
        return MockMemberLogic(member).memberInit();
    }

    function _member(StrategyConfig memory c, uint256 i) internal view returns (address) {
        return builder.memberAddress(owner, _hash(c), i);
    }
}
