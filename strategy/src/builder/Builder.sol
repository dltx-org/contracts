// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IBuilder} from "./IBuilder.sol";
import {IRegistry} from "../registry/IRegistry.sol";
import {OwnerSig} from "../kernel/OwnerSig.sol";
import {Eip7702} from "../lib/Eip7702.sol";
import {KernelLine} from "../lib/KernelLine.sol";
import {OwnerMessages} from "../lib/OwnerMessages.sol";
import {ProxyInitCode} from "../ProxyInitCode.sol";
import {KindMember, MemberInit, Permit, StrategyConfig} from "../Types.sol";

/// The kernel's initialisation, as the builder calls it on a member it has just created.
interface IKernelInitialize {
    function initialize(address owner, address registry, bytes32 line, bytes32 release, bytes calldata initData)
        external;
}

/// A leg's record of the owner's signed run, relayed by the builder at the leg's creation.
interface IRecordRun {
    function recordRun(OwnerMessages.Run calldata r, bytes32 configHash, bytes calldata sig) external;
}

/// The money a hub logic is built for.
interface IFundingToken {
    function fundingToken() external view returns (address);
}

/*
 * The BUILDER: one per chain, the same bytes and address on every chain, holding only its registry. It
 * creates the members of a strategy and keeps no record of them: each member's address is fixed by its
 * owner and its configuration, and `MemberCreated` announces it.
 *
 * ADDRESSES. Member i of the configuration `c` owned by `owner` lives at
 * CREATE2(builder, keccak256(abi.encode(owner, keccak256(abi.encode(c)), i)), the proxy's init-code hash).
 * The proxy asks the builder for its implementation, so a member's address depends on no logic and no
 * kernel's address, and is the same computation on every chain.
 *
 * THE KERNEL. The configuration names each member's kernel, as it names its logic release: one `VERSION`
 * entry id of the kernel line (`KernelLine`) per member, on that member's own chain, so the owner's
 * configuration, and so every member's address, fixes the kernel each member starts on. The named entry
 * must be open; its kernel must have code, be no EIP-7702 delegation, have the listed code hash, and
 * answer the listed number as its own `kernelNumber()`. At `create` each local member's kernel must also
 * be the line's newest (else `NotNewest`); at `createRemote` the member is created on exactly its named
 * kernel. Just before each member's CREATE2 the builder writes the checked kernel into `pendingKernel`,
 * which `proxyImplementation()` answers to the proxy's constructor, and clears it right after: outside a
 * creation `proxyImplementation()` reverts (`NoKernel`).
 *
 * THE KIND. The configuration names a kind, a profile and each member's exact release: one `VERSION`
 * entry id per member, on that member's own chain, so the owner's configuration fixes the code every
 * member starts on. The kind's entry lists one member or more (each index fits a byte), one parameter
 * block each, each on the chain it names; member 0 is the hub, and no chain is special: the hub's chain is
 * the one its kind names. The builder sets no other shape: each member's logic decides which kinds it
 * serves (its part, the hub or a leg, its type, how many members), so a kind of the hub alone, or of
 * more members than today's logics take, needs logics written for it. Member i's line is
 * keccak256(abi.encode(kind, i)), and its named release must be an open entry of that line: the kernel
 * checks the release's code, the member's logic checks its own type, index, chain, profile and
 * parameters, and any refusal reverts the whole creation. A member is local where the
 * chain's id is its own, and remote where its chain is not its hub's.
 *
 * CREATE, on the hub's chain only, by the owner's own transaction: the kind and the profile must be
 * listed and not retired, and every local member's named release must be its line's newest; the first
 * run's group must have an execution key and not be stopped by the registry (else anyone could stop the
 * new run at once), which the hub and each leg made here check as they take the run, and the hub refuses
 * an amount of 0. The owner signs `Create(configHash, run)` in the owner's EIP-712 domain: the
 * configuration and its first run, run 1, naming every leg in the kind's order, each on its chain at
 * owner generation 0. A kind with a member off the hub's chain takes only the owner's ECDSA
 * signature, so such a strategy is owned only by a key that can sign on every chain; a kind on one chain
 * takes the owner's ECDSA or ERC-1271 signature. The builder creates every local member, initialises the
 * legs, relays the run with that signature to each of them (each checks it itself), reads the funding
 * token from the hub's named release (its logic's `fundingToken()`; the kernel checks that logic's code
 * when it initialises the hub, in the same transaction), tries the owner's permit on that token (a
 * failure is ignored: anyone may have submitted it first), then requires that token's transfer of exactly
 * `amount` from the owner to the hub, and only then initialises the hub with that amount and the run's
 * group, so the hub starts funded.
 *
 * CREATE REMOTE, by anyone, on any other chain that has a member of the kind (on the hub's chain and
 * elsewhere it is refused): it creates ONE member of a configuration for the owner it names, the member
 * whose index it names, which must live on this chain, on exactly its named release, which must be open
 * on this chain: a release listed since changes nothing, and one retired since is refused. One member a
 * call, so that every creation fits half of the smallest block of the chain it runs on, however many
 * members a chain holds. The kind and the profile need only have been listed: a retirement since does not
 * stop a strategy from being completed. The addresses commit to the owner and the configuration, so this
 * grants nothing; each leg made here records its run from the owner's signed run, relayed by anyone.
 */
contract Builder is IBuilder {
    using SafeERC20 for IERC20;

    /// `_plan`'s every local member.
    uint256 internal constant ALL = type(uint256).max;

    /// The registry's categories the builder reads.
    uint8 internal constant KIND = 1;
    uint8 internal constant VERSION = 2;
    uint8 internal constant PROFILE = 3;

    address public immutable REGISTRY;

    /// The kernel of the member being created, between its check and its CREATE2; zero otherwise.
    address private pendingKernel;

    /// One creation's working set.
    struct Plan {
        address owner;
        bytes32 configHash;
        KindMember[] members;
        address[] addresses;
        bytes32[] releases; // a local member's release id, zero for the others
        address[] kernels; // a local member's checked kernel, zero for the others
        bytes profile;
        address hubLogic; // the hub's named logic, on the hub's chain
    }

    constructor(address registry) {
        REGISTRY = registry;
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    function create(
        StrategyConfig calldata c,
        uint256 amount,
        OwnerMessages.Run calldata run,
        Permit calldata p,
        bytes calldata createSig
    ) external returns (address hub) {
        Plan memory plan = _plan(msg.sender, c, true, ALL);
        if (plan.members[0].chainId != block.chainid) revert WrongChain();
        _checkRun(plan, run);
        bytes32 d = OwnerSig.digest(OwnerMessages.hashCreate(plan.configHash, run));
        if (
            _hasRemote(plan.members)
                ? !OwnerSig.isEcdsaSignature(msg.sender, d, createSig)
                : !OwnerSig.isOwnerSignature(msg.sender, d, createSig)
        ) revert BadSignature();
        uint256 n = plan.members.length;
        for (uint256 i = 0; i < n; ++i) {
            if (plan.releases[i] != bytes32(0)) _deploy(plan, i);
        }
        for (uint256 i = 1; i < n; ++i) {
            if (plan.releases[i] != bytes32(0)) _initialize(plan, c, i, 0, 0);
        }
        for (uint256 i = 1; i < n; ++i) {
            if (plan.releases[i] != bytes32(0)) IRecordRun(plan.addresses[i]).recordRun(run, plan.configHash, createSig);
        }
        hub = plan.addresses[0];
        IERC20 token = IERC20(IFundingToken(plan.hubLogic).fundingToken());
        if (p.deadline != 0) {
            try IERC20Permit(address(token)).permit(msg.sender, address(this), amount, p.deadline, p.v, p.r, p.s) {}
                catch {}
        }
        token.safeTransferFrom(msg.sender, hub, amount);
        _initialize(plan, c, 0, amount, run.group);
    }

    function createRemote(address owner, StrategyConfig calldata c, uint256 index) external returns (address member) {
        Plan memory plan = _plan(owner, c, false, index);
        if (plan.members[0].chainId == block.chainid || plan.releases[index] == bytes32(0)) revert WrongChain();
        _deploy(plan, index);
        _initialize(plan, c, index, 0, 0);
        member = plan.addresses[index];
    }

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// The kernel of the member being created, asked by its proxy's constructor; outside a creation,
    /// `NoKernel`.
    function proxyImplementation() external view returns (address k) {
        k = pendingKernel;
        if (k == address(0)) revert NoKernel();
    }

    function configHashOf(StrategyConfig calldata c) external pure returns (bytes32) {
        return keccak256(abi.encode(c));
    }

    function memberAddress(address owner, bytes32 configHash, uint256 index) public view returns (address) {
        bytes32 salt = keccak256(abi.encode(owner, configHash, index));
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, ProxyInitCode.HASH))))
        );
    }

    function lineOf(bytes32 kind, uint256 index) public pure returns (bytes32) {
        return keccak256(abi.encode(kind, index));
    }

    // ── internals ────────────────────────────────────────────────────────────────────────────────────

    /// The configuration read against the registry: its kind and profile listed (and, when `open`, not
    /// retired), the kind's shape, one release per member, every address, and the named release of each
    /// local member (`only` alone, unless `ALL`), an open `VERSION` entry of its line (else `NotListed`),
    /// numbered above 0, and its named kernel (`_kernel`). At `create` (`open`) each must also be its
    /// line's newest (else `NotNewest`); at `createRemote` it is created as named. A kind has one member or more, at most one per byte value of
    /// a member's index, one parameter block and one release each, and `only` names one of them (else
    /// `BadConfig`); every other rule of its shape is its logics'.
    function _plan(address owner, StrategyConfig calldata c, bool open, uint256 only)
        private
        view
        returns (Plan memory plan)
    {
        if (c.builder != address(this)) revert BadConfig();
        IRegistry reg = IRegistry(REGISTRY);
        IRegistry.Entry memory k = reg.entry(c.kind);
        _checkListed(k, KIND, open);
        plan.members = abi.decode(k.data, (KindMember[]));
        uint256 n = plan.members.length;
        if (
            n == 0 || n > uint256(type(uint8).max) + 1 || c.params.length != n || c.releases.length != n
                || c.kernels.length != n || (only != ALL && only >= n)
        ) revert BadConfig();
        IRegistry.Entry memory pe = reg.entry(c.profile);
        _checkListed(pe, PROFILE, open);
        plan.profile = pe.data;
        plan.owner = owner;
        plan.configHash = keccak256(abi.encode(c));
        plan.addresses = new address[](n);
        plan.releases = new bytes32[](n);
        plan.kernels = new address[](n);
        for (uint256 i = 0; i < n; ++i) {
            plan.addresses[i] = memberAddress(owner, plan.configHash, i);
            if (plan.members[i].chainId != block.chainid || (only != ALL && i != only)) continue;
            bytes32 line = lineOf(c.kind, i);
            bytes32 id = c.releases[i];
            IRegistry.Entry memory e = reg.entry(id);
            if (e.category != VERSION || e.line != line || e.listedAt == 0 || e.retiredAt != 0) revert NotListed();
            (uint32 number, address logic,) = abi.decode(e.data, (uint32, address, bytes32));
            // release 0 is refused: every receiver refuses a message whose version is 0
            if (number == 0 || (open && reg.newest(line) != id)) revert NotNewest();
            plan.releases[i] = id;
            plan.kernels[i] = _kernel(reg, c.kernels[i], open);
            if (i == 0) plan.hubLogic = logic;
        }
    }

    /// The kernel entry `id` names: an open `VERSION` entry of the kernel line (else `NotListed`), when
    /// `open` the line's newest (else `NotNewest`), its kernel with code, no EIP-7702 delegation and the
    /// listed code hash (else `BadKernel`), answering the listed number (else `NumberMismatch`).
    function _kernel(IRegistry reg, bytes32 id, bool open) private view returns (address kernel) {
        IRegistry.Entry memory e = reg.entry(id);
        if (e.category != VERSION || e.line != KernelLine.LINE || e.listedAt == 0 || e.retiredAt != 0) {
            revert NotListed();
        }
        if (open && reg.newest(KernelLine.LINE) != id) revert NotNewest();
        uint32 number;
        bytes32 codeHash;
        (number, kernel, codeHash) = abi.decode(e.data, (uint32, address, bytes32));
        if (kernel.code.length == 0 || Eip7702.isDelegation(kernel) || kernel.codehash != codeHash) revert BadKernel();
        if (!KernelLine.answers(kernel, number)) revert NumberMismatch();
    }

    /// An entry of `category` on the zero line, listed, and when `open` not retired.
    function _checkListed(IRegistry.Entry memory e, uint8 category, bool open) private pure {
        if (e.category != category || e.line != bytes32(0) || e.listedAt == 0) revert NotListed();
        if (open && e.retiredAt != 0) revert NotListed();
    }

    /// The first run as the creation must carry it, else `BadRun`: run 1, its deadline not passed, naming
    /// in the kind's order every leg on its chain at owner generation 0.
    function _checkRun(Plan memory plan, OwnerMessages.Run calldata run) private view {
        uint256 n = plan.members.length;
        if (run.runEpoch != 1 || run.deadline < block.timestamp || run.members.length != n - 1) revert BadRun();
        for (uint256 i = 1; i < n; ++i) {
            OwnerMessages.RunMember calldata m = run.members[i - 1];
            if (m.chainId != plan.members[i].chainId || m.member != plan.addresses[i] || m.generation != 0) {
                revert BadRun();
            }
        }
    }

    /// Whether a member lives off the hub's chain.
    function _hasRemote(KindMember[] memory members) private pure returns (bool) {
        uint256 n = members.length;
        for (uint256 i = 1; i < n; ++i) {
            if (members[i].chainId != members[0].chainId) return true;
        }
        return false;
    }

    /// CREATE2s member `i`'s proxy at its address, its checked kernel in `pendingKernel` for the proxy's
    /// constructor alone; a member already there is refused.
    function _deploy(Plan memory plan, uint256 i) private {
        address target = plan.addresses[i];
        if (target.code.length != 0) revert AlreadyCreated();
        bytes32 salt = keccak256(abi.encode(plan.owner, plan.configHash, i));
        bytes memory code = ProxyInitCode.INIT_CODE;
        address made;
        pendingKernel = plan.kernels[i];
        assembly ("memory-safe") {
            made := create2(0, add(code, 0x20), mload(code), salt)
        }
        pendingKernel = address(0);
        if (made == address(0) || made != target) revert DeployFailed();
        emit MemberCreated(target, plan.owner, plan.configHash, uint8(i), plan.releases[i]);
    }

    /// The kernel's initialisation of member `i`: its owner, the registry, its line and release, and the
    /// `MemberInit` its logic reads.
    function _initialize(Plan memory plan, StrategyConfig calldata c, uint256 i, uint256 amount, uint64 group)
        private
    {
        MemberInit memory mi = MemberInit({
            kind: c.kind,
            members: plan.members,
            addresses: plan.addresses,
            index: uint8(i),
            profile: plan.profile,
            params: c.params[i],
            amount: amount,
            group: group
        });
        IKernelInitialize(plan.addresses[i]).initialize(
            plan.owner, REGISTRY, lineOf(c.kind, i), plan.releases[i], abi.encode(mi)
        );
    }
}
