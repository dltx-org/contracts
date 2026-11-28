// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IERC20} from "./interfaces/Protocols.sol";
import {ILeg} from "./interfaces/IMember.sol";
import {FeeMath} from "./lib/FeeMath.sol";
import {PriceSource, PriceSourcePin} from "./lib/PriceSource.sol";
import {LegReport, StrategyMessages} from "./lib/StrategyMessages.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {Assets, MAX_MEMBERS, PricePin, Profile, Settings} from "./Types.sol";

/*
 * THE HUB'S STORAGE NAMESPACES, each at its ERC-7201 slot, beside the member's own. A later version adds
 * a field only at the end of a namespace, or a new namespace; it never moves, reorders or reuses one.
 * The hub's booked balance is the member's `TransferStore.booked`: there is no second book.
 */

/// The fee: its rates and bounds, the high-water mark, the fees set aside, the strategy's asset profile and its price pins, the fee's snapshot, and the owner's request to withdraw.
library HubFeeStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hub.fee")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0xcb360f0f081006e5bf7530a54c9b45ee76442efc620728072ddee89ff58d0200;

    /// @custom:storage-location erc7201:dltx.strategy.hub.fee
    struct HubFeeLayout {
        uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
        uint16 feeBudgetBp; // the most Circle's fees may take in any 24 hours, bp of the USDC before
        uint16 feeRateBp; // the performance fee now, bp of the profit above the mark
        uint64 lastFeeAt; // the last non-zero fee charged; the creation at first
        int256 mark; // USDC units: the value above which profit is new; never below 0
        uint256 feeOwed; // fees charged whose transfer failed: outside the value, paid by `claimFee`
        // a performance rate raise waiting for a charge on a value snapshotted after it that leaves no
        // profit earned before it above the mark; 0 for none
        uint16 pendingFeeRateBp;
        uint64 pendingFeeRateAt; // when the performance raise waiting was set
        bytes32 profile; // the profile's registry entry id: the creation's, then the owner's switch's
        PriceSourcePin[] priceSources; // the profile's price pins, copied with it at creation or switch
        uint64 snapshotAt;
        mapping(uint8 => bytes) snapshots; // link k on this chain: its `holdings()` at `snapshotAt`
        // the owner's latest request to withdraw in the current run, in USDC units (`type(uint256).max`:
        // everything; 0: none); a new run starts with none
        uint256 withdrawRequested;
        // the owner's payout setting: collect (true) or compound
        bool collect;
        // the profit the capped charge recognised, net of its fee, not yet collected: never above the mark
        uint256 collectable;
        // the registry `profile` was read from (the member's at the creation or the switch): a switch reads
        // the profile in use there, an add-only registry's entry readable for good, wherever it migrated
        address profileRegistry;
    }

    function get() internal pure returns (HubFeeLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/// Each leg's latest report, and whether the owner reset its stream.
library HubReportStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hub.reports")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x09c8de3c9dc09435453c1392d1a51a9df3bb6c3b063342d6f6be06ff83507f00;

    /// A leg's report of the highest sequence number received: its observation time (the leg's clock,
    /// inside the report) and its arrival time (the hub's), kept apart.
    struct StoredReport {
        uint64 seq;
        uint64 observedAt;
        uint64 receivedAt;
        bytes body;
    }

    /// @custom:storage-location erc7201:dltx.strategy.hub.reports
    struct HubReportLayout {
        mapping(uint8 => StoredReport) reports;
        // when the owner reset link k's report stream (0: not reset since its last report kept): its next
        // report observed at or after it is kept whatever its sequence number
        mapping(uint8 => uint64) streamResetAt;
    }

    function get() internal pure returns (HubReportLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/// The unwind: what it has paid and charged.
library HubUnwindStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hub.unwind")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x1977a1db987b0cf90f459e89d2425492c5366ac11e78c87da0430d5fc066c600;

    /// @custom:storage-location erc7201:dltx.strategy.hub.unwind
    struct HubUnwindLayout {
        uint256 exitPaid; // to the owner (a fee forgiven included)
        uint256 exitFeePaid; // to DLTX's fee address, transferred or set aside
        uint256 exitFeeForgiven; // no fee address: the owner kept it
        // link k on the hub's chain: what it owed at its latest debt reading the unwind took, less what
        // the unwind then sent it; kept at the hub by every settlement, across a reading that fails
        mapping(uint8 => uint256) owedSeen;
        // link k on another chain: the owner released its latest report's debt (until its next report)
        mapping(uint8 => bool) debtReleased;
    }

    function get() internal pure returns (HubUnwindLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/// The kind's member types, by their index in the kind (0 the hub), kept at the creation.
library HubKindStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hub.kind")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0xf26811d71b1f790399dbe0eb3d66d7ca38439f8900125a39a6ff0c4e915e9d00;

    /// @custom:storage-location erc7201:dltx.strategy.hub.kind
    struct HubKindLayout {
        uint8[MAX_MEMBERS] memberTypes; // the kind's member types, in the kind's order
    }

    function get() internal pure returns (HubKindLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/*
 * The hub's events, errors and shared internals: inherited by the hub and by each of its modules, which
 * run by DELEGATECALL in the hub's storage. Every internal here is non-virtual, so it acts alike
 * wherever it runs.
 */
abstract contract HubState is MemberTransport {
    /// The most links a member has: every other member of its kind.
    uint256 internal constant LINKS = MAX_MEMBERS - 1;
    uint16 internal constant MAX_FAST_FEE_CAP_BP = 50;
    uint16 internal constant MAX_FEE_BUDGET_BP = 500;
    /// The gas each read of a leg on this chain may take; a read that fails or runs out reads unsettled.
    uint256 internal constant STATUS_GAS = 150_000;
    /// The most holdings a stored report may carry.
    uint256 internal constant MAX_HOLDINGS = 16;
    /// The most a report's sequence number may be above the last kept: a forged one far ahead cannot
    /// hold the leg's honest reports back for good, and the owner's `resetReports` undoes a nearer one.
    uint256 internal constant MAX_REPORT_STEP = 2 ** 16;
    // the valuation's bounds (the fee's own are in FeeMath)
    /// A finalized message from the slowest chain the DLTX contracts run on takes up to about 20 minutes to arrive.
    uint256 internal constant MAX_REPORT_AGE = 40 minutes;
    uint256 internal constant MAX_CLOCK_SKEW = 1 minutes;
    uint256 internal constant MIN_BLOCKS_AFTER_MOVE = 3;
    uint256 internal constant SNAPSHOT_WINDOW = 3 minutes;
    uint256 internal constant POSITION_TOLERANCE_BP = 1;

    // ── runs, actions, reports ───────────────────────────────────────────────────────────────────────
    event CapitalAdded(uint256 amount, uint64 group, uint64 runEpoch);
    event RunStarted(uint64 indexed runEpoch, uint64 group);
    event RunEnded(uint64 indexed runEpoch);
    event WithdrawRequested(uint256 amount);
    event ReportReceived(uint8 indexed link, uint64 seq, uint64 observedAt);
    /// Link `link`'s report `seq` dropped unstored, `why` the reason: `TooFarAhead`, or a counter out of
    /// range (`FeeMath.ValueOutOfRange`).
    event ReportDropped(uint8 indexed link, uint64 seq, bytes4 why);
    /// The owner reset link `link`'s report stream: its next report is kept whatever its sequence number.
    event ReportsReset(uint8 indexed link);
    /// The owner released `amount` the unwind kept at the hub for the legs' debts.
    event DebtReserveReleased(uint256 amount);

    // ── the fee ──────────────────────────────────────────────────────────────────────────────────────
    event Payout(address indexed to, uint256 amount);
    /// A payout's `profit`, the part above the mark: `fee` to DLTX's fee address (transferred or set
    /// aside), `forgiven` kept by the owner for want of a fee address, at `rateBp`.
    event PayoutFee(uint256 profit, uint256 fee, uint256 forgiven, uint16 rateBp);
    /// The hub's own USDC that none of its counted moves explains, taken in as the owner's capital.
    event CapitalIn(uint256 amount);
    event Snapshot(uint64 takenAt);
    event FeeCharged(
        int256 value,
        int256 markBefore,
        uint256 profit,
        uint256 fee,
        int256 mark,
        uint16 rateBp,
        uint64 snapshotAt,
        uint64[MAX_MEMBERS - 1] reportSeqs
    );
    event FeeDeferred(bytes4 why);
    event FeeSetAside(uint256 amount);
    event FeeClaimed(address indexed to, uint256 amount);
    event FeeRateSet(uint16 previous, uint16 next, address indexed by);
    event FeeRatePending(uint16 current, uint16 pending, address indexed by);
    event ExitSettled(uint256 exitFeePaid, uint256 exitFeeForgiven, uint256 exitPaid);

    error WrongGroup();
    error BadParams();
    /// A report's sequence number more than `MAX_REPORT_STEP` above the last kept (a reason, never raised).
    error TooFarAhead();
    // why the value or a charge is refused
    error NoSnapshot();
    error SnapshotIncomplete();
    error StaleReport();
    error FutureReport();
    error MoveSettling();
    error UnknownAsset();
    error PositionMoved();
    error TooSoon();
    error NeedUsdc();
    error NoFeeAddress();
    error BadRate();

    // ── the profile and the hub's own bounds ─────────────────────────────────────────────────────────

    /// The hub's own setting `key` at `value` within its bounds, at the creation and at every change (the
    /// fast fee cap at most `MAX_FAST_FEE_CAP_BP`, the fee budget 1 to `MAX_FEE_BUDGET_BP`); else
    /// `BadParams`.
    function _checkHubSetting(uint8 key, uint256 value) internal pure {
        if (key == Settings.HUB_FAST_FEE_CAP ? value > MAX_FAST_FEE_CAP_BP : value == 0 || value > MAX_FEE_BUDGET_BP) {
            revert BadParams();
        }
    }

    /// A profile as the hub takes it, at the creation and at a switch (`_checkProfile`): its pins stored,
    /// replacing any before, and its registry entry id `id`.
    function _takeProfile(Profile memory p, bytes32 id) internal {
        _checkProfile(p);
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        f.profile = id;
        f.profileRegistry = address(_registry());
        delete f.priceSources;
        for (uint256 b; b < 2; ++b) {
            PricePin memory q = p.pins[b];
            if (q.asset == bytes32(0)) continue;
            f.priceSources.push(PriceSourcePin(q.asset, q.kind, q.feed, q.baseFeed, q.maxAge));
        }
    }

    /// A profile's pins and sections as the hub reads them: one or two pins, each a known kind, its feeds
    /// with code, no asset twice, none USD, an unused pin all zero (no feed's freshness is read); at most
    /// one section per member type, each section's holding priced by a pin. Else `BadProfile`.
    function _checkProfile(Profile memory p) internal view {
        uint256 used;
        for (uint256 b; b < 2; ++b) {
            PricePin memory q = p.pins[b];
            if (q.asset == bytes32(0)) {
                if (q.kind != 0 || q.feed != address(0) || q.baseFeed != address(0) || q.maxAge != 0) revert BadProfile();
                continue;
            }
            bool composite = q.kind == PriceSource.KIND_COMPOSITE;
            if (
                q.asset == Assets.USD || (q.kind != PriceSource.KIND_FEED && !composite)
                    || composite != (q.baseFeed != address(0)) || q.maxAge == 0 || (b == 1 && q.asset == p.pins[0].asset)
            ) revert BadProfile();
            if (q.feed.code.length == 0 || (composite && q.baseFeed.code.length == 0)) revert BadProfile();
            ++used;
        }
        if (used == 0) revert BadProfile();
        uint256 n = p.sections.length;
        for (uint256 i; i < n; ++i) {
            bytes32 h = p.sections[i].holding;
            if (h == bytes32(0) || (h != p.pins[0].asset && h != p.pins[1].asset)) revert BadProfile();
            for (uint256 j; j < i; ++j) {
                if (p.sections[j].memberType == p.sections[i].memberType) revert BadProfile();
            }
        }
    }

    // ── the hub reaches a leg on its chain ───────────────────────────────────────────────────────────

    /// One call to link `k`, a leg on this chain (the caller's to check); reverts as the leg does.
    function _relay(uint8 k, bytes memory call) internal returns (bytes memory out) {
        address leg = MemberStore.get().links[k];
        if (leg.code.length == 0) revert NotReady();
        bool ok;
        (ok, out) = leg.call(call);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(out, 0x20), mload(out))
            }
        }
    }

    // ── capital ──────────────────────────────────────────────────────────────────────────────────────

    /*
     * CAPITAL ONLY AS THE HUB SEES IT. Capital is what the hub sees arrive on its own chain: the owner's
     * addition (`CapitalAdded`), or USDC that reached the hub without being one of its counted moves
     * (`CapitalIn`). Every other dollar of the strategy, wherever it lands (a leg's mint from a stranger, a
     * plain transfer to a leg), is the strategy's cash, valued in its holdings: profit above the mark. The
     * mark moves only on the hub's own facts (capital in, payouts out, fees charged); no report from any
     * leg moves it.
     */

    /// The hub's USDC that none of its counted moves explains, taken in as capital. A balance below
    /// `booked` is re-based.
    function _sync() internal {
        TransferStore.TransferLayout storage y = TransferStore.get();
        (uint256 inflow, uint256 nowBooked) = FeeMath.inflow(IERC20(USDC).balanceOf(address(this)), y.booked);
        y.booked = nowBooked;
        if (inflow != 0) {
            _capital(inflow);
            emit CapitalIn(inflow);
        }
    }

    /// `amount` of the owner's capital: it raises the mark. Never 0: each caller emits its own event for it.
    function _capital(uint256 inflow) internal {
        HubFeeStore.get().mark += int256(inflow);
    }

    /*
     * THE FEE AT PAYOUT. Every payout to the owner is the gross amount leaving the hub: the part up to the
     * mark is the owner's, fee-free; the part above it is profit, its performance fee at the rate in force
     * taken from it then and there. Hub facts only: no valuation, no report, no daily interval or cap.
     * Profit never leaves with its fee owed, so the mark never falls below 0.
     */

    /// `amount` to the owner, gross (see above): the fee to DLTX's fee address (set aside when refused,
    /// forgiven with none: the owner keeps it), the rest to the owner; the mark falls by the amount, never
    /// below 0. Returns the fee charged and the fee forgiven.
    function _payGross(uint256 amount) internal returns (uint256 fee, uint256 forgiven) {
        uint256 mark = uint256(HubFeeStore.get().mark);
        return _paySplit(amount, amount < mark ? amount : mark);
    }

    /// `amount` to the owner, gross, its part `within` (at most the mark) fee-free and the rest profit
    /// above the mark paying the performance fee at the rate in force: the mark falls by `within`, and
    /// what was collectable never stays above it.
    function _paySplit(uint256 amount, uint256 within) internal returns (uint256 fee, uint256 forgiven) {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        uint256 mark = uint256(f.mark) - within;
        f.mark = int256(mark);
        if (f.collectable > mark) f.collectable = mark;
        uint256 profit = amount - within;
        fee = profit * f.feeRateBp / FeeMath.BP;
        if (fee != 0) {
            address to = _readFeeAddress();
            if (to == address(0)) (fee, forgiven) = (0, fee);
            else _payFee(to, fee);
            emit PayoutFee(profit, fee, forgiven, f.feeRateBp);
        }
        _payOwner(amount - fee);
        emit Payout(_owner(), amount - fee);
    }

    /// What the hub may spend: its USDC less the fees set aside (never below zero). Every payout, unwind
    /// settlement, fee and send is held to it.
    function _free() internal view returns (uint256) {
        uint256 b = IERC20(USDC).balanceOf(address(this));
        uint256 owedFee = HubFeeStore.get().feeOwed;
        return b > owedFee ? b - owedFee : 0;
    }

    /// A fee transfer never reverts: refused (DLTX's address frozen), the fee is set aside in the hub.
    function _payFee(address to, uint256 fee) internal {
        if (_tryTransfer(to, fee)) {
            _unbook(fee);
        } else {
            HubFeeStore.get().feeOwed += fee;
            emit FeeSetAside(fee);
        }
    }

    function _tryTransfer(address to, uint256 amount) internal returns (bool) {
        (bool ok, bytes memory ret) = USDC.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }

    /// The fees set aside, to the fee address the registry names now; nothing when there is none (or the
    /// registry fails to name one) or the transfer is refused.
    function _claimFee() internal {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        uint256 owed = f.feeOwed;
        address to = _readFeeAddress();
        if (owed == 0 || to == address(0) || !_tryTransfer(to, owed)) return;
        _unbook(owed);
        f.feeOwed = 0;
        emit FeeClaimed(to, owed);
    }

    /// The cash the unwind keeps at the hub for the legs' debts: a leg on this chain by its latest debt
    /// reading the unwind took, less what it then sent it; a leg on another chain by its latest report's
    /// debt less what is on its way to it, unless the owner released that report's debt.
    function _owedHere() internal view returns (uint256 keep) {
        uint8 n = MemberStore.get().linkCount;
        for (uint8 k; k < n; ++k) {
            keep += _isLocal(k) ? HubUnwindStore.get().owedSeen[k] : _remoteOwed(k);
        }
    }

    /// What link `k` on another chain still needs for its debt: its latest report's debt less what is on
    /// its way to it (what the hub sent it that the report does not count as received from the hub, its
    /// link 0); 0 when it never reported or the owner released that report's debt.
    function _remoteOwed(uint8 k) internal view returns (uint256) {
        HubReportStore.StoredReport storage r = HubReportStore.get().reports[k];
        if (r.seq == 0 || HubUnwindStore.get().debtReleased[k]) return 0;
        uint256 owed = _bodyWord(r.body, RS_STATUS + 5);
        uint256 arrived = _bodyWord(r.body, RS_RECEIVED);
        uint256 sent = TransferStore.get().sentTo[k];
        uint256 inFlight = sent > arrived ? sent - arrived : 0;
        return owed > inFlight ? owed - inFlight : 0;
    }

    // ── runs ─────────────────────────────────────────────────────────────────────────────────────────

    /// A new run, numbered one above the last, in `group` (the run before it ended; no leg is told: the
    /// owner's own signed run tells each leg its run): refused in a group the registry has no key for
    /// (`NoKey`: nobody could protect it) or stopped, or failed to say it did not (`GroupStopped`: anyone
    /// could stop it at once). The fee cap's window starts again (its capital is fresh) and the owner's
    /// request to withdraw from the run before is dropped.
    function _startRun(uint64 group) internal {
        _checkAdmits(group);
        ControlStore.ControlLayout storage c = ControlStore.get();
        HubFeeStore.get().lastFeeAt = uint64(block.timestamp);
        _dropWithdrawRequest();
        if (c.runActive) emit RunEnded(c.runEpoch);
        uint64 epoch = c.runEpoch + 1;
        c.runEpoch = epoch;
        c.group = group;
        c.runActive = true;
        emit RunStarted(epoch, group);
    }

    /// The owner's request to withdraw, if any, dropped.
    function _dropWithdrawRequest() internal {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        if (f.withdrawRequested == 0) return;
        f.withdrawRequested = 0;
        emit WithdrawRequested(0);
    }

    // ── reports ──────────────────────────────────────────────────────────────────────────────────────

    /// `body` as a report of this version's layout, canonically encoded, at most `MAX_HOLDINGS`
    /// holdings: its sequence number and observation time; reverts otherwise (`BadMessage`, or, for a
    /// body of the canonical head whose fields do not decode, the decoder's own revert).
    function _checkReport(bytes calldata body) internal pure returns (uint64 seq, uint64 observedAt) {
        bytes32 tag = StrategyMessages.tagOf(body);
        // canonical: the report right after the tag and the version, so its head sits at fixed words
        if (
            tag != StrategyMessages.REPORT || body.length < (RS_HEAD + RS_WORDS) * 32
                || uint256(bytes32(body[64:96])) != RS_HEAD * 32
        ) revert BadMessage();
        LegReport memory r = _reportOf(body);
        // a sequence number at its maximum would keep its report stored for good: refused
        if (r.holdings.length > MAX_HOLDINGS || r.seq == type(uint64).max) revert BadMessage();
        return (r.seq, r.observedAt);
    }

    /// A REPORT body's report, by this version's layout (fields a later version appends are ignored).
    function _reportOf(bytes memory body) internal pure returns (LegReport memory r) {
        (,, r) = abi.decode(body, (bytes32, uint256, LegReport));
    }

    // ── settlement ───────────────────────────────────────────────────────────────────────────────────

    /*
     * Whether the strategy is settled: nothing in the hub but dust (beyond the fees set aside),
     * every leg known to be settled, and nothing in flight between any two members. A leg on this chain is read now (a read that fails reads
     * unsettled); a leg on another chain by its latest report, and one that never reported holds
     * nothing and moved nothing. Money is in flight when what a member counts as sent to another differs
     * from what that other counts as received from it: a report older than a move on either side reads
     * the same way. No leg's reported run epoch is read: a report can hold the strategy unsettled only
     * by what it counts.
     */
    function _settledNow() internal view returns (bool) {
        if (_free() > DUST_USDC) return false;
        MemberStore.MemberLayout storage m = MemberStore.get();
        TransferStore.TransferLayout storage y = TransferStore.get();
        uint256 n = m.linkCount;
        // member 0 is the hub, member k + 1 its link k; each counts by its own links, in member order
        uint256[MAX_MEMBERS - 1][MAX_MEMBERS] memory sent;
        uint256[MAX_MEMBERS - 1][MAX_MEMBERS] memory received;
        sent[0] = y.sentTo;
        received[0] = y.receivedFrom;
        for (uint256 k; k < n; ++k) {
            (bool known, bool settled, uint256[MAX_MEMBERS - 1] memory st, uint256[MAX_MEMBERS - 1] memory rc) = _legSettled(uint8(k));
            if (!known) continue;
            if (!settled) return false;
            sent[k + 1] = st;
            received[k + 1] = rc;
        }
        for (uint256 i; i <= n; ++i) {
            for (uint256 j; j <= n; ++j) {
                if (i == j) continue;
                // member j is link (j < i ? j : j − 1) of member i
                if (sent[i][j < i ? j : j - 1] != received[j][i < j ? i : i - 1]) return false;
            }
        }
        return true;
    }

    /// Whether link `k` says it is settled, and its counters (USDC sent to and received from each of its
    /// links). On this chain read now, each read capped at `STATUS_GAS`: a read that fails is known and
    /// unsettled. On another chain from its latest report: none, and it is not known.
    function _legSettled(uint8 k)
        internal
        view
        returns (bool known, bool settled, uint256[MAX_MEMBERS - 1] memory sent, uint256[MAX_MEMBERS - 1] memory received)
    {
        MemberStore.MemberLayout storage m = MemberStore.get();
        if (_isLocal(k)) {
            known = true;
            address leg = m.links[k];
            (bool ok, uint256[] memory statusWords) = _read(leg, ILeg.status.selector, 6, STATUS_GAS);
            if (!ok) return (known, false, sent, received);
            (bool okc, uint256[] memory c) = _read(leg, COUNTERS_SELECTOR, 2 * LINKS, STATUS_GAS);
            if (!okc) return (known, false, sent, received);
            for (uint256 i; i < LINKS; ++i) {
                sent[i] = c[i];
                received[i] = c[i + LINKS];
            }
            return (known, statusWords[3] == 1, sent, received);
        }
        HubReportStore.StoredReport storage r = HubReportStore.get().reports[k];
        if (r.seq == 0) return (false, false, sent, received);
        uint256[] memory w = _reportWords(r.body);
        for (uint256 i; i < LINKS; ++i) {
            sent[i] = w[RS_SENT + i];
            received[i] = w[RS_RECEIVED + i];
        }
        return (true, w[RS_STATUS + 3] == 1, sent, received);
    }

    // A stored report's body is `abi.encode(tag, version, LegReport)`, canonical: the report's static head
    // from its fourth word on, each field one word, its holdings behind it. A later version appends fields
    // after the status only, so these positions hold for every version.
    uint256 internal constant RS_HEAD = 3;
    uint256 internal constant RS_SENT = 5; // sentTo, one word per link
    uint256 internal constant RS_RECEIVED = RS_SENT + LINKS; // receivedFrom, then feesFrom
    uint256 internal constant RS_STATUS = RS_SENT + 3 * LINKS; // the status, 6 words
    uint256 internal constant RS_WORDS = RS_STATUS + 6; // the head through the status

    /// The head of a stored report, `RS_WORDS` words, read in storage (never its holdings, so the read
    /// costs the same whatever the report holds). Every stored body was checked whole and canonical.
    function _reportWords(bytes storage body) internal view returns (uint256[] memory w) {
        w = new uint256[](RS_WORDS);
        for (uint256 i; i < RS_WORDS; ++i) {
            w[i] = _bodyWord(body, i);
        }
    }

    /// Word `i` of a stored report's head (`_reportWords`), read alone.
    function _bodyWord(bytes storage body, uint256 i) internal view returns (uint256 x) {
        uint256 slot;
        assembly ("memory-safe") {
            slot := body.slot
        }
        uint256 wordSlot = uint256(keccak256(abi.encode(slot))) + RS_HEAD + i;
        assembly ("memory-safe") {
            x := sload(wordSlot)
        }
    }

    /// `counters()`: what a member sent to, received from, and paid Circle on, each of its links.
    bytes4 internal constant COUNTERS_SELECTOR = bytes4(keccak256("counters()"));

    /// The first `words` words of `target`'s answer to `selector`, by a staticcall capped at `cap` gas:
    /// false when it reverts or answers less.
    function _read(address target, bytes4 selector, uint256 words, uint256 cap)
        internal
        view
        returns (bool ok, uint256[] memory w)
    {
        w = new uint256[](words);
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, selector)
            ok := staticcall(cap, target, p, 4, add(w, 0x20), mul(words, 0x20))
            if lt(returndatasize(), mul(words, 0x20)) { ok := 0 }
        }
    }

    function _revert(bytes4 why) internal pure {
        assembly ("memory-safe") {
            mstore(0, why)
            revert(0, 4)
        }
    }
}
