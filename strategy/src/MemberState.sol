// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IKernelLogic} from "./kernel/IKernelLogic.sol";
import {IERC20, IMessageTransmitterV2, ITokenMessengerV2} from "./interfaces/Protocols.sol";
import {IHubLink, IKernelOwner, ILeg} from "./interfaces/IMember.sol";
import {KernelStore} from "./kernel/KernelStore.sol";
import {IRegistry} from "./registry/IRegistry.sol";
import {RegistryReads} from "./lib/RegistryReads.sol";
import {LegReport, LegStatus, StrategyMessages} from "./lib/StrategyMessages.sol";
import {Holding, MAX_MEMBERS, MemberTypes, Profile, Section} from "./Types.sol";

/*
 * THE STORAGE NAMESPACES of a strategy member, each at its ERC-7201 slot, beside the kernel's own (its
 * owner, its registry, its release), which no member code writes. A later version adds a field only at
 * the end of a namespace, or a new namespace for a new module; it never moves, reorders or reuses one.
 */

/// The members a member moves money and messages with, and its index in its kind, fixed at its creation.
library MemberStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.member")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x244c09985b22786d4759ad579d507f85fa72404909209e441c50396ef6b71700;

    /// @custom:storage-location erc7201:dltx.strategy.member
    struct MemberLayout {
        uint8 linkCount;
        uint8 localLinks; // bit k: link k lives on this chain
        uint8 readyLinks; // bit k: link k's finalized READY arrived
        address[MAX_MEMBERS - 1] links; // every other member; a leg's link 0 is its hub
        uint32[MAX_MEMBERS - 1] linkDomains; // each link's chain, as its Circle domain
        uint64[MAX_MEMBERS - 1] linkChains; // each link's chain id
    }

    function get() internal pure returns (MemberLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/// Who may operate the member, and the run it follows.
library ControlStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.control")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x0293aba7bec37353d53347bcfaeff4db29d806b80ddd1222e6700c2d342c4600;

    /// @custom:storage-location erc7201:dltx.strategy.control
    struct ControlLayout {
        uint64 runEpoch; // the run recorded: the hub's next run raises it by one; a leg's only rises
        uint64 group; // that run's execution group
        bool runActive; // the hub: its run is going
        bool revoked; // the execution key may not act; lifted only by the owner's allow
        bool unwinding; // anyone may drive the unwind; clears itself once settled
        uint64 unwindStartedAt;
        uint8 stopBy; // who began the unwind (`StopBy`)
        uint8 tellPending; // a leg: the `StopBy` of a stop its hub was not yet told of; 0 none
        uint64 stopCount; // the count of stops: every stop that changed something, and the owner's every stop
        uint64 stopGroup; // the group of the run recorded when the member was last revoked, which the local exit's gate reads
        uint256 lock;
        uint8 stopTellPending; // the hub: bit k, link k on another chain not yet told of the stop
    }

    function get() internal pure returns (ControlLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/// The money between members, per pair, cumulative, in USDC units; and the daily fee budget.
library TransferStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.transfers")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x20b8c4f07e17c84fb3583eca843130bcfc1a9f90d13dea5c8b199bb407f74f00;

    /// @custom:storage-location erc7201:dltx.strategy.transfers
    struct TransferLayout {
        uint256[MAX_MEMBERS - 1] sentTo; // gross: what this member burned or transferred to link k
        uint256[MAX_MEMBERS - 1] receivedFrom; // gross: what link k sent that reached this member
        uint256[MAX_MEMBERS - 1] feesFrom; // Circle's executed fee on link k's burns to this member
        uint64 feeDay;
        uint96 feeToday;
        uint96 feeYesterday;
        uint64 reportSeq; // a leg's report sequence number
        uint64 opCount; // every call that can change a holding other than a move between members
        uint64 lastMoveBlock; // a leg: the block of its latest move between its chain and its venue
        // The hub: the part of its USDC balance its own counted moves explain. It grows by every credit
        // from a member (net of Circle's fee) and by what the hub's own code books as the owner's capital;
        // it shrinks by everything the hub sends out (to a member, to its owner). Its balance above it is
        // money nobody's counted move explains, treated as the owner's capital, never as explained. An
        // outflow larger than it spends that unexplained money too, so it stops at zero.
        uint256 booked;
        // A leg: it paid its owner by its local exit while this stop holds. Its unwind then sends no
        // money of its own; the owner's Allow clears it.
        bool localExited;
    }

    function get() internal pure returns (TransferLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/*
 * A member's events, errors and internals: the base of every member implementation (through
 * `MemberBase`) and of every module, which runs by DELEGATECALL in a member's storage. All state lives in
 * the namespaces above; this contract declares no storage of its own.
 *
 * A strategy's members are its hub and up to 4 legs, each knowing every other: a leg's link 0 is its hub,
 * then its sister legs; a hub's links are its legs. A member moves money only to its links (counted per
 * pair) and, the hub only, to its owner.
 *
 * ONE LIFECYCLE, no open or closed state. `revoked`: the execution key may not act, lifted only by the
 * owner. `unwinding`: anyone may drive a reduce-only unwind whose money goes only home; it clears itself
 * once the member is settled. A stop sets both. A leg records a run only from the owner's signed run or
 * call, only above the run it records and only with no position open; a stop acts only on the run
 * recorded, and never moves it.
 *
 * ONE BEHAVIOUR WHEREVER IT RUNS. A member's code is its logic and the modules it reaches by
 * DELEGATECALL, each compiled on its own: a virtual function resolves in the contract that calls it, so
 * the same internal could act one way in the logic and another in a module. Every internal that changes
 * the frame's state (a stop, a credit) is therefore non-virtual and
 * chooses by the member type each piece of code is built for, hub or leg. The only virtual reads,
 * `_holdings` and `_status`, are called by `_report`, and only the contract holding a member type's
 * `report()` calls it and defines them; elsewhere they revert.
 *
 * THE KERNEL. A member is a proxy whose kernel holds its owner, its owner generation, its
 * registry and its release number; the member reads them there and never keeps a copy, so a migration
 * to another registry is followed at once. A member is initialised once its kernel has an owner: a logic's or a module's own storage never
 * has one, so none of their functions that read a member ever runs there.
 */
abstract contract MemberState {
    // ── Circle CCTP V2, the same addresses on every chain a member lives on ───────────────────────────
    address internal constant TOKEN_MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    address internal constant MESSAGE_TRANSMITTER = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    uint32 internal constant FINALITY_FAST = 1000; // "confirmed": the fast transfer, with a fee
    uint32 internal constant FINALITY_STANDARD = 2000; // "finalized": no fee
    /// Gas handed to Circle when a message is tried rather than required.
    uint256 internal constant NOTIFY_GAS = 100_000;
    /// The most of Circle's minimum fee a burn accepts: 10 bp. Above it, a burn waits rather than paying.
    uint256 internal constant MIN_FEE_CAP_BP = 10;
    /// The most one Circle message burns on the way home: under Circle's per-message burn limit, so a
    /// larger balance leaves in parts rather than in one burn Circle refuses for ever.
    uint256 internal constant BURN_CHUNK = 1_000_000e6;
    bytes4 internal constant MIN_FEE_SELECTOR = bytes4(keccak256("getMinFeeAmount(uint256)"));
    /// CCTP V2's message layout: the header, then a burn's body (TokenMessengerV2's BurnMessageV2).
    uint256 internal constant HEADER = 148;
    uint256 internal constant BURN_BODY = 228;
    /// USDC a settled member may still hold: 0.01 USDC.
    uint256 internal constant DUST_USDC = 10_000;
    /// A leg type's own view of whether it holds no open position, so may take a run.
    bytes4 internal constant RUN_ADMISSIBLE_SELECTOR = bytes4(keccak256("runAdmissible()"));
    /// The gas that read is given, over twice the heaviest measured (the Hyperliquid leg's, cold, about
    /// 62,000; the AAVE leg's about 42,000), and the least a caller must leave for it.
    uint256 internal constant RUN_READ_GAS = 150_000;
    uint256 internal constant RUN_READ_FLOOR = RUN_READ_GAS * 64 / 63 + 5_000;
    /// A leg type's own view of whether it is flat enough for its local exit, read with the same gas.
    bytes4 internal constant EXIT_READY_SELECTOR = bytes4(keccak256("exitReady()"));

    /// This chain's Circle USDC, the only money that moves between members.
    address internal immutable USDC;
    /// The member type this code is built for (`MemberTypes`).
    uint8 internal immutable TYPE;

    event ReadySent(uint8 indexed link);
    event ReadyPending(uint8 indexed link);
    event LinkReady(uint8 indexed link);
    event Sent(uint8 indexed link, uint256 amount, uint256 maxFee, uint32 finality);
    event ReceivedFromLink(uint8 indexed link, uint256 amount, uint256 fee);
    /// A Circle mint here from a burn of no member, net of Circle's fee: at a leg the leg's cash, at the
    /// hub the owner's capital (the hub's balance above its counted moves). Nothing is booked for it.
    event ReceivedFromOutside(address indexed from, uint32 sourceDomain, uint256 amount);
    event ReportSent(uint64 seq);
    event RunRecorded(uint64 indexed runEpoch, uint64 group);
    event Stopped(uint64 indexed runEpoch, uint8 by);
    event ExecutionAllowed(uint64 indexed runEpoch);
    event Unwound(uint64 indexed runEpoch);
    event HubToldPending();
    event HubTold();
    /// A leg's local exit paid `amount` of `token` to the owner on this chain (`token` 0: the chain's
    /// native coin).
    event LocalExitPaid(address token, uint256 amount);

    error BadLinks();
    error WrongMember();
    error WrongChain();
    error NotExecution();
    error NotAllowed();
    error NotOwner();
    error NotReady();
    error Unwinding();
    error Revoked();
    error NoRun();
    /// The owner's Allow names another run than the one the member records.
    error WrongRun();
    /// The owner's Allow names another count of stops than the member's now.
    error StaleStop();
    /// A member a change reaches has another owner or owner generation than the member that sends it.
    error OwnersDiffer();
    error AlreadyStopped();
    error GroupNotStopped();
    error BadMessage();
    error FeeAboveCap();
    error OverFeeBudget();
    error Reentrancy();
    error Unsupported();
    error ZeroAmount();
    error GasTooLow();
    error BadProfile();
    error RunNotAdmitted();

    /// `usdc`: this chain's USDC; `memberType`: the member type the code is built for.
    constructor(address usdc, uint8 memberType) {
        USDC = usdc;
        TYPE = memberType;
    }

    modifier nonReentrant() {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.lock == 1) revert Reentrancy();
        c.lock = 1;
        _;
        c.lock = 0;
    }

    /// The run's group key, while the member is neither unwinding nor revoked.
    modifier onlyExecution() {
        _checkExecution();
        _;
    }

    /// A function that reads a member runs only in an initialised member's storage: never in a module's
    /// or a logic's own, nor in a proxy whose kernel has no owner yet.
    modifier delegated() {
        if (KernelStore.get().owner == address(0)) revert NotAllowed();
        _;
    }

    /// The member's own call only (`NotAllowed`): a step it runs as a call on itself, inside a `try`, so
    /// that its failure undoes only that step.
    modifier onlySelf() {
        if (msg.sender != address(this)) revert NotAllowed();
        _;
    }

    /// A call that can change a holding: counted in `opCount`.
    modifier counted() {
        ++TransferStore.get().opCount;
        _;
    }

    // ── who may act ────────────────────────────────────────────────────────────────────────────────────

    /// Not unwinding, not revoked, a run recorded (the hub: and going), and the caller the registry's
    /// key for that run's group.
    function _checkExecution() internal view {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.unwinding) revert Unwinding();
        if (c.revoked) revert Revoked();
        if (c.runEpoch == 0 || (_isHub() && !c.runActive)) revert NoRun();
        if (msg.sender != _registry().executionKey(c.group)) {
            revert NotExecution();
        }
    }

    /// Who may send a leg's report: while a run is recorded and the leg is neither unwinding nor revoked,
    /// the run's execution key only, so that no other report can take the place of the one a valuation
    /// reads (a stored report is the latest one, and must be observed right after the hub's snapshot);
    /// anyone otherwise (before any run, while unwinding or revoked). Reverts as `_checkExecution`.
    function _checkReporter() internal view {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.runEpoch != 0 && !c.unwinding && !c.revoked) _checkExecution();
    }

    /// While unwinding or revoked, the unwind's fixed rules are open to anyone.
    function _permissionless() internal view returns (bool) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        return c.unwinding || c.revoked;
    }

    /// The owner, as the kernel holds it.
    function _owner() internal view returns (address) {
        return KernelStore.get().owner;
    }

    /// The owner's generation, as the kernel holds it: every owner message names it.
    function _generation() internal view returns (uint64) {
        return KernelStore.get().generation;
    }

    /// The registry, as the kernel holds it now.
    function _registry() internal view returns (IRegistry) {
        return IRegistry(KernelStore.get().registry);
    }

    /// The release number the member runs, as the kernel holds it: every message carries it.
    function _number() internal view returns (uint32) {
        return KernelStore.get().number;
    }

    /// The owner's authority: a call from the owner on this chain.
    function _fromOwner() internal view {
        if (msg.sender != _owner()) revert NotOwner();
    }

    /// Member `other`'s kernel answers this member's owner and owner generation; else `OwnersDiffer`.
    /// Members change owners one by one, so one member's owner never speaks for another unchecked.
    function _sameOwner(address other) internal view {
        IKernelOwner k = IKernelOwner(other);
        if (k.owner() != _owner() || k.generation() != _generation()) revert OwnersDiffer();
    }

    /// The owner's Allow, one rule at every member, the hub and each leg alike: on the run the member
    /// records (run 0 at a leg before any; `WrongRun` for another) and at its count of stops now
    /// (`StaleStop` otherwise, so any stop since voids an Allow signed or decided before it), the
    /// execution key may act again. It lifts this member's stop only; an unwind under way is left to clear
    /// itself. A tell of that stop still pending is dropped with it: told later, it would name a run the
    /// member now runs. So is a leg's local exit's hold on its unwind's own sends: the local exit is
    /// that stop's.
    function _allow(uint64 runEpoch, uint64 stopCount) internal nonReentrant {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (runEpoch != c.runEpoch) revert WrongRun();
        if (stopCount != c.stopCount) revert StaleStop();
        c.revoked = false;
        c.tellPending = 0;
        TransferStore.get().localExited = false;
        emit ExecutionAllowed(runEpoch);
    }

    /// The hub pays its owner on this chain; a leg pays its owner only by its local exit.
    function _payOwner(uint256 amount) internal {
        if (!_isHub()) revert NotAllowed();
        if (amount == 0) return;
        _unbook(amount);
        if (!IERC20(USDC).transfer(_owner(), amount)) revert NotAllowed();
    }

    /// What leaves the hub leaves `booked` first, never below zero (see `TransferStore.booked`).
    function _unbook(uint256 amount) internal {
        if (!_isHub()) return;
        TransferStore.TransferLayout storage y = TransferStore.get();
        y.booked = y.booked > amount ? y.booked - amount : 0;
    }

    /// A leg's hub on this chain is the caller; else `NotAllowed`.
    function _fromLocalHub() internal view {
        if (_isHub() || !_isLocal(0) || msg.sender != MemberStore.get().links[0]) revert NotAllowed();
    }

    /// This member type's section of the profile (`BadProfile` without one), and the profile's
    /// underlying.
    function _section(bytes memory profile) internal view returns (Section memory, bytes32) {
        Profile memory p = abi.decode(profile, (Profile));
        uint256 n = p.sections.length;
        for (uint256 i; i < n; ++i) {
            if (p.sections[i].memberType == TYPE) return (p.sections[i], p.underlying);
        }
        revert BadProfile();
    }

    function _isHub() internal view returns (bool) {
        return TYPE == MemberTypes.HUB;
    }

    // ── links and readiness ──────────────────────────────────────────────────────────────────────────

    /// Whether member `k` can receive: a leg's hub at once, a member on this chain once its code is there,
    /// a member on another chain once its finalized READY arrived.
    function _ready(uint8 k) internal view returns (bool) {
        MemberStore.MemberLayout storage m = MemberStore.get();
        if (k >= m.linkCount) return false;
        if (k == 0 && !_isHub()) return true;
        if (_isLocal(k)) return m.links[k].code.length > 0;
        return m.readyLinks & (1 << k) != 0;
    }

    /// The strategy as the kernel reads it before an ownership transfer: its links in order, each on its
    /// chain, and whether every link lives on this chain.
    function _kernelLinks() internal view returns (IKernelLogic.Link[] memory links, bool oneChain) {
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 count = m.linkCount;
        links = new IKernelLogic.Link[](count);
        for (uint256 k = 0; k < count; ++k) {
            links[k] = IKernelLogic.Link(m.linkChains[k], m.links[k]);
        }
        oneChain = m.localLinks == uint8((uint256(1) << count) - 1);
    }

    function _isLocal(uint8 k) internal view returns (bool) {
        return MemberStore.get().localLinks & (1 << k) != 0;
    }

    function _linkOf(address a) internal view returns (uint8 k) {
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        for (; k < n; ++k) {
            if (m.links[k] == a) return k;
        }
        revert BadMessage();
    }

    // ── runs and stops ───────────────────────────────────────────────────────────────────────────────

    /// The leg type's own `runAdmissible()`, read by a call to itself given `RUN_READ_GAS`: no debt, no
    /// position, nothing in flight. A read that fails or answers otherwise than true is not. `LowGas`
    /// when the caller left too little gas for the read, so a starved delivery reverts, to be retried.
    function _runAdmissible() internal view returns (bool) {
        return _selfRead(RUN_ADMISSIBLE_SELECTOR);
    }

    /// The leg's own view `sel`, a bool, read by a call to itself given `RUN_READ_GAS`, as
    /// `_runAdmissible` reads it.
    function _selfRead(bytes4 sel) internal view returns (bool ok) {
        if (gasleft() < RUN_READ_FLOOR) revert RegistryReads.LowGas();
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := staticcall(RUN_READ_GAS, address(), 0, 4, 0, 0x20)
            ok := and(ok, and(iszero(lt(returndatasize(), 0x20)), eq(mload(0), 1)))
        }
    }

    /// Stops run `epoch`: the key revoked (a member not revoked yet keeps its run's group as the local
    /// exit's, `stopGroup`), the unwind begun unless it already was, the count of stops raised. A stop
    /// never moves the run epoch, and one that changes nothing does nothing at all: a stop of another run
    /// than the one recorded, or of a run already revoked and unwinding. Returns whether the unwind began
    /// here.
    function _stop(uint64 epoch, uint8 by) internal returns (bool began) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (epoch != c.runEpoch || (c.revoked && c.unwinding)) return false;
        if (!c.revoked) {
            c.revoked = true;
            c.stopGroup = c.group;
        }
        if (!c.unwinding) {
            c.unwinding = true;
            c.unwindStartedAt = uint64(block.timestamp);
            c.stopBy = by;
            began = true;
        }
        ++c.stopCount;
        emit Stopped(epoch, by);
    }

    /// The escape hatch is open: a run recorded, and the registry stopped its group (DLTX's check-ins
    /// stopped), or failed to say it did not. Reverts otherwise.
    function _hatchOpen() internal view {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.runEpoch == 0) revert NoRun();
        if (!_readStopped(c.group)) revert GroupNotStopped();
    }

    // ── the registry's reads an exit makes ───────────────────────────────────────────────────────────

    /// Whether the registry stopped `group`: a read that fails, or answers a word other than 0 or 1,
    /// reads stopped, so that no registry can keep the hatch shut. `LowGas` when the caller left too
    /// little gas for the read.
    function _readStopped(uint64 group) internal view returns (bool) {
        if (gasleft() < RegistryReads.FLOOR) revert RegistryReads.LowGas();
        return RegistryReads.stopped(address(_registry()), group);
    }

    /// A run or the member admitted into `group`: refused unless the registry has a key for it (`NoKey`)
    /// and has not stopped it, nor failed to say it did not (`GroupStopped`). A read that fails admits
    /// nothing. `LowGas` when the caller left too little gas for both reads. Never an exit's read.
    function _checkAdmits(uint64 group) internal view {
        RegistryReads.checkAdmits(address(_registry()), group);
    }

    /// The registry's fee address: a read that fails, or answers a word that is not an address, reads no
    /// fee address, so that no registry can hold back a payment to the owner (the fee is deferred or
    /// forgiven instead). `LowGas` when the caller left too little gas for the read.
    function _readFeeAddress() internal view returns (address) {
        if (gasleft() < RegistryReads.FLOOR) revert RegistryReads.LowGas();
        (bool ok, uint256 w) = RegistryReads.word(address(_registry()), IRegistry.feeAddress.selector, 0, 4);
        return ok && w >> 160 == 0 ? address(uint160(w)) : address(0);
    }

    // ── the local exit ───────────────────────────────────────────────────────────────────────────────

    /// The local exit's gate, at every leg type: the leg revoked (else `NotAllowed`), the registry stopped
    /// the group of the run it recorded when it was revoked (`stopGroup`: a run recorded since, while the
    /// stop holds, moves it not) by the hatch's own read (else `GroupNotStopped`), and the leg flat by its
    /// type's `exitReady()`, read by a call to itself (else `NotAllowed`; a read that fails is not ready).
    /// `LowGas` when the caller left too little gas for a read. Then recorded: from now on, until the
    /// owner's Allow, the leg's unwind sends no money of its own. A local exit once begun needs the group
    /// stopped no more: its later calls finish it (a move HyperCore applies later) even after the group's
    /// key checks in again, since the leg's money then goes to its owner alone.
    function _localExitGate() internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.revoked) revert NotAllowed();
        if (!TransferStore.get().localExited && !_readStopped(c.stopGroup)) revert GroupNotStopped();
        if (!_selfRead(EXIT_READY_SELECTOR)) revert NotAllowed();
        TransferStore.get().localExited = true;
    }

    /// The leg's whole balance of `token` to its owner on this chain, best-effort: a balance that can't be
    /// read, or a transfer the token refuses, pays nothing and never reverts. Whether it paid.
    function _payLocal(address token) internal returns (bool) {
        (bool ok, bytes memory r) = token.staticcall(abi.encodeCall(IERC20.balanceOf, (address(this))));
        if (!ok || r.length < 32) return false;
        uint256 b = abi.decode(r, (uint256));
        if (b == 0) return false;
        (ok, r) = token.call(abi.encodeCall(IERC20.transfer, (_owner(), b)));
        if (!ok || (r.length != 0 && (r.length != 32 || abi.decode(r, (uint256)) != 1))) return false;
        emit LocalExitPaid(token, b);
        return true;
    }

    // ── money between members ────────────────────────────────────────────────────────────────────────

    /// This member's USDC: its whole balance, wherever it came from.
    function _usdcHeld() internal view returns (uint256) {
        return IERC20(USDC).balanceOf(address(this));
    }

    /// A member move credited here (`receiveLocal`, a member's mint, net of Circle's fee): the hub books
    /// it, so its own balance is explained by its counted moves; a leg's holdings are its balance.
    function _onCredit(uint256 net) internal {
        if (_isHub()) TransferStore.get().booked += net;
    }

    // ── reports ──────────────────────────────────────────────────────────────────────────────────────

    /// A leg's holdings, the block of the reading on the venue it reads, and the block of its latest move
    /// between its chain and its venue. Defined by the contract that reports.
    function _holdings() internal view virtual returns (Holding[] memory, uint64, uint64) {
        revert Unsupported();
    }

    /// A leg's status. Defined by the contract that reports, from `_legStatus`.
    function _status() internal view virtual returns (LegStatus memory) {
        revert Unsupported();
    }

}
