// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHyperliquidPortfolioMarginLegUnwind} from "./interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "./lib/HyperCorePortfolioMargin.sol";
import {PortfolioMarginRatio} from "./lib/PortfolioMarginRatio.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {LegStatus} from "./lib/StrategyMessages.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "./HyperliquidPortfolioMarginLegState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {Assets, Holding, MAX_MEMBERS, MemberTypes, HyperliquidPortfolioMarginSection} from "./Types.sol";

/*
 * The portfolio-margin leg's UNWIND MODULE, run by DELEGATECALL in a leg's storage: the permissionless
 * unwind, the switch back to the standard mode, the leg's readings for its hub (`owed`, `status`,
 * `holdings`, `runAdmissible`) and its report. Its Circle mints are the margin module's.
 *
 * THE UNWIND takes the account to cash and brings the USDC home. While the leg is unwinding or revoked
 * anyone drives it, `unwindStep` at a time, by fixed rules that give no caller a choice of size, price or
 * destination. Each step reads the account and sends HyperCore at most ONE action, the first of these the
 * account still calls for; it never sends a growth order, and the ratio is not read (an exit's liveness
 * comes before it, by the owner's own stop):
 * - the larger leg reduced, by at most one largest order of the section: the short bought back
 *   (reduce-only, at the stricter of the oracle and the mark, its last buyback whole however small, which
 *   the venue accepts under its $10 minimum), or the spot HYPE sold (from the higher of the spot price and
 *   the oracle less the conversion band, never past the HYPE held, while the sale is worth Hyperliquid's
 *   $10). HYPE above its fee's reserve counts as the spot leg; what is in flight of each leg is counted
 *   out of it, so a step never sells or buys back twice what is there. A leg that can't be priced now is
 *   not reduced, and the other may be; with no short left, the spot is sold while a sale meets $10.
 *   While HYPE's borrow-lend read fails and the account may be in portfolio margin, the spot held is
 *   unknown: no spot step, and the buybacks unconfirmed, this one with them, at most one largest order,
 *   as the route's buyback with the ratio unknown, until the read answers again;
 * - once flat (no position, no loan of USDC nor of HYPE, nothing in flight, no withdrawal waiting): in
 *   the standard mode DEX 0's withdrawable margin to spot; then the cash to the leg on HyperEVM, as the
 *   key's withdrawal is recorded (its debit held in flight, then judged landed or dropped): the USDC
 *   supplied plus spot's `total - hold`, by the first transfer fee's
 *   rule (`_spotUsdcSend`), never 1 USDC or less (`RESIDUE_USDC`);
 * - then, the cash out handled and its moves settled, the switch back to the standard mode
 *   (`_switchStandard`) while one is due (`_switchDue`), paced 20 blocks, so the local exit can send the
 *   HYPE. The cash out takes the USDC supplied plus spot's (the balance is the two together: HyperCore
 *   may hold part of a token on spot and part supplied, never the same money in both), so an account
 *   read as standard while in portfolio margin sends its cash before it switches;
 * - with no HyperCore action to send, the leg's HyperEVM USDC above `RESIDUE_USDC` to its hub, all of it.
 * Once the leg exited locally its money is the local exit's: the unwind still reduces a position and times
 * a move, but moves no money.
 *
 * THE BAND is the owner's reduce band, widened by itself every six hours from this stop's first unwind
 * order, to at most 10 %: its clock starts only once an order is offered, and then runs with time, so a
 * step after a long pause is priced at the wider band at once.
 *
 * SETTLED: back in the standard mode, no switch due, the latest switch back past its window and no HYPE
 * read supplied, flat (`_flatNow`), no move between HyperEVM and HyperCore outstanding, DEX 0's account value
 * within 0.01 USD of zero, the cash at most `RESIDUE_USDC` in the two places it can be together (the USDC
 * supplied plus spot's), the leg's HyperEVM USDC at most `RESIDUE_USDC`, and the HYPE above its reserve unsellable: a sale
 * under $10, or HYPE that can't be priced now (QUARANTINED; anyone may still sell it later). Cash the first
 * transfer's fee drops, read unchanged since its own send in this stop, is quarantined too. A read that
 * fails reads unsettled, but for a borrow-lend read of an account none of whose borrow-lend reads ever
 * answered: it holds no state there. The unwind ends by itself, `Unwound`, at the step that leaves the leg settled; the
 * key stays revoked until the owner allows it again.
 *
 * THE SWITCH BACK (`exitStandard`, and the unwind's last step): HYPE leaves an account in portfolio margin
 * only once the account is back in the standard mode, so the local exit waits for it. Anyone may send it
 * once the leg is revoked, flat and its moves settled, while one is due: the account read in portfolio
 * margin, or a switch to it sent since the last switch back (it may have applied with no fingerprint
 * seen), or a switch back past its window with the reserve still showing USDC above `RESIDUE_USDC` or any
 * HYPE supplied (HyperCore dropped it), which sends it again. It forgets the bootstrap's fingerprint
 * first, so a later run grows only after the switch to portfolio margin and a new fingerprint.
 *
 * OWED is always nothing: the leg's loan is repaid on HyperCore, never by its hub.
 */
contract HyperliquidPortfolioMarginLegUnwind is HyperliquidPortfolioMarginLegState, MemberTransport, IHyperliquidPortfolioMarginLegUnwind {
    /// An order of the unwind as sent: its asset (the perp, or the spot pair's asset id), side, size
    /// (1e-8 HYPE), limit (1e8) and the band it was priced at
    event UnwindOrder(uint32 asset, bool isBuy, uint64 sz, uint64 limit, uint16 bandBp);
    /// The switch back to the standard mode sent, at HyperCore's block `l1`: sent, not known to apply
    event StandardSent(uint64 l1);

    error NotFlat();

    /// Hyperliquid's $10 order minimum, in Core wei of USDC (8 decimals)
    uint64 internal constant SALE_MIN_USDC = 10e8;
    /// An account value within this of zero is dust: 0.01 USD (USD x 1e6)
    int64 internal constant DUST_VALUE = 10_000;
    /// HYPE kept for HyperCore's transfer fee, Core wei (8 decimals); the least, raised with HyperEVM's
    /// base fee (`_hypeReserve`)
    uint64 internal constant HYPE_FEE_RESERVE = 20_000;
    uint256 internal constant HYPE_FEE_GAS = 200_000;
    /// The unwind's band widens by its base every this long
    uint256 internal constant UNWIND_WIDEN_EVERY = 6 hours;
    /// The pacing kinds of the switch back and of the margin's move to spot
    uint8 internal constant K_STANDARD = 2;
    uint8 internal constant K_MARGIN = 3;

    /// The account as one step reads it; a field whose read failed is never used as zero.
    struct Book {
        bool okPos;
        int64 szi;
        bool okUsdc; // USDC's borrow-lend read answered
        uint64 borrowUsdc;
        uint64 supplyUsdc;
        bool okSpot; // spot USDC and spot HYPE read
        uint64 spotUsdc; // spot `total - hold`, nothing when the hold reads above it
        bool okHype; // HYPE's borrow-lend read answered
        uint64 borrowHype;
        uint64 hype; // HYPE held: the HYPE supplied plus spot's `total - hold`
        uint64 supplyHype;
        uint64 oracle;
        uint64 mark;
        uint64 spotPx;
    }

    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) HyperliquidPortfolioMarginLegState(usdc) {}

    // ── the unwind: anyone, while unwinding or revoked ───────────────────────────────────────────────

    /// One step of the unwind, as the module's header says. Counted only when it sent HyperCore an
    /// action; the move home is a move between members, never counted. Never reverts on a read.
    function unwindStep() external delegated nonReentrant {
        if (!_permissionless()) revert NotAllowed();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        _timeUntimedMove();
        uint64 l1 = HyperCore.tryL1BlockNumber();
        if (s.switchL1 == type(uint64).max && l1 != 0) s.switchL1 = l1;
        _liveInFlight(s, l1);
        _judgeWithdrawal(s, l1);
        Book memory b = _read(s);
        if ((b.okUsdc || b.okHype) && !s.reserveSeen) s.reserveSeen = true;
        bool acted = _reduce(s, b, l1);
        if (!acted && !TransferStore.get().localExited) acted = _moveOut(s, b, l1);
        if (!acted && _switchDue(s, b, l1) && _movesSettledAt(l1) && _flatAt(l1) && _due(K_STANDARD, 0)) {
            _switchStandard(s, l1);
            acted = true;
        }
        if (acted) ++TransferStore.get().opCount;
        else _home();
        _endIfSettled();
    }

    /// Anyone, while unwinding or revoked: the leg's own HyperEVM USDC to its hub, needing no HyperCore
    /// read, so it goes even when the precompiles fail. A move between members, never counted.
    function sendHome() external delegated nonReentrant {
        if (!_permissionless()) revert NotAllowed();
        _home();
        _endIfSettled();
    }

    /// The switch back to the standard mode (`_switchStandard`): by anyone once the leg is revoked and a
    /// switch is due (`_switchDue`; else `NotAllowed`), flat with its moves settled (`NotFlat`), paced 20
    /// blocks (`TooEarly`). Counted: the switch moves the account's balances between places.
    function exitStandard() external delegated nonReentrant {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        uint64 l1 = HyperCore.tryL1BlockNumber();
        if (!ControlStore.get().revoked || !_switchDue(s, _read(s), l1)) revert NotAllowed();
        if (!_movesSettledAt(l1) || !_flatAt(l1)) revert NotFlat();
        if (!_due(K_STANDARD, 0)) revert TooEarly();
        _switchStandard(s, l1);
        ++TransferStore.get().opCount;
    }

    /// A switch back is pending by the leg's own record: the account read in portfolio margin (not
    /// `exited`), or a switch to it sent since the last switch back (`portfolioMarginEnabledL1`), which may have applied
    /// with no fingerprint seen.
    function _switchPending(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s) internal view returns (bool) {
        return !s.exited || s.portfolioMarginEnabledL1 != 0;
    }

    /// A switch back is due: pending, or the latest one past its window (`SETTLE_L1_BLOCKS` at HyperCore's
    /// block `l1`) with the reserve read in `b` still showing USDC supplied above `RESIDUE_USDC` or any HYPE
    /// supplied: HyperCore dropped it, and it is sent again.
    function _switchDue(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Book memory b, uint64 l1) internal view returns (bool) {
        if (_switchPending(s)) return true;
        return _expired(s.switchL1, l1) && (b.supplyUsdc > RESIDUE_USDC * 100 || b.supplyHype != 0);
    }

    /// CoreWriter 16, mode 1, for this account: the bootstrap's fingerprint, tries and short forgotten,
    /// the switch to portfolio margin no longer pending, the account read as standard, and the switch's
    /// HyperCore block kept (the most a block can be when unread, timed by the next step).
    function _switchStandard(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 l1) internal {
        (s.portfolioMarginSeen, s.bootL1, s.bootTries, s.exited, s.portfolioMarginEnabledL1) = (false, 0, 0, true, 0);
        s.switchL1 = l1 == 0 ? type(uint64).max : l1;
        HyperCorePortfolioMargin.setAbstraction(HyperCorePortfolioMargin.STANDARD);
        emit StandardSent(l1);
    }

    /// The account as a step reads it: the position, both tokens' borrow-lend state and spot balances,
    /// the perp's oracle and mark, the spot price; every read capped, none reverting.
    function _read(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s) internal view returns (Book memory b) {
        HyperliquidPortfolioMarginSection storage a = s.section;
        HyperCore.Position memory pos;
        (b.okPos, pos) = HyperCore.tryPosition(address(this), a.perp);
        b.szi = pos.szi;
        (b.okUsdc, b.borrowUsdc, b.supplyUsdc) = HyperCorePortfolioMargin.tryBorrowLend(address(this), USDC_TOKEN);
        uint64 supplyHype;
        (b.okHype, b.borrowHype, supplyHype) = HyperCorePortfolioMargin.tryBorrowLend(address(this), a.spotToken);
        b.supplyHype = supplyHype;
        (bool okU, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
        b.spotUsdc = hold <= total ? total - hold : 0;
        (bool okH, uint64 hTotal, uint64 hHold) = HyperCore.trySpotBalance(address(this), a.spotToken);
        uint64 spotHype = hHold <= hTotal ? hTotal - hHold : 0;
        b.okSpot = okU && okH;
        // the balance is spot plus supplied: HyperCore may hold part of it on spot and part supplied, and
        // the two are never the same money
        b.hype = _sum(supplyHype, spotHype);
        b.oracle = HyperCore.tryPx(HyperCore.PX_ORACLE, a.perp);
        b.mark = HyperCore.tryPx(HyperCore.PX_MARK, a.perp);
        (, b.spotPx) = HyperCorePortfolioMargin.trySpotPx(a.spotPair);
    }

    /// The larger leg reduced by one order, as the header says. Whether an order went.
    function _reduce(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Book memory b, uint64 l1) internal returns (bool) {
        HyperliquidPortfolioMarginSection storage a = s.section;
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f = s.inFlight;
        uint16 band = _band(s);
        uint64 short_ = b.okPos && b.szi < 0 ? uint64(-b.szi) : 0;
        short_ = short_ > f.cutPerp ? short_ - f.cutPerp : 0;
        (uint64 st, uint64 limit, uint256 avail) = _sale(s, b, band, f.cutSpot);
        uint8 szd = a.perpSzDecimals;
        // HYPE's read failing where the account may be in portfolio margin: the spot is unknown (no sale
        // then, `_sale`), and the buybacks unconfirmed, this one with them, stay within one largest order
        bool blind = !b.okHype && _switchPending(s);
        uint64 room = a.maxOrderSz;
        if (blind) room = room > f.cutPerp ? room - f.cutPerp : 0;
        bool buy = short_ != 0 && room != 0 && (blind || st == 0 || avail < uint256(short_) * 10 ** (8 - szd))
            && b.oracle != 0 && b.mark != 0;
        if (!buy && st == 0) return false;
        uint32 asset = SPOT_ASSET_OFFSET + a.spotPair;
        uint64 sz = st * uint64(SPOT_STEP);
        uint64 cutPx = limit / 100;
        if (buy) {
            // the short, the larger leg (or the spot unsellable): bought back by one largest order, whole
            // when it is less
            (asset, st) = (a.perp, short_ < room ? short_ : room);
            limit = RouteMath.limitFor(b.oracle, b.mark, band, true, szd);
            sz = st * uint64(10 ** (8 - szd));
            cutPx = RouteMath.pxOf(limit, szd, true);
        }
        HyperCore.orderIoc(asset, buy, limit, sz, buy, 0);
        _addCut(f, !buy, st, cutPx, l1);
        _clock(s);
        emit UnwindOrder(asset, buy, sz, limit, band);
        return true;
    }

    /// The spot sale a step would send: its size steps (0 none), its limit (1e8), and the HYPE it is taken
    /// from (8 decimals): the HYPE held less `cut` steps in flight and the fee's reserve. None while a loan
    /// of HYPE may exist (a sale would deepen it), under Hyperliquid's $10, or with HYPE unpriced (`limit`
    /// 0 then, `avail` still read).
    function _sale(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Book memory b, uint16 band, uint64 cut)
        internal
        view
        returns (uint64 st, uint64 limit, uint256 avail)
    {
        uint256 out = uint256(cut) * SPOT_STEP + _hypeReserve();
        if (!b.okSpot || b.hype <= out) return (0, 0, 0);
        avail = b.hype - out;
        if ((!b.okHype && _switchPending(s)) || b.borrowHype != 0) return (0, 0, avail);
        limit = _saleLimit(s, b, band);
        uint256 n = avail / SPOT_STEP;
        uint256 most = _allowance(s.section) / SPOT_STEP;
        if (n > most) n = most;
        if (limit == 0 || n * limit / 100 < SALE_MIN_USDC) return (0, limit, avail);
        st = uint64(n);
    }

    /// A spot sale's limit (1e8) at `band`: from the higher of the spot price and the oracle less the
    /// conversion band, so a spot read far under the index sells nothing at its price; 0 with neither read.
    function _saleLimit(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Book memory b, uint16 band) internal view returns (uint64) {
        uint256 ref = b.spotPx;
        uint256 low = uint256(b.oracle) * 10 ** s.section.perpSzDecimals * (BP - PortfolioMarginRatio.CONV_BAND_BP) / BP;
        if (low > ref) ref = low;
        if (ref == 0) return 0;
        return HyperCore.boundedPx(ref * 100, band, false, 8 - SPOT_SZ_DECIMALS);
    }

    /// Once flat, the margin to spot (the standard mode) or the cash to HyperEVM, as the header says.
    /// Whether an action went.
    function _moveOut(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Book memory b, uint64 l1) internal returns (bool) {
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f = s.inFlight;
        bool standard = s.exited;
        if (l1 == 0 || !b.okPos || b.szi != 0 || s.wdAmount != 0) return false;
        if ((f.spotSteps | f.perpSteps | f.cutSpot | f.cutPerp | f.debit) != 0) return false;
        // a loan's read that fails is none only in the standard mode
        if ((!b.okUsdc || !b.okHype) && !standard) return false;
        if (b.borrowUsdc != 0 || b.borrowHype != 0) return false;
        if (standard) {
            uint64 wd = HyperCore.tryWithdrawable(address(this));
            if (wd != 0 && _due(K_MARGIN, 0)) {
                HyperCore.usdClassTransfer(wd, false);
                return true;
            }
        }
        if (!b.okSpot && standard) return false;
        // the two places together: an account read as standard while in portfolio margin holds its cash
        // supplied, and sends it as portfolio margin does
        uint64 cash = _sum(b.supplyUsdc, b.spotUsdc);
        _forgetLanded(s, cash);
        if (cash <= RESIDUE_USDC * 100) return false;
        uint64 amount = _spotUsdcSend(s, cash);
        amount -= amount % 100; // HyperEVM's USDC has 6 decimals
        if (amount < uint64(DUST_USDC) * 100) return false;
        _sendWithdrawal(s, amount, l1);
        (s.toEvmRead, s.toEvmFor) = (cash, ControlStore.get().unwindStartedAt);
        return true;
    }

    /// The leg's USDC when above `RESIDUE_USDC` (what is under it stays: a stranger's gift buys no transfer).
    function _home() internal {
        uint256 held = _usdcHeld();
        if (held > RESIDUE_USDC) _toHub(held);
    }

    /// The unwind ends at the step (or the move home) that leaves the leg settled.
    function _endIfSettled() internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.unwinding) return;
        (bool done,) = _settledNow();
        if (!done) return;
        c.unwinding = false;
        HyperliquidPortfolioMarginStore.get().unwindFrom = 0;
        emit Unwound(c.runEpoch);
    }

    /// The reduce band now: the owner's, widened by itself every `UNWIND_WIDEN_EVERY` since this stop's
    /// first unwind order, to at most `MAX_BAND_BP`.
    function _band(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s) internal view returns (uint16) {
        uint256 base = s.params.reduceBoundBp;
        uint40 from = s.unwindFrom;
        uint256 k;
        if (from != 0 && s.unwindFor == ControlStore.get().unwindStartedAt) {
            k = (block.timestamp - from) / UNWIND_WIDEN_EVERY;
        }
        uint256 band = base * (1 + k);
        return uint16(band < MAX_BAND_BP ? band : MAX_BAND_BP);
    }

    /// An unwind order went: the band's clock starts at this stop's first.
    function _clock(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s) internal {
        uint64 started = ControlStore.get().unwindStartedAt;
        if (s.unwindFor != started || s.unwindFrom == 0) (s.unwindFrom, s.unwindFor) = (uint40(block.timestamp), started);
    }

    /// HYPE kept on HyperCore for its transfers' fee, Core wei: `HYPE_FEE_GAS` at HyperEVM's base fee, at
    /// least `HYPE_FEE_RESERVE`.
    function _hypeReserve() internal view returns (uint256) {
        uint256 r = HYPE_FEE_GAS * block.basefee / 1e10; // wei (18 dp) to Core wei (8 dp)
        return r > HYPE_FEE_RESERVE ? r : HYPE_FEE_RESERVE;
    }

    // ── the readings ─────────────────────────────────────────────────────────────────────────────────

    /// Nothing: the leg's loan is repaid on HyperCore, never by its hub.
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

    /// No position open (`_flatNow`): what the leg reads itself, with a fixed gas, before it records its
    /// owner's run.
    function runAdmissible() external view delegated returns (bool) {
        return _flatNow();
    }

    /// Settled and quarantined, as the header says; never a revert.
    function _settledNow() internal view returns (bool, bool) {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        if (_switchPending(s)) return (false, false);
        uint64 now_ = HyperCore.tryL1BlockNumber();
        uint64 sw = s.switchL1;
        if (sw != 0 && !_expired(sw, now_)) return (false, false);
        if (_usdcHeld() > RESIDUE_USDC || !_movesSettledAt(now_) || !_flatAt(now_)) return (false, false);
        (bool okm, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!okm || m.accountValue > DUST_VALUE || m.accountValue < -DUST_VALUE) return (false, false);
        Book memory b = _read(s);
        // a switch back HyperCore dropped leaves the cash or the HYPE supplied: unsettled, and the switch due
        // again. Once a switch back was sent the account may still be in portfolio margin, so only a
        // borrow-lend read that answers shows nothing supplied, once any borrow-lend read of the account
        // ever answered (`reserveSeen`: it holds state there, and HyperCore keeps answering for both tokens
        // once back in the standard mode). An account in portfolio margin answers before its switch back,
        // so the flag is set first. A leg whose reads never answered holds no such state: a switch to
        // portfolio margin HyperCore refused, or none sent; its reads that fail are no state.
        if (!b.okSpot || (sw != 0 && s.reserveSeen && !(b.okUsdc && b.okHype)) || b.supplyHype != 0) {
            return (false, false);
        }
        bool quarantined;
        // the cash is the USDC supplied plus spot's, as the cash out reads it
        uint64 cash = _sum(b.supplyUsdc, b.spotUsdc);
        if (cash > RESIDUE_USDC * 100) {
            // cash the first transfer's fee drops, read unchanged since its own send in this stop
            if (_spotUsdcSend(s, cash) != 0) return (false, false);
            quarantined = true;
        }
        // flat: nothing in flight, so no sale is counted out of the HYPE
        (uint64 st,, uint256 avail) = _sale(s, b, _band(s), 0);
        if (st != 0) return (false, quarantined);
        return (true, quarantined || avail != 0);
    }

    /// What the leg holds and moved, read now, in the one encoding its hub reads in every state: three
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

    /// Three holdings, never netted, 18 decimals. `USD`: the account's signed USDC `T` (DEX 0's account
    /// value, plus the USDC cash, less the USDC borrowed) less the perp at its mark (`szi x mark`), plus
    /// the leg's own USDC on HyperEVM. HYPE (the coin's asset): the HYPE held, less any borrowed. The same
    /// asset again: the short's `szi`, which the hub values at its own price. At the mark the three come to
    /// the account's equity. A token's balance is its spot plus its supplied: HyperCore may hold part of
    /// it on spot and part supplied at the same time (supplied in portfolio margin, on spot again in the
    /// standard mode), and the two are never the same money. A HyperCore read that fails reverts (a reading
    /// with a part read as zero would mislead the hub), but for a borrow-lend read in the standard mode,
    /// where the venue answers nothing for a token the account holds no state in and no loan exists. Spot
    /// counts its `total`: what an order holds (`hold`) is still the account's; the unwind's sales and its
    /// cash out take `total - hold`, what can move now.
    function _holdings() internal view override returns (Holding[] memory h, uint64, uint64) {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        HyperliquidPortfolioMarginSection storage a = s.section;
        // a failed borrow-lend read is nothing only for an account that never held reserve state (a switch
        // back sent is not proof it applied: one HyperCore dropped leaves the balances supplied)
        bool standard = s.exited && !s.reserveSeen;
        (bool ok, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_MARGIN_SUMMARY);
        HyperCore.Position memory pos;
        (ok, pos) = HyperCore.tryPosition(address(this), a.perp);
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_POSITION);
        (uint64 bU, uint64 sU) = _borrowLend(USDC_TOKEN, standard);
        (uint64 bH, uint64 sH) = _borrowLend(a.spotToken, standard);
        uint64 tU = _spotTotal(USDC_TOKEN);
        uint64 tH = _spotTotal(a.spotToken);
        int256 usd = (int256(m.accountValue) + int256(_usdcHeld())) * 1e12
            + (int256(uint256(sU) + tU) - int256(uint256(bU))) * 1e10;
        int256 size;
        if (pos.szi != 0) {
            uint64 mk = HyperCore.tryPx(HyperCore.PX_MARK, a.perp);
            if (mk == 0) revert HyperCore.PrecompileFailed(HyperCore.PX_MARK);
            // szi in 10^-szDecimals, the mark in 10^-(6 - szDecimals): their product in USD x 1e6
            usd -= int256(pos.szi) * int256(uint256(mk)) * 1e12;
            size = int256(pos.szi) * int256(10 ** (18 - uint256(a.perpSzDecimals)));
        }
        bytes32 asset = s.holding;
        h = new Holding[](3);
        h[0] = Holding(Assets.USD, usd);
        h[1] = Holding(asset, (int256(uint256(sH) + tH) - int256(uint256(bH))) * 1e10);
        h[2] = Holding(asset, size);
        return (h, uint64(block.number), TransferStore.get().lastMoveBlock);
    }

    /// Two balances of one token added, at most the largest `uint64` (a read never reverts).
    function _sum(uint64 x, uint64 y) internal pure returns (uint64) {
        uint256 t = uint256(x) + y;
        return t > type(uint64).max ? type(uint64).max : uint64(t);
    }

    /// A token's borrow and supply value (8 decimals); a read that fails is nothing in the standard mode,
    /// else it reverts.
    function _borrowLend(uint64 token, bool standard) internal view returns (uint64 borrow, uint64 supply) {
        bool ok;
        (ok, borrow, supply) = HyperCorePortfolioMargin.tryBorrowLend(address(this), token);
        if (!ok && !standard) revert HyperCore.PrecompileFailed(HyperCorePortfolioMargin.PX_BORROW_LEND_USER);
    }

    /// A token's spot total (8 decimals); a read that fails reverts.
    function _spotTotal(uint64 token) internal view returns (uint64 total) {
        bool ok;
        (ok, total,) = HyperCore.trySpotBalance(address(this), token);
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_SPOT_BALANCE);
    }

    // ── the report ───────────────────────────────────────────────────────────────────────────────────

    /// The leg's report to its hub: the run's execution key's while the leg runs, anyone's otherwise
    /// (`_checkReporter`).
    function report() external delegated nonReentrant {
        _checkReporter();
        _report();
    }
}
