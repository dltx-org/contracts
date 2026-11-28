// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains, CrossChainWorld} from "../Helpers.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {Builder} from "../../src/builder/Builder.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelLine} from "../../src/lib/KernelLine.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {IHubFee} from "../../src/interfaces/IHub.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {KindMember, Permit, PricePin, Profile, Section, StrategyConfig} from "../../src/Types.sol";

/*
 * One registry address on every chain of the test world: listings (kinds, releases, profiles,
 * successors) are forwarded to the real registry of the chain the world is on, by its chain id; the
 * operational answers a member reads (each group's execution key, each group's hatch, the fee address,
 * the admin key) are the router's own, set by the test, as one registry would answer them on every chain.
 */
contract RegistryRouter {
    mapping(uint256 => address) public registryOn;
    mapping(uint64 => address) public executionKey;
    mapping(uint64 => bool) public stopped;
    address public feeAddress;
    address public admin;

    function setRegistry(uint256 chainId, address r) external {
        registryOn[chainId] = r;
    }

    function setKey(uint64 g, address k) external {
        executionKey[g] = k;
    }

    function setStopped(uint64 g, bool s) external {
        stopped[g] = s;
    }

    function setFeeAddress(address a) external {
        feeAddress = a;
    }

    function setAdmin(address a) external {
        admin = a;
    }

    fallback() external {
        address r = registryOn[block.chainid];
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := call(gas(), r, 0, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }
}

/*
 * The contracts as they are built: one kernel and one builder at the same address on every chain, a registry
 * per chain behind the router, and strategies made the way an owner makes them. `_list` proposes a
 * kind, its profile and one release per member on each chain the kind reaches, waits out the listing
 * delay and accepts them, then returns the world to its own clock (the entries stay listed). `_create`
 * is anyone's `createRemote` on every chain but the hub's, then the owner's `create` on the hub's chain
 * with the creation's run 1 signed (the builder relays it to every leg beside the hub), and that run
 * relayed to each leg made before, as the owner's app relays it. `make` does all of it and returns the
 * members in the kind's order.
 *
 * The hub is funded at its creation by the builder; until the hub books that money, the world takes
 * it back at once, so a strategy starts empty as the worlds expect.
 */
interface IEndRun {
    function endRun() external;
}

/// A hub's members, the hub first.
interface IMembersOf {
    function members() external view returns (address[] memory);
}

/// The money a hub logic is built for.
interface IFundingToken {
    function fundingToken() external view returns (address);
}

abstract contract ContractsWorld is CrossChainWorld {
    uint256 internal constant OWNER_PK = 0xAC0001;
    uint32 internal constant RELEASE = 1;
    /// What the builder moves to the hub at its creation.
    uint256 internal constant SEED = 1;

    /// One member of a kind as a test describes it.
    struct Part {
        uint8 memberType;
        uint32 domain;
        address logic;
        bytes params;
    }

    RegistryRouter internal reg;
    Kernel internal kernel;
    Builder internal builder;
    address internal OWNER;
    mapping(uint32 => Registry) internal registryOf;

    function setUp() public virtual override {
        super.setUp();
        OWNER = vm.addr(OWNER_PK);
        kernel = new Kernel();
        reg = new RegistryRouter();
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i; i < 3; ++i) {
            Registry r = new Registry(ADMIN);
            registryOf[ds[i]] = r;
            reg.setRegistry(chainIdOf(ds[i]), address(r));
        }
        builder = new Builder(address(reg));
        for (uint64 g; g < 16; ++g) {
            reg.setKey(g, GROUP_KEY(g));
        }
        reg.setAdmin(ADMIN);
    }

    // ── describing ───────────────────────────────────────────────────────────────────────────────────

    function part(uint8 memberType, uint32 d, address logic, bytes memory params)
        internal
        pure
        returns (Part memory)
    {
        return Part(memberType, d, logic, params);
    }

    function kindOf(Part[] memory parts) internal pure returns (KindMember[] memory km) {
        km = new KindMember[](parts.length);
        for (uint256 i; i < parts.length; ++i) {
            km[i] = KindMember(parts[i].memberType, uint64(chainIdOf(parts[i].domain)), parts[i].domain);
        }
    }

    /// A profile with one pin and the given sections.
    function profileWith(bytes32 underlying, PricePin memory pin, Section[] memory sections)
        internal
        pure
        returns (Profile memory p)
    {
        p.underlying = underlying;
        p.pins[0] = pin;
        p.sections = sections;
    }

    // ── listing ──────────────────────────────────────────────────────────────────────────────────────

    /// Lists `parts`' kind, `p` and, for each member, a release of its logic on its line, on each chain
    /// the kind reaches; returns the configuration naming them. The release is numbered `release` unless
    /// a line of the kind already has a newest release naming another logic or number: then every line
    /// gets one numbered above every line's newest, so each line's newest is its part's logic.
    function _list(Part[] memory parts, Profile memory p, bytes32 salt, uint32 release)
        internal
        returns (StrategyConfig memory c)
    {
        bytes memory kindData = abi.encode(kindOf(parts));
        bytes memory profileData = abi.encode(p);
        c.builder = address(builder);
        c.salt = salt;
        c.kind = keccak256(abi.encode(uint8(1), bytes32(0), kindData));
        release = _releaseFor(parts, c.kind, release);
        c.profile = keccak256(abi.encode(uint8(3), bytes32(0), profileData));
        c.params = new bytes[](parts.length);
        c.releases = new bytes32[](parts.length);
        c.kernels = new bytes32[](parts.length);
        bytes memory kernelData = abi.encode(uint32(1), address(kernel), address(kernel).codehash);
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 d; d < 3; ++d) {
            bool reached;
            for (uint256 i; i < parts.length; ++i) {
                if (parts[i].domain == ds[d]) reached = true;
            }
            if (!reached) continue;
            Registry r = registryOf[ds[d]];
            bytes32 kernelId = _list(r, 2, KernelLine.LINE, kernelData);
            _list(r, 1, bytes32(0), kindData);
            _list(r, 3, bytes32(0), profileData);
            for (uint256 i; i < parts.length; ++i) {
                if (parts[i].domain != ds[d]) continue;
                bytes memory v = abi.encode(release, parts[i].logic, parts[i].logic.codehash);
                c.releases[i] = _list(r, 2, builder.lineOf(c.kind, i), v);
                c.kernels[i] = kernelId;
            }
        }
        for (uint256 i; i < parts.length; ++i) {
            c.params[i] = parts[i].params;
        }
    }

    /// `release`, unless a line's newest names another logic or number: then one above every newest.
    function _releaseFor(Part[] memory parts, bytes32 kind, uint32 release) internal view returns (uint32) {
        uint32 top;
        bool other;
        for (uint256 i; i < parts.length; ++i) {
            Registry r = registryOf[parts[i].domain];
            bytes32 id = r.newest(builder.lineOf(kind, i));
            if (id == bytes32(0)) continue;
            (uint32 number, address logic,) = abi.decode(r.entry(id).data, (uint32, address, bytes32));
            if (number > top) top = number;
            if (logic != parts[i].logic || number != release) other = true;
        }
        return other && top >= release ? top + 1 : release;
    }

    /// Lists an entry unless it exists already; its id either way.
    function _list(Registry r, uint8 category, bytes32 line, bytes memory data) internal returns (bytes32 id) {
        id = keccak256(abi.encode(category, line, data));
        if (r.entry(id).listedAt != 0) return id;
        vm.prank(ADMIN);
        r.list(category, line, data);
    }

    /// One more release of `logic` on member `index`'s line of `c`'s kind, on chain `d`, listed.
    function _listRelease(StrategyConfig memory c, uint256 index, uint32 d, uint32 release, address logic)
        internal
        returns (bytes32 id)
    {
        return _list(registryOf[d], 2, builder.lineOf(c.kind, index), abi.encode(release, logic, logic.codehash));
    }

    // ── creating ─────────────────────────────────────────────────────────────────────────────────────

    /// `c`'s kind, as the registries list it (on every chain it reaches).
    function _kindOf(StrategyConfig memory c) internal view returns (KindMember[] memory) {
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 d; d < 3; ++d) {
            bytes memory data = registryOf[ds[d]].entry(c.kind).data;
            if (data.length != 0) return abi.decode(data, (KindMember[]));
        }
        revert("no such kind");
    }

    /// The creation's run of `c` for `who`: run 1 in `group`, naming every leg in the kind's order on its
    /// chain at generation 0, with an hour's deadline.
    function _createRun(StrategyConfig memory c, address who, uint64 group)
        internal
        view
        returns (OwnerMessages.Run memory r)
    {
        KindMember[] memory km = _kindOf(c);
        bytes32 h = keccak256(abi.encode(c));
        r.members = new OwnerMessages.RunMember[](km.length - 1);
        for (uint256 i = 1; i < km.length; ++i) {
            r.members[i - 1] = OwnerMessages.RunMember(km[i].chainId, builder.memberAddress(who, h, i), 0);
        }
        r.runEpoch = 1;
        r.group = group;
        r.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    /// Key `pk`'s signature of `c`'s creation with its run `r`.
    function _createSig(StrategyConfig memory c, OwnerMessages.Run memory r, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        return _runSig(r, keccak256(abi.encode(c)), pk);
    }

    /// The owner's `create` on the hub's chain, funded with `SEED` USDC in group 0, then the world's
    /// strategy emptied (`_emptyAfterCreate`).
    function _createHome(StrategyConfig memory c) internal returns (address hub) {
        hub = _createHomeWith(c, SEED, 0);
        uint32 back = domain;
        on(_kindOf(c)[0].cctpDomain);
        _emptyAfterCreate(hub);
        on(back);
    }

    /// A test hub books nothing at its creation: the world takes the seed back from it, so the strategy
    /// starts empty. A world of real hubs pays it out instead.
    function _emptyAfterCreate(address hub) internal virtual {
        MockERC20(USDC_ETHEREUM).burn(hub, SEED);
    }

    /// A real hub booked the seed as capital and started run 1 in group 0: group 0's key pays it back to
    /// the owner (the mark back to 0), the world takes it from the owner, and the run is closed if it is
    /// settled already, so the strategy starts empty and its next funding starts run 2.
    function _payBackSeed(address hub) internal {
        vm.prank(GROUP_KEY(0));
        IHubFee(hub).payout(SEED);
        MockERC20(USDC_ETHEREUM).burn(OWNER, SEED);
        IEndRun(hub).endRun();
    }

    /// The owner's `create` on the hub's chain, funded with fresh `amount` of the hub's funding token in
    /// `group`, its run 1 signed; then, once the hub's run started, that run relayed to each leg made
    /// before on another chain (a test hub starts none).
    function _createHomeWith(StrategyConfig memory c, uint256 amount, uint64 group) internal returns (address hub) {
        uint32 back = domain;
        KindMember[] memory km = _kindOf(c);
        on(km[0].cctpDomain);
        (, address hubLogic,) = abi.decode(registryOf[km[0].cctpDomain].entry(c.releases[0]).data, (uint32, address, bytes32));
        MockERC20 token = MockERC20(IFundingToken(hubLogic).fundingToken());
        token.mint(OWNER, amount);
        vm.prank(OWNER);
        token.approve(address(builder), amount);
        OwnerMessages.Run memory r = _createRun(c, OWNER, group);
        bytes memory sig = _createSig(c, r, OWNER_PK);
        vm.prank(OWNER);
        hub = builder.create(c, amount, r, Permit(0, 0, 0, 0), sig);
        (uint64 started,,,,,,) = MemberBase(hub).control();
        for (uint256 i = 1; i < km.length && started != 0; ++i) {
            address leg = r.members[i - 1].member;
            if (km[i].chainId == km[0].chainId || leg.code.length == 0) continue;
            _recordCreateRunAt(leg, km[i].cctpDomain, r, keccak256(abi.encode(c)), sig);
        }
        on(back);
    }


    /// Anyone's `createRemote` of each of `c`'s members on chain `d` for the owner, one call a member, in
    /// the kind's order; the members made.
    function _createOn(uint32 d, StrategyConfig memory c) internal returns (address[] memory made) {
        uint32 back = domain;
        on(d);
        KindMember[] memory km = _kindOf(c);
        uint256 n;
        for (uint256 i = 1; i < km.length; ++i) {
            if (km[i].cctpDomain == d) ++n;
        }
        made = new address[](n);
        n = 0;
        for (uint256 i = 1; i < km.length; ++i) {
            if (km[i].cctpDomain == d) made[n++] = builder.createRemote(OWNER, c, i);
        }
        on(back);
    }

    /// Creates every member of `c` (whose kind is `parts`): each chain's but the hub's first (their
    /// addresses are known before the hub exists), then the hub's chain's.
    function _create(Part[] memory parts, StrategyConfig memory c) internal returns (address[] memory members) {
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 d; d < 3; ++d) {
            if (ds[d] == parts[0].domain) continue;
            for (uint256 i; i < parts.length; ++i) {
                if (parts[i].domain == ds[d]) {
                    _createOn(ds[d], c);
                    break;
                }
            }
        }
        _createHome(c);
        members = _addresses(c, parts.length);
    }

    /// Every member's address of `c`, in the kind's order.
    function _addresses(StrategyConfig memory c, uint256 n) internal view returns (address[] memory a) {
        a = new address[](n);
        bytes32 h = keccak256(abi.encode(c));
        for (uint256 i; i < n; ++i) {
            a[i] = builder.memberAddress(OWNER, h, i);
        }
    }

    // ── the owner's run ──────────────────────────────────────────────────────────────────────────────

    /// The owner's `Run` of `hub`'s strategy: run `epoch` in `group`, naming every leg (the hub's links,
    /// in the kind's order) on its chain at its owner generation now (0 for a leg not yet made), with an
    /// hour's deadline.
    function _runOf(address hub, uint64 epoch, uint64 group) internal view returns (OwnerMessages.Run memory r) {
        (,,,, address[] memory links, uint32[] memory ds) = MemberBase(hub).memberInfo();
        r.members = new OwnerMessages.RunMember[](links.length);
        for (uint256 i; i < links.length; ++i) {
            uint64 g = links[i].code.length == 0 ? 0 : Kernel(payable(links[i])).generation();
            r.members[i] = OwnerMessages.RunMember(chainIdOf(ds[i]), links[i], g);
        }
        r.runEpoch = epoch;
        r.group = group;
        r.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    /// Key `pk`'s signature of `r`, over `Create(configHash, r)` unless `configHash` is zero.
    function _runSig(OwnerMessages.Run memory r, bytes32 configHash, uint256 pk) internal view returns (bytes memory) {
        (uint8 v, bytes32 q, bytes32 s) = vm.sign(pk, this.runDigest(r, configHash));
        return abi.encodePacked(q, s, v);
    }

    /// A Run's digest (a creation's when `configHash` is not zero), hashed in a frame of its own.
    function runDigest(OwnerMessages.Run calldata r, bytes32 configHash) external pure returns (bytes32) {
        return OwnerSig.digest(configHash == bytes32(0) ? OwnerMessages.hash(r) : OwnerMessages.hashCreate(configHash, r));
    }

    /// A stranger relays `r` with `sig` to `leg` on its chain `d`; the world then returns to its chain.
    function _recordRunAt(address leg, uint32 d, OwnerMessages.Run memory r, bytes memory sig) internal {
        _recordCreateRunAt(leg, d, r, bytes32(0), sig);
    }

    /// A stranger relays `r` with `sig` (over `Create(configHash, r)` unless `configHash` is zero) to `leg`
    /// on its chain `d`; the world then returns to its chain.
    function _recordCreateRunAt(address leg, uint32 d, OwnerMessages.Run memory r, bytes32 configHash, bytes memory sig)
        internal
    {
        uint32 back = domain;
        if (d != back) on(d);
        vm.prank(STRANGER);
        LegOwner(leg).recordRun(r, configHash, sig);
        if (d != back) on(back);
    }

    /// The owner's signed Run `epoch` in `group` of `hub`'s strategy, relayed to its link `k` alone.
    function _runAtLink(address hub, uint8 k, uint64 epoch, uint64 group) internal {
        OwnerMessages.Run memory r = _runOf(hub, epoch, group);
        (,,,,, uint32[] memory ds) = MemberBase(hub).memberInfo();
        _recordRunAt(r.members[k].member, ds[k], r, _runSig(r, bytes32(0), OWNER_PK));
    }

    /// The owner's signed Run of `hub`'s recorded run and group, relayed to every leg already made whose
    /// recorded run is below it, as the owner's app relays it once the hub's run started; nothing before
    /// the hub's first run.
    function _relayRun(address hub) internal {
        (uint64 e, uint64 g,,,,,) = MemberBase(hub).control();
        if (e == 0) return;
        OwnerMessages.Run memory r = _runOf(hub, e, g);
        bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
        (,,,,, uint32[] memory ds) = MemberBase(hub).memberInfo();
        for (uint256 i; i < r.members.length; ++i) {
            address leg = r.members[i].member;
            if (leg.code.length == 0) continue;
            (uint64 le,,,,,,) = MemberBase(leg).control();
            if (le < e) _recordRunAt(leg, ds[i], r, sig);
        }
    }

    /// The owner's signed Allow at `member` (a hub or a leg: one entry at every member), relayed by a
    /// stranger on the member's chain `d`: its recorded run at its count of stops, the nonce one above its
    /// last; the world then returns to its chain.
    function _ownerAllow(address member, uint32 d) internal {
        uint32 back = domain;
        on(d);
        OwnerMessages.Allow memory a = _allowNow(member);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, this.allowDigest(a));
        vm.prank(STRANGER);
        LegOwner(member).allowSigned(a, abi.encodePacked(r, s, v));
        on(back);
    }

    /// The owner's Allow by its call at `member` (a hub or a leg): its recorded run at its count of stops.
    function _allowByCall(address member) internal {
        (uint64 e,,,,,, uint64 stops) = MemberBase(member).control();
        vm.prank(OWNER);
        LegOwner(member).allow(e, stops);
    }

    /// The owner's Allow by its call at `hub` and at every leg beside it that is stopped: each member takes
    /// its own.
    function _allowHere(address hub) internal {
        _allowByCall(hub);
        address[] memory all = IMembersOf(hub).members();
        uint256 here = MemberBase(hub).CHAIN_ID();
        for (uint256 i = 1; i < all.length; ++i) {
            if (all[i].code.length == 0 || MemberBase(all[i]).CHAIN_ID() != here) continue;
            (uint64 e,,, bool revoked,,,) = MemberBase(all[i]).control();
            if (revoked && e != 0) _allowByCall(all[i]);
        }
    }

    /// An Allow's digest, hashed in a frame of its own.
    function allowDigest(OwnerMessages.Allow calldata a) external pure returns (bytes32) {
        return OwnerSig.digest(OwnerMessages.hash(a));
    }

    /// The owner's Allow at `leg` (or a hub) on this chain: its recorded run at its count of stops and its
    /// owner generation, the nonce one above its last, an hour's deadline.
    function _allowNow(address leg) internal view returns (OwnerMessages.Allow memory a) {
        (a.runEpoch,,,,,, a.stopCount) = MemberBase(leg).control();
        a.chainId = block.chainid;
        a.member = leg;
        a.generation = Kernel(payable(leg)).generation();
        a.nonce = LegOwner(leg).lastOwnerNonce() + 1;
        a.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    /// The owner's Stop naming `member` on chain `d` alone, at its recorded run, its count of stops and its
    /// owner generation now, with an hour's deadline.
    function _stopFor(address member, uint32 d) internal view returns (KernelMessages.Stop memory s) {
        (uint64 e,,,,,, uint64 stops) = MemberBase(member).control();
        s.items = new KernelMessages.StopItem[](1);
        s.items[0] = KernelMessages.StopItem(chainIdOf(d), member, e, stops, Kernel(payable(member)).generation());
        s.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    /// Key `pk`'s signature of the Stop `s`.
    function _stopSig(KernelMessages.Stop memory s, uint256 pk) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 q) = vm.sign(pk, OwnerSig.digest(KernelMessages.hash(s)));
        return abi.encodePacked(r, q, v);
    }

    /// The owner's signed Stop at `member` on its chain `d` (`_stopFor`), relayed by a stranger to its
    /// kernel; the world then returns to its chain.
    function _ownerStopSigned(address member, uint32 d) internal {
        uint32 back = domain;
        on(d);
        KernelMessages.Stop memory s = _stopFor(member, d);
        vm.prank(STRANGER);
        Kernel(payable(member)).ownerStopSigned(s, _stopSig(s, OWNER_PK));
        on(back);
    }

    /// Lists and creates a strategy of `parts` on `p`.
    function make(Part[] memory parts, Profile memory p, bytes32 salt) internal returns (address[] memory) {
        return _create(parts, _list(parts, p, salt, RELEASE));
    }
}
