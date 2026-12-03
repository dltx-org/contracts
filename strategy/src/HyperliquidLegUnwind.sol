// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperliquidLegState, HyperliquidStore} from "./HyperliquidLegState.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {LegStatus} from "./lib/StrategyMessages.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {Assets, Holding, MAX_MEMBERS, MemberTypes} from "./Types.sol";

/*
 * The Hyperliquid leg's UNWIND MODULE, run by DELEGATECALL in a leg's storage: the permissionless unwind,
 * the leg's readings for its hub (`owed`, `status`, `holdings`) and its report.
 *
 * THE UNWIND closes the short on HyperCore and brings the USDC home. While the leg is unwinding or
 * revoked anyone drives it, `unwindStep` at a time, by fixed rules that give no caller a choice of
 * price or destination; `unwindStepAtMost` is the same step with its close capped at a size the caller
 * names, so that the short can be closed in pieces that follow the long. Each step reads the account through the precompiles and sends what that state
 * still calls for, each action such that sending it twice, late or out of order is refused by HyperCore
 * or bounded; pacing (20 blocks per kind) saves gas and proves nothing:
 * - while the strategy's perp holds a position: one reduce-only IOC for the whole position, from the
 *   stricter of the perp's oracle and mark, at the close's band (below); a perp that can't be priced now
 *   is not closed, and holds the leg unsettled. A capped close sends at most the caller's size, paced by a
 *   kind of its own so that it never delays the whole close, and sends nothing (taking no pace) when it
 *   is worth under Hyperliquid's $10 minimum and is not the whole position. Nothing else moves while DEX 0
 *   shows notional;
 * - once flat: DEX 0's withdrawable margin to spot; HYPE for HyperCore's transfer fee when spot holds
 *   less than the fee's reserve, at most three purchases each step of the spot band; spot USDC to this
 *   contract on HyperEVM, all of it but, when the last send may have been dropped for the account's first
 *   transfer fee, that fee's allowance; and the pinned tokens' sales (HYPE above its reserve, the
 *   stablecoins whole). Purchases and sales are priced at the spot band;
 * - every step then sends the leg's HyperEVM USDC above `RESIDUE_USDC` (1 USDC) to its hub, all of it,
 *   wherever it came from.
 * Once the leg exited locally, its money is the local exit's: the unwind still closes a position and
 * times a move, but moves no money (no margin to spot, no purchase, no send, no sale, nothing home).
 *
 * THE BANDS widen by their base every six hours, to at most 10 %. The close's base is the narrower of the
 * owner's order bound and the perp's maintenance ceiling (a close at a cost under half the maintenance
 * rate never takes the account under maintenance), its clock the unwind's first close sent; the spot
 * band's base is the owner's order bound, its clock the unwind's first spot order sent. A band widens
 * only once orders are being offered, never while nobody drives the unwind.
 *
 * SETTLED: no position on the perp and no notional on DEX 0 (a perp whose position can't be read, a
 * delisted one, holds none while DEX 0 shows no notional), DEX 0's account value at most 0.01 USD, spot
 * USDC and this contract's USDC at most `RESIDUE_USDC` each (what is under it stays, the leg's, and is
 * never moved by the unwind, so a stranger's gift under it holds nothing), no move
 * of money between HyperEVM and HyperCore (the unwind's, or the execution key's before it) in the last
 * three HyperEVM blocks nor in the last `MOVE_L1_BLOCKS` of HyperCore's (a move, or a reduction, recorded
 * while HyperCore's clock could not be read is timed at the clock's first read by a step), and every residue dust or
 * quarantined. QUARANTINED residue cannot be sold or moved now, and does not hold the unwind open: a
 * pinned token worth at least
 * 0.01 USD whose sale at the spot band is under Hyperliquid's $10 minimum, whose price reads nothing, or
 * that went unfilled at the widest band (three offers or more, the last a day or more after the first,
 * its balance never under the first offer's); and spot USDC that can't move (HYPE under its reserve, the
 * USDC under a purchase's cost at HYPE's price read now; HYPE unpriced reads unsettled, or the USDC under
 * the first transfer's fee allowance, read unchanged since its own send in this unwind settled: an
 * account that never paid that fee drops it, and a top-up to the allowance moves it). Anyone may still
 * sell or move it later. A read that fails reads unsettled. The unwind ends by itself, `Unwound`, at the step that leaves
 * the leg settled; the key stays revoked until the owner allows it again.
 *
 * OWED is always nothing: this leg holds no debt.
 */
contract HyperliquidLegUnwind is HyperliquidLegState {
    /// The unwind's close as sent: its size (1e-8), its limit (1e8) and the band it was priced at
    event UnwindClose(uint64 sz, uint64 limit, uint16 bandBp);
    /// A HYPE purchase as sent: its size (Core wei), its limit (1e8) and its number in this band step
    event HypeBought(uint64 sz, uint64 limit, uint8 purchase);

    /// A pinned token offered at the widest band this many times, over at least `STALE_AFTER`, its balance
    /// never under the first offer's, is quarantined.
    uint8 internal constant STALE_OFFERS = 3;
    uint256 internal constant STALE_AFTER = 24 hours;

    /// The pacing kind of a capped close, apart from the whole close's (`K_CLOSE`)
    uint8 internal constant K_CLOSE_AT_MOST = 8;
    /// Hyperliquid's minimum order value, USD × 1e6 (the unit of steps × price)
    uint256 internal constant CLOSE_MIN_USD = 10e6;

    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERCORE) HyperliquidLegState(usdc) {}

    // ── the band ─────────────────────────────────────────────────────────────────────────────────────

    /// The band the unwind closes at now, bp: 0 when the perp's facts can't be read (nothing is closed
    /// then). Before the unwind's first close, its base.
    function unwindBandBp() external view delegated returns (uint16) {
        (, uint8 maxLev) = HyperCore.tryPerpInfo(HyperliquidStore.get().perp);
        return _band(maxLev);
    }

    function _band(uint8 maxLev) internal view returns (uint16) {
        if (maxLev == 0) return 0;
        uint256 base = RouteMath.ceilingBp(maxLev);
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        if (s.orderBoundBp < base) base = s.orderBoundBp;
        return _widened(base, s.closeFrom);
    }

    // ── the unwind: anyone, while unwinding or revoked ───────────────────────────────────────────────

    /// One step of the unwind. Counted only when it sent HyperCore an action, so a step with nothing to
    /// do voids no reading; the move home is a move between members, never counted.
    function unwindStep() external delegated nonReentrant {
        _step(type(uint64).max, K_CLOSE);
    }

    /// The same step, its close capped at `maxSteps` whole size steps of the perp (10^-szDecimals, the
    /// unit of a position, not of an order's size). A cap can only make a close smaller.
    function unwindStepAtMost(uint64 maxSteps) external delegated nonReentrant {
        _step(maxSteps, K_CLOSE_AT_MOST);
    }

    function _step(uint64 maxSteps, uint8 kind) internal {
        if (!_permissionless()) revert NotAllowed();
        _syncUnwind();
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        _timeUntimedMove(s);
        (bool flat, bool acted) = _close(s, maxSteps, kind);
        // once the leg exited locally, its money is the local exit's: the unwind moves none of it
        if (flat && !TransferStore.get().localExited && _moves(s)) acted = true;
        if (acted) ++TransferStore.get().opCount;
        _home();
        _endIfSettled();
    }

    /// Anyone, while unwinding or revoked: the leg's own HyperEVM USDC to its hub, needing no HyperCore
    /// read (those it tries never revert), so it goes even when the precompiles fail. A move between
    /// members, never counted.
    function sendHome() external delegated nonReentrant {
        if (!_permissionless()) revert NotAllowed();
        _home();
        _endIfSettled();
    }

    /// A move recorded with HyperCore's clock unreadable (`toMargin`'s or `localExit`'s, never settling),
    /// and a reduction the key sent so, are timed at the clock's first read since: each went before that
    /// read, so HyperCore's settling counted from it ends no sooner than its own.
    function _timeUntimedMove(HyperliquidStore.HyperliquidLayout storage s) internal {
        bool move = s.moveL1 == type(uint64).max;
        bool cut = s.inFlight.cutL1At == type(uint64).max;
        if (!move && !cut) return;
        uint64 l1 = HyperCore.tryL1BlockNumber();
        if (l1 == 0) return;
        if (move) s.moveL1 = l1;
        if (cut) s.inFlight.cutL1At = l1;
    }

    /// The leg's USDC when above `RESIDUE_USDC` (what is under it stays: a stranger's gift buys no transfer).
    function _home() internal {
        uint256 held = _usdcHeld();
        if (held > RESIDUE_USDC) _toHub(held);
    }

    /// The perp's close: whether DEX 0 is flat (its summary read, no notional, and no position on the
    /// perp, or the perp's position unreadable: DEX 0's notional holds every position the leg trades), and
    /// whether an order went. At most `maxSteps` size steps, paced by `kind`.
    function _close(HyperliquidStore.HyperliquidLayout storage s, uint64 maxSteps, uint8 kind)
        internal
        returns (bool flat, bool acted)
    {
        uint32 p = s.perp;
        (bool ok, HyperCore.Position memory pos) = HyperCore.tryPosition(address(this), p);
        (bool okm, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!okm) return (false, false);
        if (!ok || pos.szi == 0) return (m.ntlPos == 0, false);
        bool isBuy = pos.szi < 0;
        (uint8 szd, uint8 maxLev) = HyperCore.tryPerpInfo(p);
        uint16 band = _band(maxLev);
        uint64 o = HyperCore.tryPx(HyperCore.PX_ORACLE, p);
        uint64 mk = HyperCore.tryPx(HyperCore.PX_MARK, p);
        if (band == 0 || o == 0 || mk == 0) return (false, false);
        // whole size steps, at most `_closeMaxUsd` at the oracle (USD × 1e6 is steps × price) and at most
        // the caller's cap: the steps that follow, each reading the position again, send the rest
        uint64 held = uint64(isBuy ? -pos.szi : pos.szi);
        uint64 st = held;
        uint256 most = _closeMaxUsd(maxLev) / o;
        if (st > most && most > 0) st = uint64(most);
        if (st > maxSteps) st = maxSteps;
        uint64 limit = RouteMath.limitFor(o, mk, band, isBuy, szd);
        uint64 sz = st * uint64(10 ** (8 - szd));
        // a part of the position under the minimum would be refused: nothing sent, no pace taken. Valued
        // at the oracle and at the order's own limit (size 1e-8 × limit 1e8 is USD × 1e16), the lower
        if (st < held && (uint256(st) * o < CLOSE_MIN_USD || uint256(sz) * limit < CLOSE_MIN_USD * 1e10)) {
            return (false, false);
        }
        if (!_due(kind, p)) return (false, false);
        _orderIoc(p, isBuy, limit, sz, true, 0);
        if (s.closeFrom == 0) s.closeFrom = uint40(block.timestamp);
        emit UnwindClose(sz, limit, band);
        return (false, true);
    }

    /// The most one close order sends, USD × 1e6: half Hyperliquid's published maximum market order value
    /// for a perp of maximum leverage `maxLev` ($30M from 25x, $5M from 20x, $2M from 10x, else $500k; a
    /// limit order's is ten times that). The market figure holds whichever way an IOC is classed, and the
    /// half a position one margin tier down, so that no close is refused whole at every step.
    function _closeMaxUsd(uint8 maxLev) internal pure returns (uint256) {
        if (maxLev >= 25) return 15_000_000e6;
        if (maxLev >= 20) return 2_500_000e6;
        if (maxLev >= 10) return 1_000_000e6;
        return 250_000e6;
    }

    /// Once flat: the margin, HYPE, spot USDC and the pinned tokens, as the header says. Whether an
    /// action went.
    function _moves(HyperliquidStore.HyperliquidLayout storage s) internal returns (bool acted) {
        uint64 wd = HyperCore.tryWithdrawable(address(this));
        if (wd > 0 && _due(K_MARGIN, 0)) {
            HyperCore.usdClassTransfer(wd, false);
            s.toEvmRead = 0; // spot's read changes: the last send's is no evidence for it
            acted = true;
        }
        (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
        (bool okh, uint64 hTotal, uint64 hHold) = HyperCore.trySpotBalance(address(this), HYPE_TOKEN);
        if (!ok || !okh) return acted;
        uint64 usdc = total > hold ? total - hold : 0;
        _forgetLanded(s, usdc);
        uint64 hype = hTotal > hHold ? hTotal - hHold : 0;
        if (hype < _hypeReserve()) {
            if (_buyHype(s, usdc)) acted = true;
        } else if (_toEvm(s, usdc)) {
            acted = true;
        }
        for (uint256 i; i < PINNED; ++i) {
            if (_sellPinned(i) == 0) acted = true;
        }
    }

    /// One HYPE purchase from zero (`_purchase`) when spot's USDC pays for it, at most `MAX_PURCHASES` in
    /// each step of the spot band: an IOC that does not fill costs nothing, and the next step offers more.
    function _buyHype(HyperliquidStore.HyperliquidLayout storage s, uint64 usdc) internal returns (bool) {
        uint32 step = uint32(_steps(s.spotFrom));
        if (s.purchasesStep != step) (s.purchasesStep, s.purchases) = (step, 0);
        if (s.purchases >= MAX_PURCHASES) return false;
        (uint64 limit, uint64 steps, uint256 cost) = _purchase();
        if (limit == 0 || cost > usdc || !_due(K_BUY, 0)) return false;
        _orderIoc(SPOT_ASSET_OFFSET + HYPE_SPOT, true, limit, steps * STEP_WEI, false, 0);
        _spotSent();
        uint8 n = ++s.purchases;
        emit HypeBought(steps * STEP_WEI, limit, n);
        return true;
    }

    /// A HYPE purchase now: at the HYPE perp's oracle plus the spot band, the fewest 0.01 steps worth
    /// Hyperliquid's $10 minimum, and its cost in Core wei of USDC; `limit` 0 when HYPE can't be priced.
    function _purchase() internal view returns (uint64 limit, uint64 steps, uint256 cost) {
        uint256 px = uint256(HyperCore.tryPx(HyperCore.PX_ORACLE, HYPE_PERP)) * 1e4; // the HYPE perp: szDecimals 2
        limit = HyperCore.boundedPx(px, _spotBand(), true, 6);
        if (limit == 0) return (0, 0, 0);
        steps = uint64((uint256(SALE_MIN_USDC) * 100 + limit - 1) / limit);
        cost = uint256(steps) * limit / 100;
    }

    /// Spot USDC to this contract on HyperEVM, by the spot USDC send's rule (`_spotUsdcSend`). Whole
    /// HyperEVM units only; nothing while spot holds at most `RESIDUE_USDC`, no send under 0.01 USDC, nor
    /// while HyperCore's clock can't be read (the send's settling is timed on it).
    function _toEvm(HyperliquidStore.HyperliquidLayout storage s, uint64 usdc) internal returns (bool) {
        if (usdc <= RESIDUE_USDC * 100) return false;
        uint64 amount = _spotUsdcSend(s, usdc);
        amount -= amount % 100; // HyperEVM's USDC has 6 decimals
        // 0 (a dropped send's read), or at least 0.01 USDC: spot holds over `RESIDUE_USDC`, and the fee's
        // allowance is kept back only from a read that leaves 0.01 USDC
        if (amount == 0) return false;
        uint64 l1 = HyperCore.tryL1BlockNumber();
        if (l1 == 0 || !_due(K_TO_EVM, 0)) return false;
        HyperCore.sendAsset(USDC_SYSTEM, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, USDC_TOKEN, amount);
        _moved(l1);
        s.toEvmRead = usdc;
        return true;
    }

    /// Every step and move home first forgets a send that landed, the unwind ended or not (a late
    /// re-read after it is sent the same way): only a dropped send's read outlives it. Then the unwind
    /// ends at the step (or the move home) that leaves the leg settled.
    function _endIfSettled() internal {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
        if (ok) _forgetLanded(s, total > hold ? total - hold : 0);
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.unwinding) return;
        (bool done,) = _settledNow();
        if (!done) return;
        c.unwinding = false;
        s.ended = true;
        emit Unwound(c.runEpoch);
    }

    // ── the readings ─────────────────────────────────────────────────────────────────────────────────

    /// Nothing: this leg holds no debt.
    function owed() external view delegated returns (uint256) {
        return 0;
    }

    function status() external view delegated returns (LegStatus memory) {
        return _status();
    }

    function _status() internal view override returns (LegStatus memory) {
        (bool settled, bool quarantined) = _settledNow();
        return _legStatus(settled, quarantined, 0);
    }

    /// No position open, so the leg may take a run: no perp position and nothing in flight (as
    /// `inFlight()` reads it). What it holds beside (USDC anywhere, HYPE, the pinned tokens) is no
    /// position. A summary that fails is not admissible; a position that can't be read is none while DEX 0
    /// shows no notional.
    function runAdmissible() external view delegated returns (bool) {
        return _flatNow();
    }

    /// Settled and quarantined, as the header says; never a revert.
    function _settledNow() internal view returns (bool, bool) {
        (bool clean, bool quarantined) = _residue();
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        // a move recorded with no readable clock settles only once a step has timed it (`_timeUntimedMove`)
        if (!clean || !_movesSettled() || IERC20(USDC).balanceOf(address(this)) > RESIDUE_USDC) {
            return (false, quarantined);
        }
        (bool ok, HyperCore.Position memory pos) = HyperCore.tryPosition(address(this), s.perp);
        (bool okm, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!okm || m.ntlPos != 0 || (ok && pos.szi != 0) || m.accountValue > DUST_VALUE) return (false, quarantined);
        (bool oks, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
        if (!oks) return (false, quarantined);
        if (total <= RESIDUE_USDC * 100) return (true, quarantined);
        // spot USDC a send dropped for the first transfer's fee, that send's settling over (checked above)
        if (total > hold && _dropped(s, total - hold)) return (true, true);
        // spot USDC that can't move is quarantined: no HYPE for the transfer, and less than a purchase of it
        // costs at a price read now (so at most a purchase's cost, about $11 at the widest band); with HYPE
        // unpriced nothing is known of that cost, and the leg reads unsettled
        (bool okh, uint64 hTotal, uint64 hHold) = HyperCore.trySpotBalance(address(this), HYPE_TOKEN);
        if (!okh || (hTotal > hHold ? hTotal - hHold : 0) >= _hypeReserve()) return (false, quarantined);
        (uint64 limit,, uint256 cost) = _purchase();
        if (limit == 0 || cost <= (total > hold ? total - hold : 0)) return (false, quarantined);
        return (true, true);
    }

    /// The pinned tokens: `clean` when each is dust or quarantined (every read taken), `quarantined` when
    /// one is. HYPE counts above its fee's reserve, at its perp's oracle; a stablecoin at 1 USD. Judged at
    /// the band their sale is sent at. The unwind's offers count only while anyone may act (unwinding or
    /// revoked): a leg the owner's key allowed again reads none of them.
    function _residue() internal view returns (bool clean, bool quarantined) {
        clean = true;
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        uint64 reserve = _hypeReserve();
        uint16 band = _spotBand();
        bool current = _current() && _permissionless();
        for (uint256 i; i < PINNED; ++i) {
            (uint64 token,) = _pinned(i);
            (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), token);
            if (!ok) {
                clean = false;
                continue;
            }
            uint64 avail = total > hold ? total - hold : 0;
            uint64 offered = avail; // the balance the offers recorded
            if (i == 0) {
                total = total > reserve ? total - reserve : 0;
                avail = avail > reserve ? avail - reserve : 0;
            }
            if (total == 0) continue;
            // the HYPE perp has 2 size decimals: its price in 1e8 is its oracle × 1e4
            uint256 px = i == 0 ? uint256(HyperCore.tryPx(HyperCore.PX_ORACLE, HYPE_PERP)) * 1e4 : 1e8;
            if (px == 0) {
                quarantined = true;
            } else if (uint256(total) * px / 1e8 >= uint256(uint64(DUST_VALUE)) * 100) {
                // worth 0.01 USD or more (Core wei of USDC, 8 dp): sellable, or quarantined when the sale
                // `_sellPinned` would send is under the minimum, or went unfilled at the widest band
                HyperliquidStore.Offer storage o = s.offers[i];
                if (
                    uint256(avail / STEP_WEI) * HyperCore.boundedPx(px, band, false, 6) / 100 < SALE_MIN_USDC
                        || (current
                            && o.count >= STALE_OFFERS
                            && uint256(o.lastAt) >= uint256(o.firstAt) + STALE_AFTER
                            && offered >= o.firstBalance)
                ) {
                    quarantined = true;
                } else {
                    clean = false;
                }
            }
        }
    }

    /// What the leg holds and moved, read now, in the one encoding its hub reads in every state: two
    /// holdings, the counters, the block, the block of its latest move, its count of operations.
    function holdings()
        external
        view
        delegated
        returns (
            Holding[] memory h,
            uint256[MAX_MEMBERS - 1] memory sent,
            uint256[MAX_MEMBERS - 1] memory received,
            uint64 observationBlock,
            uint64 lastMoveBlock,
            uint64 ops
        )
    {
        (h, observationBlock, lastMoveBlock) = _holdings();
        TransferStore.TransferLayout storage y = TransferStore.get();
        return (h, y.sentTo, y.receivedFrom, observationBlock, lastMoveBlock, y.opCount);
    }

    /// `USD`: DEX 0's account value less the perp at its mark (`accountValue − szi × markPx`, the perp's
    /// cash) + spot USDC + the leg's own USDC on HyperEVM; the short's id: the perp's size `szi`, which
    /// the hub values at its own price; 18 decimals. A HyperCore read that fails reverts: a reading with a
    /// part read as zero would mislead the hub; but a perp whose position can't be read (a delisted one)
    /// holds none while DEX 0 shows no notional. A flat account reads neither the mark nor the perp's facts.
    function _holdings() internal view override returns (Holding[] memory h, uint64, uint64) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        uint32 p = s.perp;
        (bool ok, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_MARGIN_SUMMARY);
        (bool okp, HyperCore.Position memory pos) = HyperCore.tryPosition(address(this), p);
        if (!okp && m.ntlPos != 0) revert HyperCore.PrecompileFailed(HyperCore.PX_POSITION);
        int256 szi = pos.szi;
        int256 cash = m.accountValue;
        int256 size;
        if (szi != 0) {
            // szi in 10^-szDecimals, the mark in 10^-(6 - szDecimals): their product in USD × 1e6
            cash -= szi * int256(uint256(HyperCore.markPx(p)));
            size = szi * int256(10 ** (18 - uint256(HyperCore.perpSzDecimals(p))));
        }
        int256 usd = cash * 1e12 + int256(uint256(HyperCore.spotBalance(address(this), USDC_TOKEN).total)) * 1e10
            + int256(_usdcHeld()) * 1e12;
        h = new Holding[](2);
        h[0] = Holding(Assets.USD, usd);
        h[1] = Holding(s.asset, size);
        return (h, uint64(block.number), TransferStore.get().lastMoveBlock);
    }

    // ── the report ───────────────────────────────────────────────────────────────────────────────────

    /// The leg's report to its hub: the run's execution key's while the leg runs, anyone's otherwise
    /// (`_checkReporter`).
    function report() external delegated nonReentrant {
        _checkReporter();
        _report();
    }
}
