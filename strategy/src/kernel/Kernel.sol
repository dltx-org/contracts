// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {KernelStore} from "./KernelStore.sol";
import {KernelMessages} from "./KernelMessages.sol";
import {OwnerSig} from "./OwnerSig.sol";
import {IKernelLogic} from "./IKernelLogic.sol";
import {IRegistry} from "../registry/IRegistry.sol";
import {Eip7702} from "../lib/Eip7702.sol";
import {KernelLine} from "../lib/KernelLine.sol";
import {RegistryReads} from "../lib/RegistryReads.sol";

/*
 * The KERNEL: the upgrade mechanism under every member of a strategy.
 *
 * Every member is a `MemberProxy` whose ERC-1967 slot points at its kernel, this one until its owner
 * switches it to a newer one. The kernel runs in the member's storage, answers its own selectors and
 * delegates every other call to the member's current logic. It is immutable and has no constructor
 * argument, so it has the same bytes and address on every chain; it refuses every call made to its own
 * address but `kernelNumber()`, so its own storage is never written. Its number, `KERNEL_NUMBER`, is in
 * its code, so in its code hash.
 *
 * Its state is one namespace (`KernelStore`): the owner, the registry, the member's line (its kind and
 * index in the kind), the current logic and its release number, the owner's next upgrade nonce and the
 * owner's generation.
 *
 * THE GUARD. Around every delegated call (an ordinary call, the initialisation hook, the upgrade hook,
 * the group read before a migration, the Stop's reads and its Stop, the transfer's read and its hook)
 * the kernel reads the ERC-1967 slot and the namespace's five words, and after the call reads them
 * again: any difference reverts the whole call. No logic version, nor any code it delegates to, nor any
 * call that re-enters the kernel meanwhile, can change who owns the member, its owner's generation or what
 * it may become. The kernel's own writes happen before the first read, so the
 * comparison is an unconditional equality.
 *
 * UPGRADES. A member moves only to its line's newest release on its registry, with a release number
 * strictly above its own and code whose hash is the one the release lists; code that is an EIP-7702
 * delegation (it begins with the byte 0xEF, which no deployed contract can) is refused, since its
 * holder could point it elsewhere without changing the release. The owner upgrades by calling, or by
 * signing an `Upgrade` envelope that anyone relays to each member it names; either applies in the same
 * call, every check made then. Either consumes the member's next nonce, and a signed item is taken only
 * at that exact nonce and at the member's owner generation, so a signature lands at most once and never
 * after a later call or signature, nor after the owner changed.
 * A migration moves the member to a registry its current registry lists as an open successor, on the
 * zero line, with the new registry's address and code hash as the entry's data (code that is an
 * EIP-7702 delegation refused), and only from a run recorded in a
 * group the new registry keys: its `executionKey` and `stopped` for that group (the group of the run
 * the logic records, read through `kernelGroup`) are read as the member's escape hatch reads `stopped`,
 * with bounded gas, and a read that fails, no key or a group stopped refuses the move. So a member never
 * moves to a registry under which nobody could protect it or anyone could stop it at once. It keeps the
 * line and the number.
 *
 * THE OWNER'S STOP. The owner signs one `Stop` naming members, each with the run it records, its count
 * of stops and its owner generation, relayed by anyone, or calls a member directly. A signed item acts
 * only on the run the member records and at its count of stops now, so a Stop acts once: once applied,
 * the count has moved and a replay is refused; a Stop signed for an earlier run never stops a later
 * one. It takes no nonce, so no other owner call voids it. Either form runs the logic's Stop under the
 * guard, which refuses a member already stopped (a leg with no run stops at run 0); unless the count of
 * stops rose, the whole call reverts.
 *
 * OWNERSHIP TRANSFER. The owner and the new owner both sign one `Transfer` naming every member of the
 * strategy, each at its owner generation, relayed by anyone. A member takes it only when the message
 * names exactly itself and the members its logic links it to, each at its address on its
 * chain (the logic answers as many as its kind has; the kernel sets no limit), and the new owner is
 * neither zero nor the owner. The new owner signs by ECDSA, or by ERC-1271 only when every member lives on this
 * chain: a contract wallet exists only where it is deployed. Each member switches on its own, its
 * generation one higher, so every message signed for an earlier generation, by either wallet, acts there
 * no more, a transfer back included. The member's creator never changes: its addresses stay the
 * creator's.
 *
 * THE SWITCH. The owner, by its own transaction only, moves the member to the kernel line's newest
 * release on the member's registry (`KernelLine`): a `VERSION` entry whose code is present, is no EIP-7702
 * delegation and has the listed hash, whose own `kernelNumber()` answers the listed number, and whose
 * number is above this kernel's. It consumes the member's next nonce. The ERC-1967 slot is written last
 * and no call follows: the new kernel serves the member from its next call on, in the same storage, so
 * the owner, the registry, the line, the logic, the number and the generation carry over. The switch runs
 * outside every delegated call, so the guard still refuses any logic that writes the slot.
 *
 * The logic selectors `kernelInit`, `kernelUpgraded`, `kernelStop`, `kernelStopState`, `kernelGroup`,
 * `kernelLinks` and `kernelTransferred` are reached only by the kernel: a call naming one of them from
 * outside is refused.
 */
contract Kernel {
    /// bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    uint8 internal constant UPGRADE = 1;
    uint8 internal constant MIGRATE = 2;

    /// The registry's categories the kernel reads.
    uint8 internal constant VERSION = 2;
    uint8 internal constant SUCCESSOR = 4;

    /// This kernel's number on the kernel line.
    uint32 internal constant KERNEL_NUMBER = 1;

    /// The kernel's own address, fixed at its creation.
    address private immutable SELF;

    error NotOwner();
    error AlreadyInitialised();
    error NotNewest();
    error NotNewer();
    error CodeChanged();
    error BadNonce();
    error NotNamed();
    error NamedTwice();
    error BadItem();
    error Expired();
    error NotSuccessor();
    error Reserved();
    error KernelChanged();
    error NotProxied();
    error NotInitialised();
    error WrongRun();
    error StaleStop();
    error NotStopped();
    error StaleGeneration();
    error NotWhole();
    error BadNewOwner();
    error NotNewOwner();
    error DelegatedCode();
    /// The first release is not an open `VERSION` entry of the member's line.
    error NotOpen();
    /// The kernel's own number is not the one its entry lists.
    error NumberMismatch();

    event Initialised(address owner, address registry, bytes32 line, uint32 number);
    /// `fromNumber` is the release the member left (a migration keeps it).
    event UpgradeApplied(uint8 what, bytes32 target, uint32 fromNumber);
    /// `digest` is the signed Stop's, zero for the owner's call; `stopCount` the count after it.
    event OwnerStopApplied(bytes32 digest, uint64 stopCount);
    event OwnerTransferred(address previous, address next, uint64 generation);
    /// ERC-1967's: the member's implementation is now `implementation`.
    event Upgraded(address indexed implementation);
    event KernelSwitched(uint32 fromNumber, uint32 toNumber, address kernel);

    constructor() {
        SELF = address(this);
    }

    // ── initialisation ───────────────────────────────────────────────────────────────────────────────

    /// Once, while the member has no owner: the creator sets the owner (who is the member's creator, for
    /// good), the registry, the line and the first release (an open `VERSION` entry of the line, listed and not retired, with matching code;
    /// else `NotOpen`), then the logic's own initialisation runs. Which open release a member starts on
    /// is its creator's rule.
    function initialize(address owner_, address registry_, bytes32 line_, bytes32 release, bytes calldata initData)
        external
    {
        _proxied();
        KernelStore.Layout storage l = KernelStore.get();
        if (l.owner != address(0)) revert AlreadyInitialised();
        if (owner_ == address(0)) revert NotOwner();
        IRegistry reg = IRegistry(registry_);
        IRegistry.Entry memory e = reg.entry(release);
        if (e.category != VERSION || e.line != line_ || e.listedAt == 0 || e.retiredAt != 0) revert NotOpen();
        (uint32 n, address logic_) = _release(reg, release);
        l.owner = owner_;
        l.registry = registry_;
        l.line = line_;
        l.logic = logic_;
        l.number = n;
        emit Initialised(owner_, registry_, line_, n);
        _delegateGuarded(logic_, abi.encodeCall(IKernelLogic.kernelInit, (initData)));
    }

    // ── upgrades and migrations ──────────────────────────────────────────────────────────────────────

    /// The owner moves the member to its line's newest release.
    function upgrade(bytes32 release) external {
        _proxied();
        _onlyOwner();
        KernelStore.get().nonce += 1;
        _apply(UPGRADE, release);
    }

    /// The owner moves the member to a successor registry.
    function migrate(address newRegistry) external {
        _proxied();
        _onlyOwner();
        KernelStore.get().nonce += 1;
        _apply(MIGRATE, bytes32(uint256(uint160(newRegistry))));
    }

    /// Anyone relays the owner's signed envelope; the member applies the one item naming it on this chain,
    /// at its exact next nonce, which it consumes.
    function upgradeSigned(KernelMessages.Upgrade calldata u, bytes calldata sig) external {
        _proxied();
        if (block.timestamp > u.deadline) revert Expired();
        KernelStore.Layout storage l = KernelStore.get();
        uint256 count = u.items.length;
        uint256 found = type(uint256).max;
        for (uint256 i = 0; i < count; ++i) {
            found = _match(found, i, u.items[i].chainId, u.items[i].member);
        }
        KernelMessages.UpgradeItem calldata item = u.items[_found(found)];
        if (item.generation != l.generation) revert StaleGeneration();
        if (item.nonce != l.nonce) revert BadNonce();
        if (!OwnerSig.isOwnerSignature(l.owner, OwnerSig.digest(KernelMessages.hash(u)), sig)) revert NotOwner();
        l.nonce += 1;
        _apply(item.what, item.target);
    }

    // ── the kernel switch ────────────────────────────────────────────────────────────────────────────

    /// The owner moves this member to the kernel line's newest release, numbered above this kernel.
    function switchKernel(bytes32 release) external {
        _proxied();
        _onlyOwner();
        KernelStore.Layout storage l = KernelStore.get();
        l.nonce += 1;
        IRegistry reg = IRegistry(l.registry);
        if (release == bytes32(0) || release != reg.newest(KernelLine.LINE)) revert NotNewest();
        (uint32 n, address next) = _release(reg, release);
        if (!KernelLine.answers(next, n)) revert NumberMismatch();
        uint32 from = kernelNumber();
        if (n <= from || next == SELF) revert NotNewer();
        assembly ("memory-safe") {
            sstore(IMPLEMENTATION_SLOT, next)
        }
        emit Upgraded(next);
        emit KernelSwitched(from, n, next);
    }

    // ── the owner's Stop ─────────────────────────────────────────────────────────────────────────────

    /// Anyone relays the owner's signed Stop; the member takes the one item naming it on this chain, at
    /// its owner generation, its recorded run and its count of stops now.
    function ownerStopSigned(KernelMessages.Stop calldata s, bytes calldata sig) external {
        _proxied();
        if (block.timestamp > s.deadline) revert Expired();
        KernelStore.Layout storage l = KernelStore.get();
        bytes32 d = OwnerSig.digest(KernelMessages.hash(s));
        if (!OwnerSig.isOwnerSignature(l.owner, d, sig)) revert NotOwner();
        uint256 count = s.items.length;
        uint256 found = type(uint256).max;
        for (uint256 i = 0; i < count; ++i) {
            found = _match(found, i, s.items[i].chainId, s.items[i].member);
        }
        KernelMessages.StopItem calldata item = s.items[_found(found)];
        if (item.generation != l.generation) revert StaleGeneration();
        (uint64 run, uint64 stops) = _stopState(l.logic);
        if (item.runEpoch != run) revert WrongRun();
        if (item.stopCount != stops) revert StaleStop();
        _stop(l.logic, d, stops);
    }

    /// The owner's own Stop of the member's recorded run.
    function ownerStop() external {
        _proxied();
        _onlyOwner();
        address impl = KernelStore.get().logic;
        (, uint64 stops) = _stopState(impl);
        _stop(impl, bytes32(0), stops);
    }

    // ── ownership transfer ───────────────────────────────────────────────────────────────────────────

    /// Anyone relays the owner's and the new owner's signed Transfer; the member takes the one item
    /// naming it on this chain, at its owner generation, when the message names its whole strategy.
    function transferOwner(KernelMessages.Transfer calldata t, bytes calldata ownerSig, bytes calldata newOwnerSig)
        external
    {
        _proxied();
        if (block.timestamp > t.deadline) revert Expired();
        KernelStore.Layout storage l = KernelStore.get();
        uint256 count = t.members.length;
        uint256 found = type(uint256).max;
        for (uint256 i = 0; i < count; ++i) {
            found = _match(found, i, t.members[i].chainId, t.members[i].member);
        }
        if (t.members[_found(found)].generation != l.generation) revert StaleGeneration();
        address previous = l.owner;
        address next = t.newOwner;
        if (next == address(0) || next == previous) revert BadNewOwner();
        bytes32 d = OwnerSig.digest(KernelMessages.hash(t));
        if (!OwnerSig.isOwnerSignature(previous, d, ownerSig)) revert NotOwner();
        bool oneChain = _whole(l.logic, t);
        if (
            !(oneChain ? OwnerSig.isOwnerSignature(next, d, newOwnerSig) : OwnerSig.isEcdsaSignature(next, d, newOwnerSig))
        ) revert NotNewOwner();
        uint64 nextGeneration = l.generation + 1;
        l.owner = next;
        l.generation = nextGeneration;
        emit OwnerTransferred(previous, next, nextGeneration);
        _delegateGuarded(l.logic, abi.encodeCall(IKernelLogic.kernelTransferred, ()));
    }

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// This kernel's number, the same at its own address and through a member.
    function kernelNumber() public pure virtual returns (uint32) {
        return KERNEL_NUMBER;
    }

    function owner() external view returns (address) {
        _proxied();
        return KernelStore.get().owner;
    }

    function registry() external view returns (address) {
        _proxied();
        return KernelStore.get().registry;
    }

    function line() external view returns (bytes32) {
        _proxied();
        return KernelStore.get().line;
    }

    function logic() external view returns (address) {
        _proxied();
        return KernelStore.get().logic;
    }

    function number() external view returns (uint32) {
        _proxied();
        return KernelStore.get().number;
    }

    function nonce() external view returns (uint64) {
        _proxied();
        return KernelStore.get().nonce;
    }

    function generation() external view returns (uint64) {
        _proxied();
        return KernelStore.get().generation;
    }

    // ── delegation ───────────────────────────────────────────────────────────────────────────────────

    /// Every other call goes to the member's logic under the guard. Return and revert data are passed on
    /// unchanged.
    fallback() external payable {
        _proxied();
        if (msg.data.length >= 4) {
            bytes4 s = msg.sig;
            if (
                s == IKernelLogic.kernelInit.selector || s == IKernelLogic.kernelUpgraded.selector
                    || s == IKernelLogic.kernelStop.selector || s == IKernelLogic.kernelStopState.selector
                    || s == IKernelLogic.kernelGroup.selector || s == IKernelLogic.kernelLinks.selector
                    || s == IKernelLogic.kernelTransferred.selector
            ) revert Reserved();
        }
        address impl = KernelStore.get().logic;
        if (impl == address(0)) revert NotInitialised();
        bytes memory ret = _delegateGuarded(impl, msg.data);
        assembly ("memory-safe") {
            return(add(ret, 0x20), mload(ret))
        }
    }

    // ── internals ────────────────────────────────────────────────────────────────────────────────────

    function _proxied() private view {
        if (address(this) == SELF) revert NotProxied();
    }

    function _onlyOwner() private view {
        if (msg.sender != KernelStore.get().owner) revert NotOwner();
    }

    /// Applies an upgrade to `target` (a release id) or a migration to `target` (a registry's address),
    /// every check made now.
    function _apply(uint8 what, bytes32 target) private {
        KernelStore.Layout storage l = KernelStore.get();
        IRegistry reg = IRegistry(l.registry);
        uint32 from = l.number;
        if (what == UPGRADE) {
            if (target == bytes32(0) || target != reg.newest(l.line)) revert NotNewest();
            (uint32 n, address logic_) = _release(reg, target);
            if (n <= from) revert NotNewer();
            l.logic = logic_;
            l.number = n;
            emit UpgradeApplied(UPGRADE, target, from);
            _delegateGuarded(logic_, abi.encodeCall(IKernelLogic.kernelUpgraded, (from)));
        } else if (what == MIGRATE) {
            if (uint256(target) >> 160 != 0) revert NotSuccessor();
            address next = address(uint160(uint256(target)));
            _checkSuccessor(reg, next);
            bytes memory ret = _delegateGuarded(l.logic, abi.encodeCall(IKernelLogic.kernelGroup, ()));
            uint64 g = abi.decode(ret, (uint64));
            RegistryReads.checkAdmits(next, g);
            l.registry = next;
            emit UpgradeApplied(MIGRATE, target, from);
        } else {
            revert BadItem();
        }
    }

    /// A release's number and logic, its listed code hash checked against the logic's code now. Code that
    /// begins with 0xEF is an EIP-7702 delegation, never a deployed contract, and is refused.
    function _release(IRegistry reg, bytes32 id) private view returns (uint32 n, address logic_) {
        IRegistry.Entry memory e = reg.entry(id);
        if (e.category != VERSION) revert NotNewest();
        bytes32 codeHash;
        (n, logic_, codeHash) = abi.decode(e.data, (uint32, address, bytes32));
        if (logic_.code.length == 0) revert CodeChanged();
        if (Eip7702.isDelegation(logic_)) revert DelegatedCode();
        if (logic_.codehash != codeHash) revert CodeChanged();
    }

    /// `next` is a registry with code, other than the current one and no EIP-7702 delegation, that the
    /// current one lists as an open successor on the zero line with `next` and its code hash now as its
    /// data (an entry's id is the hash of its category, line and data, so the open id is that entry): a
    /// registry whose code changed since its listing is no successor.
    function _checkSuccessor(IRegistry reg, address next) private view {
        if (next == address(reg) || next.code.length == 0 || Eip7702.isDelegation(next)) revert NotSuccessor();
        bytes memory data = abi.encode(next, next.codehash);
        bytes32 id = keccak256(abi.encode(SUCCESSOR, bytes32(0), data));
        if (!reg.isOpen(id)) revert NotSuccessor();
    }

    /// Item `i` names this member on this chain: `found` is then `i`, `NamedTwice` if another already did.
    function _match(uint256 found, uint256 i, uint256 chainId, address member) private view returns (uint256) {
        if (chainId != block.chainid || member != address(this)) return found;
        if (found != type(uint256).max) revert NamedTwice();
        return i;
    }

    /// The one item naming this member, else `NotNamed`.
    function _found(uint256 found) private pure returns (uint256) {
        if (found == type(uint256).max) revert NotNamed();
        return found;
    }

    /// The logic's recorded run and count of stops, read under the guard.
    function _stopState(address impl) private returns (uint64 run, uint64 stops) {
        (run, stops) = abi.decode(_delegateGuarded(impl, abi.encodeCall(IKernelLogic.kernelStopState, ())), (uint64, uint64));
    }

    /// The logic's Stop under the guard, then its count of stops read again: unless it rose from
    /// `before`, the whole call reverts. `d` is the signed Stop's digest, or zero for the owner's call.
    function _stop(address impl, bytes32 d, uint64 before) private {
        _delegateGuarded(impl, abi.encodeCall(IKernelLogic.kernelStop, ()));
        (, uint64 stops) = _stopState(impl);
        if (stops <= before) revert NotStopped();
        emit OwnerStopApplied(d, stops);
    }

    /// The transfer names this member's strategy: exactly this member and every member it links to, each
    /// once at its address on its chain (`NotWhole` otherwise), as the logic reads them under the guard.
    /// Returns whether every member lives on this chain.
    function _whole(address impl, KernelMessages.Transfer calldata t) private returns (bool oneChain) {
        IKernelLogic.Link[] memory links;
        (links, oneChain) = abi.decode(
            _delegateGuarded(impl, abi.encodeCall(IKernelLogic.kernelLinks, ())), (IKernelLogic.Link[], bool)
        );
        uint256 count = t.members.length;
        uint256 n = links.length;
        // the message names exactly the member and its links before the loop, so the loop is bounded by
        // the logic's own count of links, which is that logic's own limit
        if (count != n + 1) revert NotWhole();
        for (uint256 k = 0; k < n; ++k) {
            uint256 seen;
            for (uint256 i = 0; i < count; ++i) {
                KernelMessages.TransferMember calldata m = t.members[i];
                if (m.member == links[k].member && m.chainId == links[k].chainId) ++seen;
            }
            if (seen != 1) revert NotWhole();
        }
    }

    /// One delegated call under the guard, from the fallback and the kernel's own paths; a revert is
    /// passed on unchanged, and the return data is returned.
    function _delegateGuarded(address impl, bytes memory data) private returns (bytes memory ret) {
        bytes32 base = KernelStore.SLOT;
        bytes4 changed = KernelChanged.selector;
        assembly ("memory-safe") {
            let snap := mload(0x40)
            mstore(snap, sload(IMPLEMENTATION_SLOT))
            for { let i := 0 } lt(i, 5) { i := add(i, 1) } {
                mstore(add(snap, shl(5, add(i, 1))), sload(add(base, i)))
            }
            let ok := delegatecall(gas(), impl, add(data, 0x20), mload(data), 0, 0)
            if iszero(ok) {
                returndatacopy(snap, 0, returndatasize())
                revert(snap, returndatasize())
            }
            let diff := xor(mload(snap), sload(IMPLEMENTATION_SLOT))
            for { let i := 0 } lt(i, 5) { i := add(i, 1) } {
                diff := or(diff, xor(mload(add(snap, shl(5, add(i, 1)))), sload(add(base, i))))
            }
            if diff {
                mstore(0, changed)
                revert(0, 4)
            }
            ret := mload(0x40)
            mstore(ret, returndatasize())
            returndatacopy(add(ret, 0x20), 0, returndatasize())
            mstore(0x40, add(add(ret, 0x20), and(add(returndatasize(), 31), not(31))))
        }
    }
}
