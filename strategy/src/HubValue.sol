// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HubFeeStore, HubReportStore, HubState, HubUnwindStore} from "./HubState.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";
import {ILeg} from "./interfaces/IMember.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {FeeMath} from "./lib/FeeMath.sol";
import {PriceSource, PriceSourcePin} from "./lib/PriceSource.sol";
import {LegReport} from "./lib/StrategyMessages.sol";
import {Assets, Holding, MAX_MEMBERS, MemberTypes} from "./Types.sol";

/*
 * The hub's VALUE MODULE: the strategy's valuation and the hub's read-only views, run only by
 * DELEGATECALL from a hub (its fallback, or the hub's own views), in the hub's storage. Called directly,
 * or through a hub never initialised, every function refuses (`delegated`). The fee module charges on the
 * value it forms here, by a call to its own hub (`valuation`). Nothing here moves money.
 *
 * It also stores the legs' reports, by the hub's own DELEGATECALL only (`storeReport`): the hub routes
 * no outside call to it.
 *
 * CAPITAL ONLY AS THE HUB SEES IT. The views count the hub's USDC not yet taken in as capital as a charge
 * would take it in, so money sent to the hub never shows as profit. No report moves the mark.
 *
 * THE VALUE is the strategy's at one instant. `snapshot()` records every leg on the hub's chain. Every
 * leg on another chain counts by its latest report, which must be observed within 1 to 3 minutes after
 * the snapshot, at most 40 minutes old (a finalized message from any chain
 * the DLTX contracts run on arrives within that), and at least 3 blocks after that leg's latest move between its
 * chain and its venue. The instant is the latest of those reports' observations (the snapshot's when
 * every leg is on the hub's chain); every asset is priced at the Chainlink round in effect at that
 * instant (the caller names it, this module checks it). Each leg on the hub's chain must be unchanged
 * since the snapshot: the same count of operations, every non-USD holding within 1 bp. The money between
 * members counts once by the pair terms. A value that cannot be formed is refused with its reason, never
 * guessed.
 */
contract HubValue is HubState {
    /// The L2 sequencer uptime feed of the hub's chain; zero on a chain that has none.
    address public immutable SEQUENCER;

    constructor(address usdc, address sequencer) MemberState(usdc, MemberTypes.HUB) {
        SEQUENCER = sequencer;
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// Records, at this block, every leg on the hub's chain (its holdings, its counters, its count of
    /// operations): the instant the value starts from. Refused while the sequencer is down or a pinned
    /// price is stale, and as a leg refuses its reading.
    function snapshot() external delegated onlyExecution nonReentrant {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        (bool up, bytes4 why) = PriceSource.sequencerUp(SEQUENCER, block.timestamp);
        if (!up) _revert(why);
        uint256 np = f.priceSources.length;
        for (uint256 i; i < np; ++i) {
            (up, why) = PriceSource.freshAt(f.priceSources[i], block.timestamp);
            if (!up) _revert(why);
        }
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            if (!_isLocal(k)) continue;
            (bool ok, bytes memory ret) = _holdingsOf(m.links[k]);
            // a revert is the leg's; an answer too long (or a revert without a reason) reads as moved
            if (!ok && ret.length == 0) revert PositionMoved();
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
            (bool read,,,,) = _reading(ret);
            if (!read) revert PositionMoved(); // a reading the value could not use is refused here
            f.snapshots[k] = ret;
        }
        f.snapshotAt = uint64(block.timestamp);
        emit Snapshot(uint64(block.timestamp));
    }

    // ── reports ──────────────────────────────────────────────────────────────────────────────────────

    /// The hub's own DELEGATECALL, with link `k`'s report as the leg or Circle delivered it (the caller
    /// and the link are the hub's to check). A body that is not a report of at most `MAX_HOLDINGS`
    /// holdings, canonically encoded, is refused, so nothing that reads a stored
    /// report ever fails to decode it. A report is kept when its sequence number is above the last kept
    /// (Circle may deliver out of order; a lower one changes nothing) and at most `MAX_REPORT_STEP` above
    /// it, or whatever its number once the owner reset the stream (`resetReports`), if observed at or after
    /// the reset (an older report delivered late changes nothing). A report further
    /// ahead, or with a counter beyond `FeeMath.MAX_FIGURE`, is dropped (`ReportDropped`): its delivery
    /// completes and nothing changes. A stored report moves no money and never the mark: the value reads
    /// it, the unwind its debt, the settlement its status and counters.
    function storeReport(uint8 k, bytes calldata body) external delegated {
        (uint64 seq, uint64 observedAt) = _checkReport(body);
        HubReportStore.HubReportLayout storage r = HubReportStore.get();
        HubReportStore.StoredReport storage s = r.reports[k];
        uint64 resetAt = r.streamResetAt[k];
        bool reset = resetAt != 0;
        if (reset ? observedAt < resetAt : seq <= s.seq) return;
        bytes4 why;
        if (!_inRange(body)) why = FeeMath.ValueOutOfRange.selector;
        else if (!reset && seq - s.seq > MAX_REPORT_STEP) why = TooFarAhead.selector;
        if (why != 0) {
            emit ReportDropped(k, seq, why);
            return;
        }
        if (reset) r.streamResetAt[k] = 0;
        s.seq = seq;
        s.observedAt = observedAt;
        s.receivedAt = uint64(block.timestamp);
        s.body = body;
        // a release of the debt is of the report it was made on: a new report's debt is kept again
        if (HubUnwindStore.get().debtReleased[k]) HubUnwindStore.get().debtReleased[k] = false;
        emit ReportReceived(k, seq, observedAt);
    }

    /// Every counter of a report's head at most `FeeMath.MAX_FIGURE`: what the leg sent to, received from
    /// and paid Circle on each link, and what it owes. So every figure read from a stored report converts
    /// to a signed one exactly.
    function _inRange(bytes calldata body) internal pure returns (bool) {
        for (uint256 i = RS_SENT; i < RS_WORDS; ++i) {
            // the status's run epoch and its four flags are not counters
            if (i >= RS_STATUS && i < RS_STATUS + 5) continue;
            uint256 offset = (RS_HEAD + i) * 32;
            if (uint256(bytes32(body[offset:offset + 32])) > FeeMath.MAX_FIGURE) return false;
        }
        return true;
    }

    // ── the value ────────────────────────────────────────────────────────────────────────────────────

    /// The strategy's value in USDC units, from the latest usable snapshot and the prices in effect at the
    /// instant of the legs' reports (`rounds` are the caller's round hints, one per feed in the pins'
    /// order), with the sequence number of the report of each link it used (0 for a leg on the hub's
    /// chain).
    function valuation(uint80[] calldata rounds)
        external
        view
        delegated
        returns (bool ok, int256 v, bytes4 why, uint64[MAX_MEMBERS - 1] memory seqs)
    {
        return _value(rounds);
    }

    /// What `crystallize` would charge now, with the reason when it can't: the value, the mark as a charge
    /// would leave it after taking in what is not yet counted (the hub's unexplained USDC), the profit
    /// above it, the profit the cap counts, the performance fee, and when the next charge may run.
    function preview(uint80[] calldata rounds)
        external
        view
        delegated
        returns (
            bool ok,
            bytes32 why,
            int256 v,
            int256 markSynced,
            uint256 profit,
            uint256 cappedProfit,
            uint256 fee,
            uint256 chargeableAt
        )
    {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        bytes4 w;
        (ok, v, w,) = _value(rounds);
        // what a sync would take in as capital
        uint256 pending = _unsynced();
        markSynced = f.mark + int256(pending);
        chargeableAt = uint256(f.lastFeeAt) + FeeMath.MIN_FEE_INTERVAL;
        if (ok) {
            if (v > markSynced) profit = uint256(v - markSynced);
            (cappedProfit, fee) = FeeMath.charge(v, markSynced, f.lastFeeAt, block.timestamp, f.feeRateBp);
            if (block.timestamp < chargeableAt) w = TooSoon.selector;
            else if (fee > 0 && _readFeeAddress() == address(0)) w = NoFeeAddress.selector;
            else if (_free() < fee) w = NeedUsdc.selector;
            if (w != 0) fee = 0;
        }
        why = bytes32(w);
    }

    /// The profit the capped charge recognised from a valuation, net of its fee, not yet collected (a
    /// forged report can make it fictitious within the cap): a collect pays it to the owner, fee-free.
    function collectable() external view delegated returns (uint256) {
        return HubFeeStore.get().collectable;
    }

    /// What a payout of `amount` would pay now: the owner's part, the performance fee on the part above the mark as a sync would leave it (0 with no
    /// fee address, the owner keeping it) and the mark after.
    function payoutPreview(uint256 amount)
        external
        view
        delegated
        returns (uint256 toOwner, uint256 fee, int256 markAfter)
    {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        uint256 mark = uint256(f.mark) + _unsynced();
        uint256 within = amount < mark ? amount : mark;
        fee = (amount - within) * f.feeRateBp / FeeMath.BP;
        if (fee != 0 && _readFeeAddress() == address(0)) fee = 0;
        return (amount - fee, fee, int256(mark - within));
    }

    /// What `_sync` would take in as capital now and has not: the hub's USDC above what its counted moves
    /// explain.
    function _unsynced() internal view returns (uint256 pending) {
        (pending,) = FeeMath.inflow(IERC20(USDC).balanceOf(address(this)), TransferStore.get().booked);
    }

    /// The figures of one member: its holdings and its counters (indexed by its own links).
    struct Figures {
        Holding[] holdings;
        uint256[MAX_MEMBERS - 1] sent;
        uint256[MAX_MEMBERS - 1] received;
    }

    /// The value, or why not; `seqs[k]`, the sequence number of link k's report it used (0 for a leg on
    /// the hub's chain).
    function _value(uint80[] calldata rounds) internal view returns (bool, int256, bytes4, uint64[MAX_MEMBERS - 1] memory seqs) {
        uint256 takenAt = HubFeeStore.get().snapshotAt;
        // no snapshot, or one past its age, before any leg is read (every report it takes is younger)
        if (takenAt == 0 || block.timestamp > takenAt + MAX_REPORT_AGE) return (false, 0, NoSnapshot.selector, seqs);
        uint8 n = MemberStore.get().linkCount;
        Figures[] memory g = new Figures[](uint256(n) + 1); // member order: 0 the hub, link k is member k + 1
        TransferStore.TransferLayout storage y = TransferStore.get();
        (g[0].sent, g[0].received) = (y.sentTo, y.receivedFrom);
        uint256 t = takenAt; // the instant: the latest report's observation, else the snapshot's
        for (uint8 k; k < n; ++k) {
            (bytes4 w, uint256 obs, uint64 seq) = _figures(k, takenAt, g[uint256(k) + 1]);
            if (w != 0) return (false, 0, w, seqs);
            if (obs > t) t = obs;
            seqs[k] = seq;
        }
        (bool up, bytes4 why) = PriceSource.sequencerUp(SEQUENCER, t);
        if (!up) return (false, 0, why, seqs);
        int256 usd18;
        (up, usd18, why) = _priced(g, t, rounds);
        if (!up) return (false, 0, why, seqs);
        int256 pairs;
        (up, pairs) = _pairs(g);
        if (!up) return (false, 0, FeeMath.ValueOutOfRange.selector, seqs);
        // the hub's cash whole: the pair terms net out what its reports have not counted yet
        return (true, FeeMath.value(_free(), usd18, pairs), 0, seqs);
    }

    /// Link `k`'s figures into `x`: a leg on the hub's chain from the snapshot, unchanged since; a leg on
    /// another chain from its latest report, within the snapshot's window. Returns why not (0 when
    /// usable), the report's observation time and its sequence number (both 0 for a leg on the hub's
    /// chain).
    function _figures(uint8 k, uint256 takenAt, Figures memory x) internal view returns (bytes4, uint256 obs, uint64 seq) {
        if (_isLocal(k)) {
            (bool ok, Holding[] memory snap, uint256[MAX_MEMBERS - 1] memory sent, uint256[MAX_MEMBERS - 1] memory received, uint64 ops) =
                _reading(HubFeeStore.get().snapshots[k]);
            (bool called, bytes memory live) = _holdingsOf(MemberStore.get().links[k]);
            if (!ok || !called) return (PositionMoved.selector, 0, 0);
            (bool read, Holding[] memory now_,,, uint64 liveOps) = _reading(live);
            if (!read || liveOps != ops || !_steady(snap, now_)) return (PositionMoved.selector, 0, 0);
            (x.holdings, x.sent, x.received) = (snap, sent, received);
            return (0, 0, 0);
        }
        HubReportStore.StoredReport storage r = HubReportStore.get().reports[k];
        obs = r.observedAt;
        seq = r.seq;
        if (obs > block.timestamp + MAX_CLOCK_SKEW) return (FutureReport.selector, 0, 0);
        if (seq == 0 || block.timestamp > obs + MAX_REPORT_AGE) return (StaleReport.selector, 0, 0);
        if (obs < takenAt + MAX_CLOCK_SKEW || obs > takenAt + SNAPSHOT_WINDOW) return (SnapshotIncomplete.selector, 0, 0);
        LegReport memory rep = _reportOf(r.body);
        if (rep.observationBlock < rep.lastMoveBlock || rep.observationBlock - rep.lastMoveBlock < MIN_BLOCKS_AFTER_MOVE) {
            return (MoveSettling.selector, 0, 0);
        }
        (x.holdings, x.sent, x.received) = (rep.holdings, rep.sentTo, rep.receivedFrom);
    }

    /// The pair terms of every ordered pair of members: what one counts as sent to the other less what
    /// the other counts as received from it; false beyond `FeeMath.MAX_FIGURE`.
    function _pairs(Figures[] memory g) internal pure returns (bool, int256 pairs) {
        uint256 n = g.length;
        for (uint256 i; i < n; ++i) {
            for (uint256 j; j < n; ++j) {
                if (i == j) continue;
                // member j is link (j < i ? j : j − 1) of member i
                (bool inRange, int256 term) =
                    FeeMath.pairTerm(g[i].sent[j < i ? j : j - 1], g[j].received[i < j ? i : i - 1]);
                if (!inRange) return (false, 0);
                pairs += term;
            }
        }
        return (true, pairs);
    }

    /// Every holding at its asset's price in effect at `t`: `USD` at face, any other by its pin (each pin
    /// read once, its hints at its offset in `rounds`), in 18-decimal USD.
    function _priced(Figures[] memory g, uint256 t, uint80[] calldata rounds) internal view returns (bool, int256, bytes4) {
        PriceSourcePin[] storage pins = HubFeeStore.get().priceSources;
        uint256 np = pins.length;
        uint256[] memory px = new uint256[](np);
        uint256[] memory offset = new uint256[](np);
        uint256 hints;
        uint256 terms;
        for (uint256 i; i < np; ++i) {
            offset[i] = hints;
            hints += PriceSource.hintCount(pins[i].kind);
        }
        if (rounds.length != hints) return (false, 0, PriceSource.BadRound.selector);
        for (uint256 x; x < g.length; ++x) {
            terms += g[x].holdings.length;
        }
        int256[] memory q = new int256[](terms);
        uint256[] memory p = new uint256[](terms);
        terms = 0;
        for (uint256 x; x < g.length; ++x) {
            Holding[] memory h = g[x].holdings;
            for (uint256 z; z < h.length; ++z) {
                q[terms] = h[z].quantity;
                if (h[z].asset == Assets.USD) {
                    p[terms++] = 1e18;
                    continue;
                }
                uint256 i;
                while (i < np && pins[i].asset != h[z].asset) ++i;
                if (i == np) return (false, 0, UnknownAsset.selector);
                if (px[i] == 0) {
                    PriceSourcePin memory pin = pins[i];
                    uint80[] memory mine = new uint80[](PriceSource.hintCount(pin.kind));
                    for (uint256 e; e < mine.length; ++e) {
                        mine[e] = rounds[offset[i] + e];
                    }
                    (bool ok, uint256 price, bytes4 why) = PriceSource.priceAt(pin, t, mine);
                    if (!ok) return (false, 0, why);
                    px[i] = price;
                }
                p[terms++] = px[i];
            }
        }
        (bool inRange, int256 s) = FeeMath.holdingsUsd18(q, p);
        if (!inRange) return (false, 0, FeeMath.ValueOutOfRange.selector);
        return (true, s, 0);
    }

    /// Every non-USD quantity live within `POSITION_TOLERANCE_BP` of the snapshot's, and none appeared or
    /// vanished: what no call of the leg does (a liquidation by a third party) caught by the re-read.
    function _steady(Holding[] memory snap, Holding[] memory live) internal pure returns (bool) {
        for (uint256 i; i < live.length; ++i) {
            if (live[i].asset == Assets.USD) continue;
            int256 was;
            for (uint256 j; j < snap.length; ++j) {
                if (snap[j].asset == live[i].asset) was = snap[j].quantity;
            }
            if (_abs(live[i].quantity - was) * FeeMath.BP > _abs(was) * POSITION_TOLERANCE_BP) return false;
        }
        for (uint256 j; j < snap.length; ++j) {
            if (snap[j].asset == Assets.USD || snap[j].quantity == 0) continue;
            bool found;
            for (uint256 i; i < live.length; ++i) {
                if (live[i].asset == snap[j].asset) found = true;
            }
            if (!found) return false;
        }
        return true;
    }

    function _abs(int256 x) internal pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    /// Leg `leg`'s `holdings()` answer (or its revert), by a staticcall capped at `STATUS_GAS` and an answer
    /// of at most `MAX_HOLDINGS` holdings' encoding: a longer one is not copied and reads as a failure.
    function _holdingsOf(address leg) internal view returns (bool ok, bytes memory ret) {
        bytes4 sel = ILeg.holdings.selector;
        uint256 cap = STATUS_GAS;
        uint256 most = (H_HEAD + 1 + 2 * MAX_HOLDINGS) * 32;
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := staticcall(cap, leg, 0, 4, 0, 0)
            let n := returndatasize()
            if gt(n, most) {
                ok := 0
                n := 0
            }
            ret := mload(0x40)
            mstore(ret, n)
            returndatacopy(add(ret, 0x20), 0, n)
            mstore(0x40, add(add(ret, 0x20), and(add(n, 31), not(31))))
        }
    }

    // A leg's `holdings()` answer, as `abi.encode` writes it: the holdings' offset, sentTo and
    // receivedFrom (one word per link each), the reading's block, the block of its latest move, its count
    // of operations, then the holdings (their count, then each asset and quantity).
    uint256 internal constant H_HEAD = 1 + 2 * LINKS + 3;

    /// A leg's `holdings()` answer read word by word, never a revert: `ok` only for that exact encoding
    /// with its three block and count words within `uint64`, at most `MAX_HOLDINGS` holdings and each
    /// quantity within `FeeMath.MAX_FIGURE` (so comparing two readings can never overflow). Anything else
    /// is a reading the value cannot use: a charge then defers, it is never blocked.
    function _reading(bytes memory b)
        internal
        pure
        returns (bool ok, Holding[] memory h, uint256[MAX_MEMBERS - 1] memory sent, uint256[MAX_MEMBERS - 1] memory received, uint64 ops)
    {
        if (b.length < (H_HEAD + 1) * 32 || _word(b, 0) != H_HEAD * 32) return (false, h, sent, received, 0);
        for (uint256 i = H_HEAD - 3; i < H_HEAD; ++i) {
            if (_word(b, i) > type(uint64).max) return (false, h, sent, received, 0);
        }
        uint256 n = _word(b, H_HEAD);
        if (n > MAX_HOLDINGS || b.length != (H_HEAD + 1 + 2 * n) * 32) return (false, h, sent, received, 0);
        for (uint256 i; i < LINKS; ++i) {
            sent[i] = _word(b, 1 + i);
            received[i] = _word(b, 1 + LINKS + i);
        }
        h = new Holding[](n);
        int256 most = int256(FeeMath.MAX_FIGURE);
        for (uint256 i; i < n; ++i) {
            int256 q = int256(_word(b, H_HEAD + 2 + 2 * i));
            if (q > most || q < -most) return (false, h, sent, received, 0);
            h[i] = Holding(bytes32(_word(b, H_HEAD + 1 + 2 * i)), q);
        }
        return (true, h, sent, received, uint64(_word(b, H_HEAD - 1)));
    }

    /// Word `i` of `b`; the caller has checked that `b` holds it.
    function _word(bytes memory b, uint256 i) internal pure returns (uint256 x) {
        assembly ("memory-safe") {
            x := mload(add(b, add(0x20, mul(i, 0x20))))
        }
    }

    // ── the hub's views ─────────────────────────────────────────────────────────────────────────────

    /// What the hub may spend now: its USDC less the fees set aside. The figure every payout, send, fee
    /// and unwind settlement is held to.
    function free() external view delegated returns (uint256) {
        return _free();
    }

    /// Whether the strategy is settled (see the header), quarantined residue excepted.
    function settled() external view delegated returns (bool) {
        return _settledNow() && !ControlStore.get().unwinding;
    }

    /// Every member, the hub first, then its legs in member order.
    function members() external view delegated returns (address[] memory all) {
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        all = new address[](uint256(n) + 1);
        all[0] = address(this);
        for (uint8 k; k < n; ++k) {
            all[k + 1] = m.links[k];
        }
    }

    function reportOf(uint8 k) external view delegated returns (HubReportStore.StoredReport memory) {
        return HubReportStore.get().reports[k];
    }

    function runState() external view delegated returns (uint64 runEpoch, uint64 group, bool runActive) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        return (c.runEpoch, c.group, c.runActive);
    }

    /// The mark, the USDC the hub's counted moves explain, and the fees set aside.
    function books() external view delegated returns (int256 mark, uint256 booked, uint256 feeOwed) {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        return (f.mark, TransferStore.get().booked, f.feeOwed);
    }
}
