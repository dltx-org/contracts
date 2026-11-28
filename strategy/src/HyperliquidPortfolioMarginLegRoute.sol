// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHyperliquidPortfolioMarginLegRoute} from "./interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "./lib/HyperCorePortfolioMargin.sol";
import {PortfolioMarginRatio} from "./lib/PortfolioMarginRatio.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {ControlStore, MemberState} from "./MemberState.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "./HyperliquidPortfolioMarginLegState.sol";
import {MemberTypes, HyperliquidPortfolioMarginLegParams, HyperliquidPortfolioMarginSection, Profiles, Settings} from "./Types.sol";

/*
 * The portfolio-margin leg's ROUTE MODULE, run by DELEGATECALL in a leg's storage: the execution key's
 * orders, the switch to portfolio margin, the checks of the profile's section and of the owner's
 * parameters at the leg's creation, the owner's later changes of those parameters, and what is in flight.
 *
 * `order` is every bound on what the execution key can trade, so that a stolen key cannot push the
 * account toward its liquidation. IOC only, on the strategy's HYPE perp and its HYPE spot pair only, in
 * whole size steps, at most the section's largest order. Each order is GROWTH (a spot purchase, a short
 * sale: it raises the spot, the short or the loan) or a REDUCTION (a spot sale, a reduce-only buyback);
 * nothing else is an order of this leg.
 *
 * Growth is checked on the account after it, with every order in flight and the order itself at their
 * worst outcomes: each of them, independently, filled in full at its worst limit or not at all (a partial
 * fill lies between, where none of the checks is worse than at the ends). At every such outcome the
 * account must be loan-free, or inside the ratio's domain at or under the owner's ratio cap; the short
 * within the owner's short notional; any new loan within what the USDC reserve holds; and, with the
 * order filled, the two legs no further apart than the mismatch bound. Every read is capped in gas, and
 * one that fails refuses growth, never reads as zero. Growth also waits out a gap between the mark and
 * the oracle, is never under Hyperliquid's $10, and comes out of a 24-hour budget of one short notional.
 * Until the leg has seen portfolio margin on, the bootstrap's least short is the only growth.
 *
 * A reduction is protective. Inside the domain, with the account's ratio taken at its worst over what
 * is in flight: a buyback only when its cost lowers the ratio (`PortfolioMarginRatio.buybackSafe`), a spot sale only
 * when its limit lowers it (`PortfolioMarginRatio.spotSaleSafe`) and never past the HYPE supplied; at every outcome
 * of what is in flight, the order's fill leaves the legs no further apart than the larger of the bound
 * and their gap before. With a read missing or the account outside the domain, no rule can say how a
 * reduction moves the ratio: a buyback alone passes, at its own compiled band `BLIND_BAND_BP` (with the
 * fee, 2.5 %), the buybacks unconfirmed so far and it at most one largest order, and, where the position
 * and the HYPE supplied read, the same mismatch rule.
 *
 * A loan-free outcome is also judged at the instant a loan would begin there (a price move that takes
 * the cash below zero): the form, with the cash at or under zero and a loan of one unit, at or under the
 * ratio cap. So a short with too little collateral to carry it is refused while it is still loan-free.
 */
contract HyperliquidPortfolioMarginLegRoute is HyperliquidPortfolioMarginLegState, IHyperliquidPortfolioMarginLegRoute {
    /// The perp's taker fee a fill is costed at: Hyperliquid's 4.5 bp, rounded up (`RouteMath.FEE_BP`)
    uint256 internal constant PERP_FEE_BP = 5;
    /// The band a buyback is priced at while the account's ratio can't be read: with the fee, 2.5 %
    uint16 internal constant BLIND_BAND_BP = 245;
    /// Growth waits while the mark and the oracle are more than this apart, of the mark
    uint256 internal constant MARK_SLACK_BP = 20;
    /// Hyperliquid's $10 order minimum, USD x 1e6
    uint256 internal constant MIN_ORDER_USD = 10e6;
    /// The bootstrap's shorts in one run of the leg
    uint8 internal constant BOOT_TRIES = 3;
    /// The largest `maxOrderSz` a profile may list, in the perp's size units: its product with the size
    /// step to 10^-8 (at most 10^8) stays inside a uint64
    uint64 internal constant MAX_ORDER_SZ_CAP = 1e11;
    /// The pacing kind of the switch
    uint8 internal constant K_ENABLE = 1;

    /// The route's order as sent: its client id, its asset (the perp, or the spot pair's asset id), side,
    /// size (1e-8 HYPE), limit (1e8) and reduce-only flag.
    event RouteOrder(uint128 indexed cloid, uint32 asset, bool isBuy, uint64 sz, uint64 limit, bool reduceOnly);
    /// The switch to portfolio margin sent, at HyperCore's block `l1` (0: unread): sent, not known to apply.
    event PortfolioMarginSent(uint64 l1);
    /// The leg read its own portfolio margin on, at HyperCore's block `l1`: growth may go.
    event PortfolioMarginSeen(uint64 l1);
    /// The owner's setting `key` (`Settings`) changed to `value`.
    event SettingApplied(uint8 key, bytes32 value);

    error NotGrowth();
    error OrderTooLarge();
    error GrowthBudget();
    error PortfolioMarginNotSeen();
    error BelowMinimum();
    error BandGap();
    error NotProtective();

    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) HyperliquidPortfolioMarginLegState(usdc) {}

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// One CoreWriter order: an IOC on the HYPE perp (`spot` false) or the HYPE spot pair (`spot` true)
    /// under the client id `cloid`, of `sz` HYPE (1e-8, whole size steps), checked as the module's header
    /// says, and added to what is in flight.
    function order(bool spot, bool isBuy, uint64 sz, bool reduceOnly, uint128 cloid)
        external
        delegated
        onlyExecution
        nonReentrant
        counted
    {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        Check memory c = _readAccount(s);
        // the fingerprint: a position read after the bootstrap's short, sent while the perp account read
        // no value, exists only in portfolio margin
        if (!s.portfolioMarginSeen && s.bootL1 != 0 && c.okPos && c.r.szi != 0) {
            (s.portfolioMarginSeen, s.exited) = (true, false);
            emit PortfolioMarginSeen(c.l1);
        }
        uint64 limit = _route(s, c, spot, isBuy, sz, reduceOnly);
        uint32 asset = spot ? SPOT_ASSET_OFFSET + s.section.spotPair : s.section.perp;
        HyperCore.orderIoc(asset, isBuy, limit, sz, reduceOnly, cloid);
        emit RouteOrder(cloid, asset, isBuy, sz, limit, reduceOnly);
    }

    /// The switch to portfolio margin (CoreWriter 16, mode 3, for this account): by anyone, while a run
    /// is recorded and the leg is neither unwinding nor revoked (else `NotAllowed`), paced 20 blocks
    /// (`TooEarly`). Hyperliquid refuses it under its own threshold without a trace; nothing here reads
    /// whether it applied, so the account still reads as standard until the bootstrap's fingerprint.
    function enablePortfolioMargin() external delegated nonReentrant {
        ControlStore.ControlLayout storage k = ControlStore.get();
        if (k.runEpoch == 0 || k.revoked || k.unwinding) revert NotAllowed();
        if (!_due(K_ENABLE, 0)) revert TooEarly();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        uint64 l1 = HyperCore.tryL1BlockNumber();
        s.portfolioMarginEnabledL1 = l1 == 0 ? type(uint64).max : l1;
        HyperCorePortfolioMargin.setAbstraction(HyperCorePortfolioMargin.PORTFOLIO_MARGIN);
        emit PortfolioMarginSent(l1);
    }

    /// What is in flight as the next action would see it, each half zero once HyperCore's clock has run
    /// `SETTLE_L1_BLOCKS` past its latest action (a reduction not yet timed reads as timed now).
    function inFlight() external view delegated returns (HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory f) {
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage g = HyperliquidPortfolioMarginStore.get().inFlight;
        (bool grow, bool cut, uint64 cutAt) = _liveNow(g, HyperCore.tryL1BlockNumber());
        f = g;
        f.cutL1At = cutAt;
        if (!grow) (f.spotSteps, f.perpSteps, f.spotPx, f.perpPx, f.debit, f.l1At) = (0, 0, 0, 0, 0, 0);
        if (!cut) (f.cutSpot, f.cutPerp, f.cutSpotPx, f.cutPerpPx, f.cutL1At) = (0, 0, 0, 0, 0);
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    /// The leg itself only, from its owner module (else `NotAllowed`): setting `key` (`Settings.PORTFOLIO_MARGIN_*`,
    /// 30 to 37) to `value`, the leg's other bounds as they stand, within the bounds of the creation
    /// (`_checkBounds`: so keeping the bands within the order bound may need one setting changed before
    /// another). A value out of its field, or bounds out of range, `BadParams`; another key `Unsupported`.
    /// Every check reads the value set here from the next call on.
    function applySetting(uint8 key, bytes32 value) external delegated nonReentrant onlySelf {
        if (key < Settings.PORTFOLIO_MARGIN_ORDER_BOUND || key > Settings.PORTFOLIO_MARGIN_MAX_MISMATCH) revert Unsupported();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        HyperliquidPortfolioMarginLegParams memory p = s.params;
        uint256 w = uint256(value);
        if (w > (key == Settings.PORTFOLIO_MARGIN_MAX_SHORT_NTL ? type(uint64).max : type(uint16).max)) revert BadParams();
        uint16 v = uint16(w);
        if (key == Settings.PORTFOLIO_MARGIN_ORDER_BOUND) p.orderBoundBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_REDUCE_BOUND) p.reduceBoundBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_GROW_BOUND) p.growBoundBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_FAST_FEE_CAP) p.fastFeeCapBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_FEE_BUDGET) p.feeBudgetBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_MAX_RATIO) p.maxRatioBp = v;
        else if (key == Settings.PORTFOLIO_MARGIN_MAX_SHORT_NTL) p.maxShortNtl = uint64(w);
        else p.maxMismatchBp = v;
        _checkBounds(p, s.section.maxShortNtlCeil);
        s.params = p;
        emit SettingApplied(key, value);
    }

    // ── checks at the leg's creation ─────────────────────────────────────────────────────────────────

    /// The leg's own DELEGATECALL, at its creation: the section HyperCore confirms (`_checkSection`, else
    /// `BadProfile`), and `HyperliquidPortfolioMarginLegParams`, exactly eight words within `_checkBounds` (else `BadParams`).
    function checkCreation(HyperliquidPortfolioMarginSection calldata a, bytes32 holding, bytes32 underlying, bytes calldata params)
        external
        view
        delegated
    {
        _checkSection(a, holding, underlying);
        if (params.length != 256) revert BadParams();
        _checkBounds(abi.decode(params, (HyperliquidPortfolioMarginLegParams)), a.maxShortNtlCeil);
    }

    /// The leg's section of a profile, checked on HyperCore: a DEX 0 perp whose coin and size decimals
    /// are the section's, that coin the profile's `underlying`, and the section's `holding` the asset id
    /// derived from it, never chosen; a spot pair of HYPE (token 150) against USDC (token 0), HYPE's name
    /// that same coin and its size decimals the section's, which must be 2 (the spot price then reads in
    /// 10^-6 USD); a largest order above zero and at most `MAX_ORDER_SZ_CAP` (so its size in 10^-8
    /// units fits a uint64); a short-notional ceiling above zero. A read that fails, answers nothing or
    /// runs out of its capped gas refuses the profile.
    function _checkSection(HyperliquidPortfolioMarginSection calldata a, bytes32 holding, bytes32 underlying) internal view {
        if (
            a.perp >= SPOT_ASSET_OFFSET || a.perpCoin == bytes32(0) || a.spotPair > type(uint32).max - SPOT_ASSET_OFFSET
                || a.spotToken != HYPE_TOKEN || a.spotSzDecimals != SPOT_SZ_DECIMALS || a.maxOrderSz == 0
                || a.maxOrderSz > MAX_ORDER_SZ_CAP || a.maxShortNtlCeil == 0 || underlying != a.perpCoin
                || holding != Profiles.assetOf(a.perpCoin)
        ) revert BadProfile();
        bytes memory out = _read(HyperCore.PX_PERP_ASSET_INFO, abi.encode(a.perp));
        HyperCore.PerpAssetInfo memory perp = abi.decode(out, (HyperCore.PerpAssetInfo));
        (bytes32 coin, bool fits) = Profiles.word(perp.coin);
        if (!fits || coin != a.perpCoin || perp.szDecimals != a.perpSzDecimals) revert BadProfile();
        out = _read(HyperCorePortfolioMargin.PX_SPOT_INFO, abi.encode(a.spotPair));
        HyperCorePortfolioMargin.SpotInfo memory pair = abi.decode(out, (HyperCorePortfolioMargin.SpotInfo));
        if (pair.tokens[0] != a.spotToken || pair.tokens[1] != USDC_TOKEN) revert BadProfile();
        out = _read(HyperCorePortfolioMargin.PX_TOKEN_INFO, abi.encode(a.spotToken));
        HyperCorePortfolioMargin.TokenInfo memory token = abi.decode(out, (HyperCorePortfolioMargin.TokenInfo));
        (coin, fits) = Profiles.word(token.name);
        if (!fits || coin != a.perpCoin || token.szDecimals != a.spotSzDecimals) revert BadProfile();
    }

    /// A creation read of `precompile`, at the capped gas; one that fails or answers nothing is
    /// `BadProfile`.
    function _read(address precompile, bytes memory input) internal view returns (bytes memory out) {
        bool ok;
        (ok, out) = precompile.staticcall{gas: HyperCore.READ_GAS}(input);
        if (!ok || out.length == 0) revert BadProfile();
    }

    /// The owner's bounds, the one check of the creation and of every change: the order bound from 10 bp
    /// to 10 %; the growth band from 10 bp to the order bound; the reduce band from 10 bp to the order
    /// bound and to 5 %; the fast fee to 50 bp; the fee budget above 0 to 5 %; the ratio cap above 0 to
    /// 85 %; the mismatch to 100 %; the short notional above 0 to the section's ceiling `ceil`. Else
    /// `BadParams`.
    function _checkBounds(HyperliquidPortfolioMarginLegParams memory p, uint64 ceil) internal pure {
        if (
            p.orderBoundBp < MIN_BAND_BP || p.orderBoundBp > MAX_BAND_BP || p.growBoundBp < MIN_BAND_BP
                || p.growBoundBp > p.orderBoundBp || p.reduceBoundBp < MIN_BAND_BP || p.reduceBoundBp > p.orderBoundBp
                || p.reduceBoundBp > MAX_REDUCE_BAND_BP || p.fastFeeCapBp > MAX_FAST_FEE_CAP_BP || p.feeBudgetBp == 0
                || p.feeBudgetBp > MAX_FEE_BUDGET_BP || p.maxRatioBp == 0 || p.maxRatioBp > MAX_RATIO_CEIL_BP
                || p.maxMismatchBp > MAX_MISMATCH_BP || p.maxShortNtl == 0 || p.maxShortNtl > ceil
        ) revert BadParams();
    }

    // ── the order's checks ───────────────────────────────────────────────────────────────────────────

    /// The order's checks, its limit to send, and its place in what is in flight.
    function _route(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Check memory c, bool spot, bool isBuy, uint64 sz, bool reduceOnly)
        internal
        returns (uint64 limit)
    {
        HyperliquidPortfolioMarginLegParams memory p = s.params;
        HyperliquidPortfolioMarginSection memory a = s.section;
        // whole size steps of the asset (HyperCore drops any other silently), something to send, at most
        // the section's largest order (in the perp's size units)
        uint64 st = RouteMath.steps(sz, spot ? SPOT_SZ_DECIMALS : a.perpSzDecimals);
        if (st == 0) revert RouteMath.BadSize();
        if (uint256(sz) > _allowance(a)) revert OrderTooLarge();
        PortfolioMarginRatio.Reading memory r = c.r;
        if (r.mark == 0 || r.oracle == 0) {
            revert HyperCore.PrecompileFailed(r.mark == 0 ? HyperCore.PX_MARK : HyperCore.PX_ORACLE);
        }
        // a spot purchase and a short sale grow; a spot sale and a reduce-only buyback reduce
        bool growth = spot ? isBuy : !isBuy;
        if (spot ? reduceOnly : reduceOnly == growth) revert NotGrowth();
        if (spot && r.spotPx == 0) revert HyperCore.PrecompileFailed(HyperCorePortfolioMargin.PX_SPOT_PX);
        uint16 band = growth ? p.growBoundBp : p.reduceBoundBp;
        if (!growth) {
            // a reduction knows first whether the account's ratio can be read; a buyback without it is
            // priced at its own compiled band
            bool inDomain;
            (inDomain, c.rBp) = _worstNow(c, p);
            c.blind = !inDomain;
            if (c.blind && band > BLIND_BAND_BP) band = BLIND_BAND_BP;
        }
        if (!spot) {
            limit = RouteMath.limitFor(r.oracle, r.mark, band, isBuy, a.perpSzDecimals);
            c.px = RouteMath.pxOf(limit, a.perpSzDecimals, isBuy);
        } else {
            // a purchase from the lower of the spot price and the perp's oracle; a sale from the higher of
            // the spot price and the index's lower bound (the oracle less the conversion band), so a spot
            // read far under the index sells nothing at its price
            uint256 oracle6 = uint256(r.oracle) * 10 ** a.perpSzDecimals;
            uint256 ref = r.spotPx;
            if (isBuy && oracle6 < ref) ref = oracle6;
            uint256 low = oracle6 * (BP - PortfolioMarginRatio.CONV_BAND_BP) / BP;
            if (!isBuy && low > ref) ref = low;
            limit = HyperCore.boundedPx(ref * 100, band, isBuy, 8 - SPOT_SZ_DECIMALS);
            c.px = uint64(isBuy ? (uint256(limit) + 99) / 100 : limit / 100);
        }
        (c.spot, c.isBuy, c.st) = (spot, isBuy, st);
        if (growth) {
            // the notional at the limit, USD x 1e6
            uint256 n = spot ? uint256(st) * c.px / 100 : uint256(st) * c.px;
            if (n < MIN_ORDER_USD) revert BelowMinimum();
            if ((r.mark > r.oracle ? r.mark - r.oracle : r.oracle - r.mark) * BP > MARK_SLACK_BP * r.mark) {
                revert BandGap();
            }
            if (s.portfolioMarginSeen) _checkGrowth(c, p, a);
            else _checkBootstrap(s, c, p, spot, n);
            _spend(s, n, p.maxShortNtl);
            _addGrowth(s.inFlight, spot, st, c.px, c.l1);
        } else {
            _checkReduction(c, p, a);
            _addCut(s.inFlight, spot, st, c.px, c.l1);
        }
    }

    /// Before the leg has seen portfolio margin on, the one growth: the bootstrap's short, one least
    /// order (at least $10, one size step less is under it), sent while the perp account reads no value
    /// and no position, at most `BOOT_TRIES` in the run the leg records. Its fill is the fingerprint: in the
    /// standard mode a short with no perp-side money has no margin and is refused. Else `PortfolioMarginNotSeen`. The
    /// short, with every short in flight, within the owner's short notional at the higher of the mark and the
    /// oracle, as growth checks it (`OutOfDomain`).
    function _checkBootstrap(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, Check memory c, HyperliquidPortfolioMarginLegParams memory p, bool spot, uint256 n)
        internal
    {
        uint64 run = ControlStore.get().runEpoch;
        if (s.bootRun != run) (s.bootRun, s.bootTries) = (run, 0);
        if (
            spot || s.bootTries >= BOOT_TRIES || !c.okMargin || c.r.accountValue != 0 || !c.okPos || c.r.szi != 0
                || c.l1 == 0 || n - c.px >= MIN_ORDER_USD
        ) revert PortfolioMarginNotSeen();
        uint256 hi = c.r.mark > c.r.oracle ? c.r.mark : c.r.oracle;
        if ((uint256(c.f[2]) + c.st) * hi > p.maxShortNtl) revert OutOfDomain();
        ++s.bootTries;
        s.bootL1 = c.l1;
    }

    /// Growth at every outcome of what is in flight and of the order (`_at`): in the domain
    /// (`_domainAt`) and every new loan within the USDC reserve's balance (`OutOfDomain`); loan-free, or
    /// at or under the ratio cap (`RatioCap`); with the order filled, the legs within the mismatch bound
    /// (`Mismatch`), and a loan-free outcome also at the instant a loan begins there (`_loanStart`) at or
    /// under the ratio cap (`RatioCap`). A read missing is `OutOfDomain`. None while a withdrawal's debit
    /// is held in flight (`InFlight`).
    function _checkGrowth(Check memory c, HyperliquidPortfolioMarginLegParams memory p, HyperliquidPortfolioMarginSection memory a) internal pure {
        if (c.f[8] != 0) revert InFlight();
        if (!c.complete) revert OutOfDomain();
        uint64 a8 = _allowance(a);
        for (uint256 v; v < 32; ++v) {
            (PortfolioMarginRatio.Reading memory x, PortfolioMarginRatio.Case k) = _domainAt(c, v, p);
            if (k == PortfolioMarginRatio.Case.OutOfDomain) revert OutOfDomain();
            if (x.borrowUsdc > c.r.borrowUsdc && x.borrowUsdc - c.r.borrowUsdc > c.liquidity) revert OutOfDomain();
            if (k == PortfolioMarginRatio.Case.InForm && PortfolioMarginRatio.ratioBp(x) > p.maxRatioBp) revert RatioCap();
            if (v & 16 != 0) {
                (uint256 mis, uint256 bound) = _mismatch(x, c.spotHype, a8, p.maxMismatchBp);
                if (mis > bound) revert Mismatch();
                if (k == PortfolioMarginRatio.Case.LoanFree && PortfolioMarginRatio.ratioBp(_loanStart(x)) > p.maxRatioBp) revert RatioCap();
            }
        }
    }

    /// A protective reduction. In the domain at every outcome of what is in flight, the account's ratio
    /// `r` its largest there (0 loan-free): a buyback when its band and fee `c` satisfy `c <= (2 - r) m`, a
    /// spot sale when its limit `p` satisfies `p (1 - f) >= r LT Pc` (`NotProtective`), and never past
    /// the HYPE supplied less the sales in flight (`OrderTooLarge`); at every such outcome the order's fill
    /// leaves the legs no further apart than the larger of the bound and their gap before (`Mismatch`).
    /// After either, `D > 0` unless the account holds nothing: every price is read above zero, so the
    /// collateral or the short alone carries it. With the ratio unknown (`blind`): a buyback only (a spot
    /// sale `OutOfDomain`), priced at `BLIND_BAND_BP`, the buybacks in flight and it at most one largest
    /// order (`OrderTooLarge`), and the mismatch rule wherever the position and HYPE's supply read. A
    /// buyback is never larger than the short when the position reads (`OrderTooLarge`), and never of a
    /// short that is not there (`NotGrowth`). An outcome that can't be represented refuses
    /// (`NotProtective`).
    function _checkReduction(Check memory c, HyperliquidPortfolioMarginLegParams memory p, HyperliquidPortfolioMarginSection memory a) internal pure {
        PortfolioMarginRatio.Reading memory r = c.r;
        if (!c.spot && c.okPos) {
            if (r.szi >= 0) revert NotGrowth();
            if (c.st > uint256(-int256(r.szi))) revert OrderTooLarge();
        }
        if (c.blind) {
            if (c.spot) revert OutOfDomain();
            // one round's worth of buybacks while none is confirmed
            if (uint256(c.f[6]) + c.st > a.maxOrderSz) revert OrderTooLarge();
            if (!c.okPos || !c.okHype) return;
        } else if (c.spot) {
            if ((uint256(c.st) + c.f[4]) * SPOT_STEP > r.supplyHype) revert OrderTooLarge();
            if (!PortfolioMarginRatio.spotSaleSafe(c.rBp, c.px, SPOT_FEE_BP, r.ltvX1e4, PortfolioMarginRatio.pcUpper(r))) {
                revert NotProtective();
            }
        } else if (!PortfolioMarginRatio.buybackSafe(c.rBp, p.reduceBoundBp + PERP_FEE_BP, r.maxLeverage)) {
            revert NotProtective();
        }
        uint64 a8 = _allowance(a);
        for (uint256 u; u < 16; ++u) {
            (PortfolioMarginRatio.Reading memory before, bool okB) = _at(c, u);
            (PortfolioMarginRatio.Reading memory after_, bool okA) = _at(c, u | 16);
            if (!okB || !okA) revert NotProtective();
            (uint256 was,) = _mismatch(before, c.spotHype, a8, p.maxMismatchBp);
            (uint256 mis, uint256 bound) = _mismatch(after_, c.spotHype, a8, p.maxMismatchBp);
            if (mis > bound && mis > was) revert Mismatch();
        }
    }

    /// Whether the account is in the domain at every outcome of what is in flight (the order not sent),
    /// and its largest ratio there, 0 where it is loan-free. Not in the domain with a read missing.
    function _worstNow(Check memory c, HyperliquidPortfolioMarginLegParams memory p) internal pure returns (bool, uint256 rBp) {
        if (!c.complete) return (false, 0);
        for (uint256 u; u < 16; ++u) {
            (PortfolioMarginRatio.Reading memory x, PortfolioMarginRatio.Case k) = _domainAt(c, u, p);
            if (k == PortfolioMarginRatio.Case.OutOfDomain) return (false, 0);
            if (k == PortfolioMarginRatio.Case.InForm) {
                uint256 q = PortfolioMarginRatio.ratioBp(x);
                if (q > rBp) rBp = q;
            }
        }
        return (true, rBp);
    }

    // ── what is in flight and the budget ─────────────────────────────────────────────────────────────
    // HyperCore applies a CoreWriter action after its HyperEVM block, the precompiles showing the account
    // before it meanwhile. So the leg remembers what it sent and counts it at its worst in every check: an
    // action not yet applied is counted once, one already applied twice (the reading shows it too), each
    // outcome counted either way. A half is forgotten once HyperCore's own clock has run
    // `SETTLE_L1_BLOCKS` past its latest action; a stalled HyperCore keeps it.

    /// A growth order sent at HyperCore's block `now_` (read: growth needs it): `st` steps at the limit
    /// `px`, the worst limit kept (the highest purchase, the lowest short sale).
    function _addGrowth(HyperliquidPortfolioMarginStore.InFlightPortfolioMargin storage f, bool spot, uint64 st, uint64 px, uint64 now_) internal {
        if (spot) {
            f.spotPx = f.spotSteps == 0 || px > f.spotPx ? px : f.spotPx;
            f.spotSteps += st;
        } else {
            f.perpPx = f.perpSteps == 0 || px < f.perpPx ? px : f.perpPx;
            f.perpSteps += st;
        }
        f.l1At = now_;
    }

    /// Takes `n` (USD x 1e6) from the bucket of size `cap`: full on the first growth (`growAt == 0`),
    /// else `min(cap, growLeft + cap x elapsed / 24 h)`. Counted as sent, not as filled. Else
    /// `GrowthBudget`.
    function _spend(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint256 n, uint256 cap) internal {
        uint256 left = s.growAt == 0 ? cap : s.growLeft + cap * (block.timestamp - s.growAt) / GROW_REFILL;
        if (left > cap) left = cap;
        if (n > left) revert GrowthBudget();
        left -= n;
        s.growLeft = uint64(left);
        s.growAt = uint64(block.timestamp);
    }
}
