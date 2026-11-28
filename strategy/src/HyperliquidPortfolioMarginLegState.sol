// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCore} from "./lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "./lib/HyperCorePortfolioMargin.sol";
import {PortfolioMarginRatio} from "./lib/PortfolioMarginRatio.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {MAX_MEMBERS, MemberTypes, HyperliquidPortfolioMarginLegParams, HyperliquidPortfolioMarginSection} from "./Types.sol";

/// The portfolio-margin leg's modules, each with its code hash.
struct HyperliquidPortfolioMarginModules {
    address route;
    bytes32 routeHash;
    address unwind;
    bytes32 unwindHash;
    address margin;
    bytes32 marginHash;
    address owner;
    bytes32 ownerHash;
}

/// The portfolio-margin leg's own state: its section of the profile and the owner's bounds, the account's
/// mode as the leg knows it, the orders in flight on both assets, the growth budget and the pacing of its
/// actions.
library HyperliquidPortfolioMarginStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hyperliquid-portfolio-margin")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x26e4dc239725bd6fa23648409d73fdafe98bc1a19829cb047d726fa3a5f99c00;

    /// @custom:storage-location erc7201:dltx.strategy.hyperliquid-portfolio-margin
    struct HyperliquidPortfolioMarginLayout {
        HyperliquidPortfolioMarginSection section; // the profile's section, checked on HyperCore and fixed at creation
        HyperliquidPortfolioMarginLegParams params; // the owner's bounds as they stand
        // the account's mode
        bool portfolioMarginSeen; // the leg read its own portfolio margin on (the bootstrap's fingerprint); cleared on the way back
        // the latest switch to portfolio margin sent: HyperCore's block then (the most a block can be when
        // unread); 0 none since the last switch back
        uint64 portfolioMarginEnabledL1;
        uint64 bootL1; // HyperCore's block at the bootstrap short sent while the perp account read no value; 0 none
        // what was sent and HyperCore may not show yet, and the 24-hour growth budget
        InFlightPortfolioMargin inFlight;
        uint64 growLeft; // what is left of the bucket, USD x 1e6
        uint64 growAt; // when it was last taken from; 0: full
        mapping(bytes32 => uint256) lastSent; // a paced action's last block, by its kind and its subject
        bool exited; // the account is in the standard mode: never switched yet, or switched back
        uint8 bootTries; // the bootstrap's shorts sent in the run `bootRun`
        uint64 bootRun; // the run the bootstrap's tries count in
        // moves of money between HyperEVM and HyperCore
        uint64 moveL1; // HyperCore's block at the latest move (the most a block can be: not timed); 0 none
        uint64 toEvmRead; // the spot USDC read at the local exit's last spot USDC send, Core wei
        uint64 toEvmFor; // the stop that read belongs to: the unwind's start then
        uint128 deposited; // the USDC the leg ever sent to HyperCore, 6 decimals
        // the withdrawal not yet judged: its amount (Core wei, 8 decimals; 0 none), HyperCore's block at
        // it, and the leg's HyperEVM USDC net of its counted moves then (`_evmMark`)
        uint64 wdAmount;
        uint64 wdL1;
        int256 wdMark;
        // the unwind's band clock: when its first order went, and the stop it belongs to (`unwindStartedAt`)
        uint40 unwindFrom;
        uint64 unwindFor;
        // HyperCore's block at the latest switch back sent (the most a block can be: not yet timed); 0 none
        uint64 switchL1;
        bytes32 holding; // the section's holding: the asset id of its coin, checked at creation
        // a borrow-lend read of the account answered, for either token: it holds state there, so the
        // read keeps answering; never cleared
        bool reserveSeen;
    }

    /// What the leg sent HyperCore that the precompiles may not show yet, in two halves, each on its own
    /// clock: the growth (orders that raise the spot, the short or the loan, and margin out) and the
    /// reductions. Sizes in each asset's size steps, limits in each asset's price unit, the debit in
    /// USD x 1e6, clocks in HyperCore's blocks.
    struct InFlightPortfolioMargin {
        uint64 spotSteps; // the growth orders' spot size steps
        uint64 perpSteps; // the growth orders' perp size steps
        uint64 spotPx; // the spot growth orders' worst limit
        uint64 perpPx; // the perp growth orders' worst limit
        uint64 cutSpot; // the reductions' spot size steps
        uint64 cutPerp; // the reductions' perp size steps
        uint64 l1At; // HyperCore's block at the latest growth; 0 none
        uint64 cutL1At; // HyperCore's block at the latest reduction (max: not yet timed); 0 none
        uint64 debit; // the money taken out of the account
        uint64 cutSpotPx; // the spot reductions' worst limit: the lowest sale
        uint64 cutPerpPx; // the perp reductions' worst limit: the highest buyback
    }

    function get() internal pure returns (HyperliquidPortfolioMarginLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/*
 * The PORTFOLIO-MARGIN LEG's constants, immutables and shared internals: inherited by the leg (`HyperliquidPortfolioMarginLeg`)
 * and by its modules, which run by DELEGATECALL in the leg's storage. Its state is `HyperliquidPortfolioMarginStore`.
 *
 * The leg is the strategy's Hyperliquid account in portfolio margin: HYPE held and supplied as
 * collateral, a HYPE perp short against it and a USDC loan. It trades only through its own CoreWriter
 * and approves no agent. The HyperEVM facts (USDC, Circle's deposit wallet, the system addresses, the
 * tokens) are constants of this code; a deployment names nothing but this chain's USDC, which must be
 * HyperEVM's.
 */
abstract contract HyperliquidPortfolioMarginLegState is MemberState {
    /// USDC under this, on HyperEVM or HyperCore, neither holds the leg unsettled nor is moved: 1 USDC
    uint256 internal constant RESIDUE_USDC = 1e6;
    // ── pinned on HyperEVM ───────────────────────────────────────────────────────────────────────────
    address internal constant HYPEREVM_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    /// HyperEVM HYPE sent here credits the sender's HyperCore spot; HyperCore HYPE comes back from it.
    address internal constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    /// HyperCore USDC sent here (spot to spot) returns Circle USDC to the sender on HyperEVM.
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint64 internal constant USDC_TOKEN = 0;
    uint64 internal constant HYPE_TOKEN = 150;
    uint32 internal constant SPOT_ASSET_OFFSET = 10_000;
    /// The spot size decimals this code prices in: the spot price then reads in 10^-6 USD.
    uint8 internal constant SPOT_SZ_DECIMALS = 2;

    // ── the owner's bounds: compiled ceilings ────────────────────────────────────────────────────────
    uint16 internal constant MIN_BAND_BP = 10;
    uint16 internal constant MAX_BAND_BP = 1_000;
    uint16 internal constant MAX_REDUCE_BAND_BP = 500;
    uint16 internal constant MAX_FAST_FEE_CAP_BP = 50;
    uint16 internal constant MAX_FEE_BUDGET_BP = 500;
    /// The highest ratio an owner may allow
    uint16 internal constant MAX_RATIO_CEIL_BP = 8_500;
    uint16 internal constant MAX_MISMATCH_BP = 10_000;

    // ── clocks ───────────────────────────────────────────────────────────────────────────────────────
    /// HyperCore blocks an action sent through CoreWriter is counted in flight for: ten times the 26
    /// blocks between an action and HyperCore applying it
    uint64 internal constant SETTLE_L1_BLOCKS = 260;
    /// The growth budget refills its whole over this
    uint256 internal constant GROW_REFILL = 24 hours;
    uint256 internal constant PACING_BLOCKS = 20;
    /// HyperEVM blocks a move between HyperEVM and HyperCore is held unsettled for
    uint64 internal constant SETTLE_BLOCKS = 3;
    /// HyperCore blocks a move between HyperEVM and HyperCore is held unsettled for: about twice the 26
    /// between an action and HyperCore applying it
    uint64 internal constant MOVE_L1_BLOCKS = 50;

    // ── fees ─────────────────────────────────────────────────────────────────────────────────────────
    /// The spot pair's taker fee
    uint256 internal constant SPOT_FEE_BP = 7;
    /// The account's first outgoing transfer pays about 1 USDC on top of its amount; an action that can't
    /// pay it is dropped silently. Its allowance, Core wei (8 decimals): 1.05 USDC
    uint64 internal constant FEE_ALLOWANCE = 105_000_000;
    /// One spot size step (0.01 HYPE) in HYPE's 8 decimals
    uint256 internal constant SPOT_STEP = 1e6;
    uint256 internal constant BP = 10_000;

    /// The hash of the deployment this code was built from: a leg accepts only modules of its own.
    bytes32 public immutable DEPLOYMENT;

    /// The withdrawal of `amount` (Core wei) to the leg on HyperEVM sent at HyperCore's block `l1`:
    /// sent, not known to land.
    event WithdrawalSent(uint64 amount, uint64 l1);
    /// The withdrawal of `amount` (Core wei) showed on HyperEVM within its window: it landed.
    event WithdrawalLanded(uint64 amount);
    /// The withdrawal of `amount` (Core wei) did not show on HyperEVM within its window: HyperCore dropped
    /// it, and nothing of it was sent.
    event WithdrawalDropped(uint64 amount);

    error BadDeployment();
    error BadParams();
    error RatioCap();
    error OutOfDomain();
    error Mismatch();
    error InFlight();
    error TooEarly();

    /// One check of the account: the account as read, what is in flight, and the order checked (none
    /// for a withdrawal).
    struct Check {
        PortfolioMarginRatio.Reading r; // the account as read; a field whose read failed is never used as zero
        bool complete; // every read the ratio and the domain need answered
        bool okPos; // the position read
        bool okUsdc; // USDC's borrow and supply read
        bool okHype; // HYPE's borrow and supply read, and its spot balance
        bool blind; // a reduction with the ratio unknown: a read missing or the account out of the domain
        uint256 rBp; // a reduction's ratio, its largest over what is in flight (0 loan-free)
        bool okMargin; // the perp account's summary read
        uint64 l1; // HyperCore's block, 0 unread
        uint64 liquidity; // the USDC reserve's balance, 8 decimals
        uint64 spotHype; // HYPE on spot (its total, 8 decimals): owned beside the supplied, never collateral here
        // in flight: growth spot steps and limit, growth perp steps and limit, the reductions' spot steps
        // and limit, their perp steps and limit, the debit
        uint64[9] f;
        bool spot;
        bool isBuy;
        uint64 st; // the order's size steps
        uint64 px; // its limit in its asset's price unit
    }

    /// `usdc`: this chain's USDC, which must be HyperEVM's (Circle's deposit wallet and HyperCore's
    /// system address move only it).
    constructor(address usdc) {
        if (usdc != HYPEREVM_USDC) revert BadDeployment();
        DEPLOYMENT = keccak256(abi.encode(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, usdc));
    }

    // ── shared internals ─────────────────────────────────────────────────────────────────────────────

    /// No position open: no position on the perp, read (one that can't be read is not flat; the leg's
    /// CoreWriter trades no other perp, so the section's perp is its whole perp account), no loan of USDC
    /// nor of the spot token, and nothing in flight (as `inFlight()` reads it). A loan reads as none only
    /// from a read that answers zero, or, while the account is in the standard mode (`exited`), from a
    /// read that fails: the venue answers nothing for a token the account holds no state in, and no loan
    /// exists outside portfolio margin. In portfolio margin a read that fails is not flat. Four reads, so
    /// that it fits a fixed gas with each at its cap.
    function _flatNow() internal view returns (bool) {
        return _flatAt(HyperCore.tryL1BlockNumber());
    }

    /// `_flatNow` with HyperCore's block read already (`now_`, 0 unread).
    function _flatAt(uint64 now_) internal view returns (bool) {
        return _flatAt(now_, false);
    }

    /// `_flatAt`, and with `emptied` nothing left supplied either: once any borrow-lend read of the account
    /// answered (`reserveSeen`), both reads answer with at most `RESIDUE_USDC` of USDC and no HYPE supplied,
    /// which a switch back to the standard mode that HyperCore applied shows (it moves both to spot) and one
    /// it dropped does not. The same reads as `_flatAt`, so the gas is unchanged.
    function _flatAt(uint64 now_, bool emptied) internal view returns (bool) {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        (bool ok, HyperCore.Position memory pos) = HyperCore.tryPosition(address(this), s.section.perp);
        if (!ok || pos.szi != 0) return false;
        uint64 residue = emptied ? uint64(RESIDUE_USDC * 100) : type(uint64).max;
        uint64 none = emptied ? 0 : type(uint64).max;
        if (_owes(USDC_TOKEN, s, residue) || _owes(s.section.spotToken, s, none)) return false;
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f = s.inFlight;
        (bool grow, bool cut,) = _liveNow(f, now_);
        return ((f.spotSteps | f.perpSteps | f.debit) == 0 || !grow) && ((f.cutSpot | f.cutPerp) == 0 || !cut);
    }

    /// The record as the next action would see it, read-only, at HyperCore's block `now_` (0 unread):
    /// whether each half is still in flight (not past `SETTLE_L1_BLOCKS`), a reduction not yet timed read
    /// as timed now (`cutAt`, the reductions' block so read).
    function _liveNow(HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f, uint64 now_)
        internal
        view
        returns (bool grow, bool cut, uint64 cutAt)
    {
        cutAt = f.cutL1At == type(uint64).max && now_ != 0 ? now_ : f.cutL1At;
        return (!_expired(f.l1At, now_), !_expired(cutAt, now_), cutAt);
    }

    /// Whether the account may owe `token`: a read that answers a borrow, or a read that fails outside the
    /// standard mode.
    function _borrowed(uint64 token, bool standard) internal view returns (bool) {
        (bool ok, uint64 borrow,) = HyperCorePortfolioMargin.tryBorrowLend(address(this), token);
        return ok ? borrow != 0 : !standard;
    }

    /// `_borrowed`, or more than `maxSupply` of `token` supplied; a read that fails counts as owing also once
    /// the account's reserve state was seen (`reserveSeen`) when a supply limit applies.
    function _owes(uint64 token, HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 maxSupply) internal view returns (bool) {
        (bool ok, uint64 borrow, uint64 supply) = HyperCorePortfolioMargin.tryBorrowLend(address(this), token);
        if (!ok) return !s.exited || (maxSupply != type(uint64).max && s.reserveSeen);
        return borrow != 0 || supply > maxSupply;
    }

    /// Whether a half last added to at HyperCore's block `l1At` is past `SETTLE_L1_BLOCKS` at `now_`.
    function _expired(uint64 l1At, uint64 now_) internal pure returns (bool) {
        return l1At != 0 && now_ >= l1At && now_ - l1At >= SETTLE_L1_BLOCKS;
    }

    /// Pacing: an action sent in the last 20 blocks is not sent again. Marks it sent when due.
    function _due(uint8 kind, uint64 a) internal returns (bool) {
        mapping(bytes32 => uint256) storage sent = HyperliquidPortfolioMarginStore.get().lastSent;
        bytes32 k = keccak256(abi.encode(kind, a));
        uint256 last = sent[k];
        if (last != 0 && block.number < last + PACING_BLOCKS) return false;
        sent[k] = block.number;
        return true;
    }

    // ── the account's reading ────────────────────────────────────────────────────────────────────────
    // The route checks each order on it, the margin module each withdrawal.

    /// The account and what is in flight, every read capped in gas; the record's expired halves cleared.
    /// The spot price reads at 10^-6 USD: the section's spot size decimals are 2, checked at creation.
    function _readAccount(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s) internal returns (Check memory c) {
        HyperliquidPortfolioMarginSection storage a = s.section;
        c.l1 = HyperCore.tryL1BlockNumber();
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f = _liveInFlight(s, c.l1);
        c.f = [f.spotSteps, f.spotPx, f.perpSteps, f.perpPx, f.cutSpot, f.cutSpotPx, f.cutPerp, f.cutPerpPx, f.debit];
        PortfolioMarginRatio.Reading memory r = c.r;
        HyperCore.Position memory pos;
        (c.okPos, pos) = HyperCore.tryPosition(address(this), a.perp);
        r.szi = pos.szi;
        r.mark = HyperCore.tryPx(HyperCore.PX_MARK, a.perp);
        r.oracle = HyperCore.tryPx(HyperCore.PX_ORACLE, a.perp);
        (, r.maxLeverage) = HyperCore.tryPerpInfo(a.perp);
        r.perpSzDecimals = a.perpSzDecimals;
        (bool okS, uint64 spotPx) = HyperCorePortfolioMargin.trySpotPx(a.spotPair);
        r.spotPx = spotPx;
        HyperCore.MarginSummary memory m;
        (c.okMargin, m) = HyperCore.marginSummary(0, address(this));
        r.accountValue = m.accountValue;
        bool okU;
        bool okH;
        bool okR;
        bool okL;
        (okU, r.borrowUsdc, r.supplyUsdc) = HyperCorePortfolioMargin.tryBorrowLend(address(this), USDC_TOKEN);
        c.okUsdc = okU;
        (okH, r.borrowHype, r.supplyHype) = HyperCorePortfolioMargin.tryBorrowLend(address(this), a.spotToken);
        if ((okU || okH) && !s.reserveSeen) s.reserveSeen = true;
        (okR, r.ltvX1e4,) = HyperCorePortfolioMargin.tryReserveBalance(a.spotToken);
        (okL,, c.liquidity) = HyperCorePortfolioMargin.tryReserveBalance(USDC_TOKEN);
        bool okSH;
        (okSH, c.spotHype,) = HyperCore.trySpotBalance(address(this), a.spotToken);
        c.okHype = okH && okSH;
        c.complete = c.okPos && !pos.isIsolated && r.mark != 0 && r.oracle != 0 && r.maxLeverage != 0 && okS
            && spotPx != 0 && c.okMargin && okU && okH && okSH && okR && okL && c.l1 != 0;
    }

    /// The account at outcome `v` and its case (`PortfolioMarginRatio.caseOf`, nothing more able to borrow: the
    /// outcome is the state), `OutOfDomain` also when the outcome can't be represented or its short is
    /// past the owner's short notional at the higher of the mark and the oracle, where the first
    /// maintenance tier is the leg's assumption.
    function _domainAt(Check memory c, uint256 v, HyperliquidPortfolioMarginLegParams memory p)
        internal
        pure
        returns (PortfolioMarginRatio.Reading memory x, PortfolioMarginRatio.Case k)
    {
        bool ok;
        (x, ok) = _at(c, v);
        uint256 hi = x.mark > x.oracle ? x.mark : x.oracle;
        if (!ok || uint256(-int256(x.szi)) * hi > p.maxShortNtl) return (x, PortfolioMarginRatio.Case.OutOfDomain);
        k = PortfolioMarginRatio.caseOf(x, false);
    }

    /// The account at outcome `v`: bit 0 the spot growth in flight filled, bit 1 the perp growth, bit 2
    /// the spot reductions, bit 3 the perp reductions, bit 4 the order; each filled in full at its worst
    /// limit with its fee, or not at all. The debit in flight is always counted. Every change of cash goes
    /// to the USDC supplied, past zero to the loan; a sale past the HYPE supplied is HYPE borrowed; a
    /// reduce-only buyback never turns the short into a long. `ok` false when a value leaves its field.
    function _at(Check memory c, uint256 v) internal pure returns (PortfolioMarginRatio.Reading memory x, bool ok) {
        PortfolioMarginRatio.Reading memory r = c.r;
        int256 hype = int256(uint256(r.supplyHype)) - int256(uint256(r.borrowHype));
        int256 net = int256(uint256(r.supplyUsdc)) - int256(uint256(r.borrowUsdc)) - int256(uint256(c.f[8])) * 100;
        int256 szi = r.szi;
        for (uint256 i; i < 5; ++i) {
            if (v & (1 << i) == 0) continue;
            // the record's halves: spot purchases, short sales, spot sales, buybacks
            (bool spot, bool buy, uint64 st, uint64 px) =
                i == 4 ? (c.spot, c.isBuy, c.st, c.px) : (i % 2 == 0, i % 3 == 0, c.f[2 * i], c.f[2 * i + 1]);
            if (spot) {
                // 0.01 HYPE x 10^-6 USD: 10^-8 USD
                uint256 value = uint256(st) * px;
                if (buy) {
                    hype += int256(uint256(st) * SPOT_STEP);
                    net -= int256((value * (BP + SPOT_FEE_BP) + BP - 1) / BP);
                } else {
                    hype -= int256(uint256(st) * SPOT_STEP);
                    net += int256(value * (BP - SPOT_FEE_BP) / BP);
                }
            } else {
                szi += buy ? int256(uint256(st)) : -int256(uint256(st));
                net -= int256(RouteMath.worstFill(st, r.mark, px)) * 100;
            }
        }
        if (szi > 0) szi = 0;
        x = PortfolioMarginRatio.Reading(
            0, 0, 0, 0, r.accountValue, 0, r.mark, r.oracle, r.spotPx, r.ltvX1e4, r.maxLeverage, r.perpSzDecimals
        );
        uint256 h = uint256(hype < 0 ? -hype : hype);
        uint256 n = uint256(net < 0 ? -net : net);
        if (h > type(uint64).max || n > type(uint64).max || szi < type(int64).min) return (x, false);
        if (hype < 0) x.borrowHype = uint64(h);
        else x.supplyHype = uint64(h);
        if (net < 0) x.borrowUsdc = uint64(n);
        else x.supplyUsdc = uint64(n);
        x.szi = int64(szi);
        return (x, true);
    }

    /// Loan-free outcome `x` at the instant a loan begins there: the cash at the smaller of its own and
    /// zero, less one unit, carried as a loan of at least one unit (8 decimals). An amount past its field
    /// reads as the largest loan, which the form refuses.
    function _loanStart(PortfolioMarginRatio.Reading memory x) internal pure returns (PortfolioMarginRatio.Reading memory) {
        int256 av8 = int256(x.accountValue) * 100;
        int256 t = av8 + int256(uint256(x.supplyUsdc)) - int256(uint256(x.borrowUsdc));
        if (t > 0) t = 0;
        int256 net = t - 1 - av8;
        uint256 loan = net < -1 ? uint256(-net) : 1;
        uint256 cash = uint256(int256(loan) + net);
        if (loan > type(uint64).max || cash > type(uint64).max) (loan, cash) = (type(uint64).max, 0);
        (x.borrowUsdc, x.supplyUsdc) = (uint64(loan), uint64(cash));
        return x;
    }

    /// The legs' gap and its bound at `x`, in 10^-8 HYPE: `|long - short|` against `maxMismatchBp` of
    /// the short plus `a8`, one largest order. The long is the HYPE supplied and `spotHype`, the HYPE on
    /// spot as read (both are owned, and a purchase moves spot's into the supplied without changing their
    /// sum); HYPE borrowed counts below zero.
    function _mismatch(PortfolioMarginRatio.Reading memory x, uint64 spotHype, uint64 a8, uint16 bp)
        internal
        pure
        returns (uint256 mis, uint256 bound)
    {
        uint256 short8 = uint256(-int256(x.szi)) * 10 ** (8 - x.perpSzDecimals);
        int256 gap = int256(uint256(x.supplyHype)) + int256(uint256(spotHype)) - int256(uint256(x.borrowHype))
            - int256(short8);
        mis = uint256(gap < 0 ? -gap : gap);
        bound = short8 * bp / BP + a8;
    }

    /// One largest order, in 10^-8 HYPE.
    function _allowance(HyperliquidPortfolioMarginSection memory a) internal pure returns (uint64) {
        return uint64(uint256(a.maxOrderSz) * 10 ** (8 - a.perpSzDecimals));
    }

    /// The record as an action at HyperCore's block `now_` sees it, each expired half cleared; `now_` 0
    /// (unreadable) clears nothing. A reduction sent while the clock was unreadable is timed here.
    function _liveInFlight(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 now_) internal returns (HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f) {
        f = s.inFlight;
        if (now_ != 0 && f.cutL1At == type(uint64).max) f.cutL1At = now_;
        if (_expired(f.l1At, now_)) {
            (f.spotSteps, f.perpSteps, f.spotPx, f.perpPx, f.debit, f.l1At) = (0, 0, 0, 0, 0, 0);
        }
        if (_expired(f.cutL1At, now_)) (f.cutSpot, f.cutPerp, f.cutSpotPx, f.cutPerpPx, f.cutL1At) = (0, 0, 0, 0, 0);
    }

    /// A reduction sent at HyperCore's block `now_` (0: unreadable, timed by the next action that reads
    /// the clock): `st` steps at the limit `px`, the worst limit kept (the lowest sale, the highest buyback).
    function _addCut(HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f, bool spot, uint64 st, uint64 px, uint64 now_) internal {
        if (spot) {
            f.cutSpotPx = f.cutSpot == 0 || px < f.cutSpotPx ? px : f.cutSpotPx;
            f.cutSpot += st;
        } else {
            f.cutPerpPx = f.cutPerp == 0 || px > f.cutPerpPx ? px : f.cutPerpPx;
            f.cutPerp += st;
        }
        f.cutL1At = now_ == 0 ? type(uint64).max : now_;
    }

    // ── moves of money between HyperEVM and HyperCore ────────────────────────────────────────────────

    /// A move of money between HyperEVM and HyperCore went: its HyperEVM block, and HyperCore's (`l1`;
    /// unread, the most a block can be, so it never settles until a later move is timed).
    function _moved(uint64 l1) internal {
        TransferStore.get().lastMoveBlock = uint64(block.number);
        HyperliquidPortfolioMarginStore.get().moveL1 = l1 == 0 ? type(uint64).max : l1;
    }

    /// A move recorded with HyperCore's clock unreadable, and a reduction sent so, timed at the clock's
    /// first read since: each went before that read, so HyperCore's settling counted from it ends no
    /// sooner than its own. Nothing while the clock still can't be read.
    function _timeUntimedMove() internal {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        bool move = s.moveL1 == type(uint64).max;
        bool cut = s.inFlight.cutL1At == type(uint64).max;
        if (!move && !cut) return;
        uint64 l1 = HyperCore.tryL1BlockNumber();
        if (l1 == 0) return;
        if (move) s.moveL1 = l1;
        if (cut) s.inFlight.cutL1At = l1;
    }

    /// No move of money between HyperEVM and HyperCore outstanding at HyperCore's block `now_` (0
    /// unread): none in the last `SETTLE_BLOCKS` HyperEVM blocks nor the last `MOVE_L1_BLOCKS` of
    /// HyperCore's. A move recorded with HyperCore's clock unreadable is outstanding until a later move is
    /// timed, and so is any while the clock can't be read now.
    function _movesSettledAt(uint64 now_) internal view returns (bool) {
        uint64 moved = TransferStore.get().lastMoveBlock;
        if (moved != 0 && block.number < uint256(moved) + SETTLE_BLOCKS) return false;
        uint64 sentAt = HyperliquidPortfolioMarginStore.get().moveL1;
        // in 256 bits: an untimed move never passes
        return sentAt == 0 || (now_ != 0 && uint256(now_) >= uint256(sentAt) + MOVE_L1_BLOCKS);
    }

    /// The leg's HyperEVM USDC net of its counted moves (6 decimals): its balance, plus what it sent its
    /// members and HyperCore, less what its members' mints brought it net of Circle's fee. Only a credit
    /// from outside those moves raises it: a withdrawal from HyperCore landing, or anyone's USDC.
    function _evmMark() internal view returns (int256 m) {
        TransferStore.TransferLayout storage y = TransferStore.get();
        m = int256(_usdcHeld()) + int256(uint256(HyperliquidPortfolioMarginStore.get().deposited));
        for (uint256 k; k < MAX_MEMBERS - 1; ++k) {
            m += int256(y.sentTo[k]) + int256(y.feesFrom[k]) - int256(y.receivedFrom[k]);
        }
    }

    /// The withdrawal not yet judged, once HyperCore's clock (`now_`) has run `SETTLE_L1_BLOCKS` past it:
    /// landed when the leg's HyperEVM USDC, net of its counted moves, rose by its amount since
    /// (`WithdrawalLanded`), else dropped (`WithdrawalDropped`), never counted as sent; then forgotten.
    /// A stranger's USDC arriving in the window can make a dropped one read as landed: that USDC is then
    /// the owner's, in its place.
    function _judgeWithdrawal(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 now_) internal {
        uint64 amount = s.wdAmount;
        if (amount == 0 || !_expired(s.wdL1, now_)) return;
        if (_evmMark() >= s.wdMark + int256(uint256(amount / 100))) emit WithdrawalLanded(amount);
        else emit WithdrawalDropped(amount);
        (s.wdAmount, s.wdL1, s.wdMark) = (0, 0, 0);
    }

    /// The withdrawal of `usdc1e8` (Core wei) from spot to the leg on HyperEVM (CoreWriter 13 to the USDC
    /// system address), sent at HyperCore's block `l1` (read): its debit, with the first transfer fee's
    /// allowance, held in flight; the withdrawal kept to be judged (`_judgeWithdrawal`); a move timed at
    /// `l1`.
    function _sendWithdrawal(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 usdc1e8, uint64 l1) internal {
        HyperCore.sendAsset(USDC_SYSTEM, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, USDC_TOKEN, usdc1e8);
        (s.inFlight.debit, s.inFlight.l1At) = (uint64((uint256(usdc1e8) + FEE_ALLOWANCE + 99) / 100), l1);
        (s.wdAmount, s.wdL1, s.wdMark) = (usdc1e8, l1, _evmMark());
        _moved(l1);
        emit WithdrawalSent(usdc1e8, l1);
    }

    /// What a spot USDC send of the read `usdc` (Core wei) sends to the owner. The account's first
    /// outgoing transfer pays about 1 USDC on top, and one that can't is dropped silently: a read that has
    /// not fallen since the last send in this stop means it may have been, so this one leaves that fee's
    /// allowance on spot (what it keeps back goes whole later); a read under that allowance unchanged
    /// since its own send sends nothing. The caller records the read when it sends.
    function _spotUsdcSend(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 usdc) internal view returns (uint64) {
        uint64 last = s.toEvmRead;
        if (last == 0 || s.toEvmFor != ControlStore.get().unwindStartedAt) return usdc;
        uint64 floor = FEE_ALLOWANCE + uint64(DUST_USDC) * 100;
        if (usdc == last && usdc < floor) return 0;
        if (usdc >= last && usdc >= floor) return usdc - FEE_ALLOWANCE;
        return usdc;
    }

    /// Spot USDC read at `usdc`, under the last send's read: that send landed, and its read is evidence
    /// for nothing later.
    function _forgetLanded(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint64 usdc) internal {
        if (usdc < s.toEvmRead) s.toEvmRead = 0;
    }
}
