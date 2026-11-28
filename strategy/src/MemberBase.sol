// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IERC20} from "./interfaces/Protocols.sol";
import {Eip7702} from "./lib/Eip7702.sol";
import {StrategyMessages} from "./lib/StrategyMessages.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {KindMember, MAX_MEMBERS, MemberInit, StopBy} from "./Types.sol";

/*
 * What every strategy member shares: its initialisation, its readiness, the stops it follows,
 * money from a member on its chain, Circle's messages between members, the escape hatch, and the routing
 * of its modules.
 * - A member is a proxy that runs the kernel, created and initialised by the builder in one call; this
 *   contract is a LOGIC behind the kernel. The kernel holds the member's owner, its registry and its
 *   release, and calls `kernelInit` once, with what the builder hands it (`MemberInit`); every module
 *   function refuses a call outside an initialised member. The kernel's hooks (`IKernelLogic`) are
 *   answered here, but for the two an ownership transfer reaches, `kernelLinks` and `kernelTransferred`,
 *   which the member type's owner module answers.
 * - Its initialisation checks that the kind names this logic's member type at this member's index and
 *   this chain, that this code was built for this chain, and that the member's own address is the one
 *   the kind's addresses give it; then the member type checks its part of the profile on this chain and
 *   its parameters. Any refusal reverts the whole creation.
 * - Its links are every other member of the kind, in the kind's order, a leg's first its hub. A link is
 *   on this chain when the kind puts it on this chain's id; its Circle domain is the kind's. Links are
 *   written once, at initialisation; no setter exists.
 * - The fallback runs the member type's own modules' selectors, and nothing else, in the member's storage.
 * - The hub never announces itself: a leg's hub can always receive. A leg announces itself to every
 *   member on another chain, and receives no money from one before that member's announcement arrived.
 */
abstract contract MemberBase is MemberTransport {
    /// The chain this code was built for: a member runs it only there.
    uint256 public immutable CHAIN_ID;

    error BadModule();

    constructor(address usdc, uint8 memberType) MemberState(usdc, memberType) {
        CHAIN_ID = block.chainid;
    }

    /// A module's code hash as pinned, never empty, and never an EIP-7702 delegation (code beginning with
    /// 0xEF, which no deployed contract has): its holder could point it elsewhere.
    function _checkModule(address m, bytes32 h) internal view {
        if (h == bytes32(0) || h == keccak256("") || m.codehash != h || Eip7702.isDelegation(m)) revert BadModule();
    }

    /// This logic's member type (`MemberTypes`).
    function MEMBER_TYPE() external view returns (uint8) {
        return TYPE;
    }

    // ── routing ──────────────────────────────────────────────────────────────────────────────────────

    /// The member type's own modules' selectors (`_module`), and nothing else, run in this member's
    /// storage.
    fallback() external {
        address m = _module(msg.sig);
        if (m == address(0)) revert Unsupported();
        _delegate(m);
    }

    function _delegate(address m) internal {
        assembly ("memory-safe") {
            let p := mload(0x40)
            calldatacopy(p, 0, calldatasize())
            let ok := delegatecall(gas(), m, p, calldatasize(), 0, 0)
            returndatacopy(p, 0, returndatasize())
            if iszero(ok) { revert(p, returndatasize()) }
            return(p, returndatasize())
        }
    }

    /// Runs this call in module `m` and answers as it does (`_delegate`), from a view: what runs there is
    /// a view of the module, which writes nothing.
    function _delegateView(address m) internal view {
        function(address) internal run = _delegate;
        function(address) internal view asView;
        assembly ("memory-safe") {
            asView := run
        }
        asView(m);
    }

    /// Runs `data` in module `m`, in this member's storage, with this call's sender; reverts as it does.
    function _delegateTo(address m, bytes memory data) internal {
        (bool ok, bytes memory out) = m.delegatecall(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(out, 0x20), mload(out))
            }
        }
    }

    /// The module that runs selector `s` here, or zero.
    function _module(bytes4) internal view virtual returns (address) {
        return address(0);
    }

    // ── the kernel's hooks ───────────────────────────────────────────────────────────────────────────

    /// The kernel, once, at the member's creation: `data` is the builder's `MemberInit`.
    function kernelInit(bytes calldata data) external delegated {
        _init(abi.decode(data, (MemberInit)));
    }

    /// The kernel, after an upgrade to this logic: nothing to move.
    function kernelUpgraded(uint32) external delegated {}

    /// The kernel, for the owner's Stop: the member's recorded run stops, which raises its count of
    /// stops. A member already stopped refuses (`AlreadyStopped`), so no relayed Stop is a no-op. A leg
    /// with no run recorded stops too, at run 0: the owner may always stop a member it owns, so that a
    /// leg funded before its run reached it can still be revoked and leave by its local exit.
    function kernelStop() external delegated {
        if (ControlStore.get().revoked) revert AlreadyStopped();
        _kernelStop();
    }

    /// The kernel, before and after the owner's Stop: the member's recorded run and its count of stops.
    function kernelStopState() external view delegated returns (uint64 runEpoch, uint64 stopCount) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        return (c.runEpoch, c.stopCount);
    }

    /// The kernel, before a migration applies: the group of the member's recorded run. A member migrates
    /// only from a run recorded in a group the successor registry keys (not stopped there).
    function kernelGroup() external view delegated returns (uint64) {
        return ControlStore.get().group;
    }

    /// A leg stops its recorded run by the owner, as the hatch does, and tells its hub.
    function _kernelStop() internal virtual {
        _stopAndTell(ControlStore.get().runEpoch, StopBy.OWNER);
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    /// The kind's member at `init.index` must be this logic's type on this chain, which must be the one
    /// this code was built for, at the address the kind's addresses give it. The hub is member 0 and
    /// every other is a leg. The links are every other member in the kind's order (a leg's hub first): 1
    /// to 4, none zero, none twice. Then the member type's own checks and storage; then a leg announces
    /// itself at once to every member on another chain.
    function _init(MemberInit memory init) internal {
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint256 n = init.members.length;
        uint256 me = init.index;
        if (init.addresses.length != n || me >= n || init.addresses[me] != address(this)) revert BadLinks();
        KindMember memory self = init.members[me];
        if (self.memberType != TYPE || (me == 0) != _isHub()) revert WrongMember();
        if (self.chainId != block.chainid || block.chainid != CHAIN_ID) revert WrongChain();
        if (n < 2 || n > MAX_MEMBERS) revert BadLinks();
        uint8 local;
        uint8 k;
        for (uint256 j = me == 0 ? 1 : 0; j < n; j = _next(j, me)) {
            address l = init.addresses[j];
            if (l == address(0) || l == address(this)) revert BadLinks();
            for (uint256 i; i < k; ++i) {
                if (m.links[i] == l) revert BadLinks();
            }
            m.links[k] = l;
            m.linkDomains[k] = init.members[j].cctpDomain;
            uint256 chain = init.members[j].chainId;
            // this release keeps each link's chain id in 64 bits
            if (chain > type(uint64).max) revert BadLinks();
            m.linkChains[k] = uint64(chain);
            if (init.members[j].chainId == block.chainid) local |= uint8(1 << k);
            ++k;
        }
        m.linkCount = k;
        m.localLinks = local;
        _initMember(init);
        if (_isHub()) return;
        for (uint8 j; j < k; ++j) {
            if (local & (1 << j) == 0) _sendReady(j, true);
        }
    }

    /// The member after `j` other than `me`, from 0 for a leg (its hub first), from 1 for the hub.
    function _next(uint256 j, uint256 me) private pure returns (uint256) {
        return j + 1 == me ? j + 2 : j + 1;
    }

    /// The member type's part of the profile and its parameters, checked on this chain and stored.
    function _initMember(MemberInit memory init) internal virtual;

    // ── readiness ────────────────────────────────────────────────────────────────────────────────────

    /// Anyone, in any state: a leg resends its READY to member `k` on another chain. Reverts as Circle
    /// does.
    function announceReady(uint8 k) external {
        if (_isHub() || k >= MemberStore.get().linkCount || _isLocal(k)) revert NotAllowed();
        _sendReady(k, false);
    }

    /// Whether member `k` can receive money from this one.
    function ready(uint8 k) external view returns (bool) {
        return _ready(k);
    }

    /// A READY Circle refused (paused) is `ReadyPending`: nothing went, `announceReady` resends it.
    function _sendReady(uint8 k, bool soft) internal {
        if (_message(k, StrategyMessages.ready(_number()), FINALITY_STANDARD, soft)) emit ReadySent(k);
        else emit ReadyPending(k);
    }

    // ── money from a member on this chain ────────────────────────────────────────────────────────────

    /// A member on this chain, in every state: pulls `amount` of USDC it allowed and counts it.
    function receiveLocal(uint256 amount) external nonReentrant {
        uint8 k = _linkOf(msg.sender);
        if (!_isLocal(k)) revert BadMessage();
        TransferStore.get().receivedFrom[k] += amount;
        if (!IERC20(USDC).transferFrom(msg.sender, address(this), amount)) revert NotAllowed();
        _onCredit(amount);
        emit ReceivedFromLink(k, amount, 0);
    }

    // ── the hub's stop of a leg on its chain ─────────────────────────────────────────────────────────

    /// A leg's hub, on this chain: a leg not yet revoked stops the run it records, whatever run the hub
    /// names (the leg and its hub may be one run apart: the owner's run reaches the leg by its own
    /// message), as the hub's STOP from another chain does.
    function stopFromHub(uint8 by) external nonReentrant {
        _fromLocalHub();
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.revoked) _stop(c.runEpoch, by);
    }

    // ── the escape hatch ─────────────────────────────────────────────────────────────────────────────

    /// Anyone, once the registry stopped this member's group (DLTX's check-ins stopped) and a run is
    /// recorded: the run stops and the unwind begins. A leg then tells its hub; a failure to tell is kept
    /// pending for `tellHub`. A leg stopped already is left as it is: the hatch never restarts an unwind
    /// that ended.
    function stopStopped() external virtual {
        _hatchOpen();
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.revoked) _stopAndTell(c.runEpoch, StopBy.HATCH);
    }

    /// Anyone: tells the hub of a stop it was not yet told of. Reverts as the hub or Circle does. No lock:
    /// the hub may answer with a call back here (its stop), and a second tell is harmless.
    function tellHub() external {
        uint8 by = ControlStore.get().tellPending;
        if (_isHub() || by == 0) revert NotAllowed();
        _tellHub(by, false);
    }

    // ── Circle's messages between members ────────────────────────────────────────────────────────────

    /// Circle's MessageTransmitterV2 delivers a member's message (CCTP V2's handler interface). READY and
    /// REPORT only finalized; STOP at any finality: a stop is only ever safer. A leg acts on its hub's
    /// STOP of any run, by stopping the recorded run, and only while not revoked; a STOP that changes
    /// nothing still completes the delivery. No message carries a run: a leg learns its run from its
    /// owner alone.
    function handleReceiveFinalizedMessage(uint32 sourceDomain, bytes32 sender, uint32 finality, bytes calldata body)
        external
        nonReentrant
        returns (bool)
    {
        _receive(sourceDomain, sender, finality, body);
        return true;
    }

    function handleReceiveUnfinalizedMessage(uint32 sourceDomain, bytes32 sender, uint32, bytes calldata body)
        external
        nonReentrant
        returns (bool)
    {
        _receive(sourceDomain, sender, 0, body);
        return true;
    }

    /// From a link on another chain only, on its own domain, through Circle's transmitter.
    function _receive(uint32 sourceDomain, bytes32 sender, uint32 finality, bytes calldata body) internal {
        if (msg.sender != MESSAGE_TRANSMITTER || uint256(sender) >> 160 != 0) revert BadMessage();
        uint8 k = _linkOf(address(uint160(uint256(sender))));
        if (_isLocal(k) || MemberStore.get().linkDomains[k] != sourceDomain) revert BadMessage();
        bytes32 tag = StrategyMessages.tagOf(body);
        bool finalized = finality >= FINALITY_STANDARD;
        bool hub = _isHub();
        if (tag == StrategyMessages.READY) {
            if (!finalized) revert BadMessage();
            MemberStore.get().readyLinks |= uint8(1 << k);
            emit LinkReady(k);
        } else if (tag == StrategyMessages.STOP) {
            (uint64 epoch, uint8 by) = StrategyMessages.decodeStop(body);
            if (hub) {
                _onStopMessage(k, epoch);
            } else {
                if (k != 0) revert BadMessage();
                // a leg already revoked hears nothing new; a stop of any run (a later one, the owner's
                // run not yet relayed here; an earlier one, late) stops the recorded one, never moving it
                ControlStore.ControlLayout storage c = ControlStore.get();
                if (!c.revoked) _stop(c.runEpoch, by);
            }
        } else if (tag == StrategyMessages.REPORT) {
            if (!finalized) revert BadMessage();
            _onReport(k, body);
        } else {
            revert BadMessage();
        }
    }

    /// The hub stores a leg's report; any other member refuses one.
    function _onReport(uint8, bytes calldata) internal virtual {
        revert BadMessage();
    }

    /// The hub hears of a leg's stop; any other member refuses one from a sister leg.
    function _onStopMessage(uint8, uint64) internal virtual {
        revert BadMessage();
    }

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// The owner, the registry and the release number (the kernel's), the member type, and the links
    /// with their Circle domains.
    function memberInfo()
        external
        view
        returns (
            address owner,
            address registry,
            uint32 number,
            uint8 memberType,
            address[] memory links,
            uint32[] memory linkDomains
        )
    {
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        links = new address[](n);
        linkDomains = new uint32[](n);
        for (uint8 k; k < n; ++k) {
            (links[k], linkDomains[k]) = (m.links[k], m.linkDomains[k]);
        }
        return (_owner(), address(_registry()), _number(), TYPE, links, linkDomains);
    }

    function control()
        external
        view
        returns (
            uint64 runEpoch,
            uint64 group,
            bool runActive,
            bool revoked,
            bool unwinding,
            uint64 unwindStartedAt,
            uint64 stopCount
        )
    {
        ControlStore.ControlLayout storage c = ControlStore.get();
        return (c.runEpoch, c.group, c.runActive, c.revoked, c.unwinding, c.unwindStartedAt, c.stopCount);
    }

    /// USDC sent to, received from, and Circle's fees on what came from, each link, ever.
    function counters()
        external
        view
        returns (uint256[MAX_MEMBERS - 1] memory sentTo, uint256[MAX_MEMBERS - 1] memory receivedFrom, uint256[MAX_MEMBERS - 1] memory feesFrom)
    {
        TransferStore.TransferLayout storage y = TransferStore.get();
        return (y.sentTo, y.receivedFrom, y.feesFrom);
    }
}
