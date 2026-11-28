// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperliquidLegState, HyperliquidStore} from "./HyperliquidLegState.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {MemberState} from "./MemberState.sol";
import {HyperliquidLegParams, HyperliquidSection, MemberTypes, Profiles, Sides, Settings} from "./Types.sol";

/*
 * The Hyperliquid leg's ROUTE MODULE, run by DELEGATECALL in a leg's storage: the execution key's
 * orders, the pinned tokens' sales, the checks of the profile's section and of
 * the owner's parameters at the leg's creation, and the owner's later changes of those parameters, each
 * checked by the creation's bounds (the owner module hands them over).
 *
 * `order` is every bound on what the execution key can trade: IOC only, on the strategy's own perp
 * only, in whole size steps; a reduction within `reduceBoundBp` of both the mark and the oracle, never
 * waiting on anything; growth on the signed side only, within `growBoundBp` of the stricter price, under
 * the leverage cap at the mark AND at the oracle with its worst fill and every action in flight counted,
 * a quarter of the cap at most, never across a mark-oracle gap, never under Hyperliquid's $10, out of a
 * 24-hour budget of one cap. Every order, a reduction too, is added to what is in flight.
 */
contract HyperliquidLegRoute is HyperliquidLegState {
    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERCORE) HyperliquidLegState(usdc) {}

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// One CoreWriter order: an IOC on the strategy's perp under the client id `cloid`, checked as
    /// `_routeLimit` lists.
    function order(bool isBuy, uint64 sz, bool reduceOnly, uint128 cloid)
        external
        delegated
        onlyExecution
        nonReentrant
        counted
    {
        uint32 p = HyperliquidStore.get().perp;
        uint64 limit = _routeLimit(p, HyperCore.perpSzDecimals(p), isBuy, sz, reduceOnly);
        _orderIoc(p, isBuy, limit, sz, reduceOnly, cloid);
        emit RouteOrder(cloid, isBuy, sz, limit, reduceOnly);
    }

    /// Pinned token `i` sold for USDC on its spot market (`_sellPinned`): by the execution key, or by
    /// anyone while the leg is unwinding or revoked. Refused as nothing is sent: under the $10 minimum
    /// (`BelowMinimum`), or within 20 blocks of its last sale (`TooEarly`).
    function sellResidue(uint256 i) external delegated nonReentrant counted {
        if (!_permissionless()) _checkExecution();
        if (i >= PINNED) revert BadAsset();
        bytes4 refused = _sellPinned(i);
        if (refused != 0) {
            assembly ("memory-safe") {
                mstore(0, refused)
                revert(0, 4)
            }
        }
    }

    /// What is in flight as the next action would see it, each half zero once HyperCore's clock has run
    /// `SETTLE_L1_BLOCKS` past its latest action (a reduction not yet timed reads as timed now): the growth orders' steps and worst limit, the margin
    /// taken out, HyperCore's block at the latest of them; the reductions' steps, worst limit and block.
    function inFlight()
        external
        view
        delegated
        returns (uint64 steps, uint64 px, uint64 debit, uint64 l1At, uint64 cutSteps, uint64 cutPx, uint64 cutL1At)
    {
        HyperliquidStore.InFlight storage f = HyperliquidStore.get().inFlight;
        (bool grow, bool cut, uint64 cutAt) = _liveNow(f);
        if (grow) (steps, px, debit, l1At) = (f.steps, f.px, f.debit, f.l1At);
        if (cut) (cutSteps, cutPx, cutL1At) = (f.cutSteps, f.cutPx, cutAt);
    }

    // ── checks at the leg's creation ─────────────────────────────────────────────────────────────────

    /// The leg's section of a profile, checked on HyperCore: a DEX 0 perp whose coin and size decimals
    /// are the section's, that coin the profile's `underlying`, and the section's `holding` the short's id
    /// derived from it, never chosen (`keccak256("dltx.asset." ‖ coin)`), so an ETH perp can never report
    /// as BTC.
    function _checkSection(HyperliquidSection calldata p, bytes32 holding, bytes32 underlying) internal view {
        if (p.perp >= SPOT_ASSET_OFFSET || p.perpCoin == bytes32(0)) revert BadProfile();
        // a read that fails, answers nothing or runs out of its capped gas refuses the profile
        (bool ok, bytes memory out) = HyperCore.PX_PERP_ASSET_INFO.staticcall{gas: HyperCore.READ_GAS}(abi.encode(p.perp));
        if (!ok || out.length == 0) revert BadProfile();
        HyperCore.PerpAssetInfo memory info = abi.decode(out, (HyperCore.PerpAssetInfo));
        (bytes32 coin, bool fits) = Profiles.word(info.coin);
        if (
            !fits || coin != p.perpCoin || info.szDecimals != p.szDecimals || underlying != p.perpCoin
                || holding != Profiles.assetOf(p.perpCoin)
        ) revert BadProfile();
    }

    /// The leg's own DELEGATECALL, at its creation: the section HyperCore confirms (`_checkSection`, else
    /// `BadProfile`), and `HyperliquidLegParams`, exactly: the order bound from 30 bp to 10 %; the fast fee
    /// to 50 bp; the fee budget above 0 to 5 %; the short side (the long one is not offered); a cap from 1x
    /// to 20x and to the perp's max leverage; both bands from 10 bp to the order bound, the reductions'
    /// compounded cost `(1 + r)(1 + fee) − 1` at most half the perp's maintenance rate `1 / (2 × max)`;
    /// the referral's opt-in a clean bool; anything else `BadParams`.
    function checkCreation(
        HyperliquidSection calldata a,
        bytes32 holding,
        bytes32 underlying,
        bytes calldata params
    ) external view delegated {
        _checkSection(a, holding, underlying);
        if (params.length != 256 || uint256(bytes32(params[224:256])) > 1) revert BadParams();
        _checkBounds(abi.decode(params, (HyperliquidLegParams)), a.perp);
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    /// The owner's setting `key` (`Settings`) changed to `value`.
    event SettingApplied(uint8 key, bytes32 value);

    /// The leg itself only, from its owner module: setting `key` (`Settings.HL_*`) to `value`, the leg's
    /// other bounds as they stand now, within the bounds of the creation (`checkCreation`), the perp's max
    /// leverage read now: so keeping the bands within the order bound, and the reduce band within the
    /// cap's ceiling, may need one setting changed before another. Else `BadParams`; another key
    /// `Unsupported`. Every reader of these bounds reads the value set here from the next call on.
    function applySetting(uint8 key, bytes32 value) external delegated nonReentrant onlySelf {
        HyperliquidLegParams memory p = _withSetting(key, value);
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        _checkBounds(p, s.perp);
        (s.orderBoundBp, s.reduceBoundBp, s.growBoundBp) = (p.orderBoundBp, p.reduceBoundBp, p.growBoundBp);
        (s.fastFeeCapBp, s.feeBudgetBp, s.maxLeverageX100) = (p.fastFeeCapBp, p.feeBudgetBp, p.maxLeverageX100);
        emit SettingApplied(key, value);
    }

    /// The leg's bounds as they stand, setting `key` replaced by `value`.
    function _withSetting(uint8 key, bytes32 value) internal view returns (HyperliquidLegParams memory p) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        (p.orderBoundBp, p.fastFeeCapBp, p.feeBudgetBp, p.side) = (s.orderBoundBp, s.fastFeeCapBp, s.feeBudgetBp, s.side);
        (p.maxLeverageX100, p.growBoundBp, p.reduceBoundBp) = (s.maxLeverageX100, s.growBoundBp, s.reduceBoundBp);
        uint256 w = uint256(value);
        if (key < Settings.HL_ORDER_BOUND || key > Settings.HL_MAX_LEVERAGE) revert Unsupported();
        if (w > type(uint16).max) revert BadParams();
        uint16 v = uint16(w);
        if (key == Settings.HL_ORDER_BOUND) p.orderBoundBp = v;
        else if (key == Settings.HL_REDUCE_BOUND) p.reduceBoundBp = v;
        else if (key == Settings.HL_GROW_BOUND) p.growBoundBp = v;
        else if (key == Settings.HL_FAST_FEE_CAP) p.fastFeeCapBp = v;
        else if (key == Settings.HL_FEE_BUDGET) p.feeBudgetBp = v;
        else p.maxLeverageX100 = v;
    }

    /// The owner's bounds on perp `perp`, the one check of the creation and of every change: the order
    /// bound from 30 bp to 10 %; the fast fee to 50 bp; the fee budget above 0 to 5 %; the short side; a
    /// cap from 1x to 20x and to the perp's max leverage; both bands from 10 bp to the order bound, the
    /// reduce band at most the cap's ceiling (`RouteMath.ceilingBp`). While the perp's facts can't be read
    /// (a delisted perp), only a change that narrows every bound as it stands (none at the creation). Else
    /// `BadParams`.
    function _checkBounds(HyperliquidLegParams memory p, uint32 perp) internal view {
        (, uint8 maxLev) = HyperCore.tryPerpInfo(perp);
        uint256 levCap;
        uint256 reduceCap;
        if (maxLev != 0) {
            (levCap, reduceCap) = (uint256(maxLev) * 100, RouteMath.ceilingBp(maxLev));
        } else {
            HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
            (levCap, reduceCap) = (s.maxLeverageX100, s.reduceBoundBp);
            if (
                p.orderBoundBp > s.orderBoundBp || p.growBoundBp > s.growBoundBp || p.fastFeeCapBp > s.fastFeeCapBp
                    || p.feeBudgetBp > s.feeBudgetBp
            ) revert BadParams();
        }
        if (
            p.orderBoundBp < MIN_BOUND_BP || p.orderBoundBp > MAX_ORDER_BOUND_BP || p.fastFeeCapBp > MAX_FAST_FEE_CAP_BP
                || p.feeBudgetBp == 0 || p.feeBudgetBp > MAX_FEE_BUDGET_BP || p.side != Sides.SHORT
                || p.maxLeverageX100 < 100 || p.maxLeverageX100 > MAX_LEVERAGE_X100 || p.maxLeverageX100 > levCap
                || p.growBoundBp < MIN_BAND_BP || p.growBoundBp > p.orderBoundBp || p.reduceBoundBp < MIN_BAND_BP
                || p.reduceBoundBp > p.orderBoundBp || p.reduceBoundBp > reduceCap
        ) revert BadParams();
    }

    // ── internals ────────────────────────────────────────────────────────────────────────────────────

    /// The route's checks; the limit to send. Every input read now.
    function _routeLimit(uint32 p, uint8 szd, bool isBuy, uint64 sz, bool reduceOnly) internal returns (uint64 limit) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        // whole size steps (HyperCore drops any other silently), and something to send
        uint64 st = RouteMath.steps(sz, szd);
        if (st == 0) revert RouteMath.BadSize();
        HyperCore.Position memory pos = HyperCore.position(address(this), p);
        uint64 m = HyperCore.markPx(p);
        uint64 o = HyperCore.oraclePx(p);
        if (m == 0 || o == 0) revert HyperCore.PrecompileFailed(m == 0 ? HyperCore.PX_MARK : HyperCore.PX_ORACLE);
        int256 szi = pos.szi;
        uint256 size = uint256(szi < 0 ? -szi : szi);
        if (reduceOnly) {
            // a reduction closes, at most the whole position, within `reduceBoundBp` of BOTH prices; never
            // a budget, never refused by what is in flight, which it joins: protection can always shrink
            // the position
            if (isBuy != (szi < 0)) revert NotGrowth();
            if (st > size) revert OrderTooLarge();
            limit = RouteMath.limitFor(o, m, s.reduceBoundBp, isBuy, szd);
            uint64 cutL1 = HyperCore.tryL1BlockNumber();
            _addCut(_liveInFlight(cutL1), st, RouteMath.pxOf(limit, szd, isBuy), isBuy, cutL1);
            return limit;
        }
        // growth: not isolated, the signed side only, never across zero
        if (pos.isIsolated) revert Isolated();
        bool sideBuy = s.side == Sides.LONG;
        if (isBuy != sideBuy || (szi != 0 && (szi > 0) != sideBuy)) revert NotGrowth();
        // `growBoundBp` from the stricter of the two prices; `px` the limit in the mark's unit, rounded
        // against the trade
        limit = RouteMath.limitFor(o, m, s.growBoundBp, isBuy, szd);
        uint64 px = RouteMath.pxOf(limit, szd, isBuy);
        // the cap after this order, its worst fill and what is in flight counted (`_capAfter`)
        uint64 l1 = HyperCore.l1BlockNumber();
        HyperliquidStore.InFlight storage f = _liveInFlight(l1);
        (bool ok, HyperCore.MarginSummary memory ms) = HyperCore.marginSummary(0, address(this));
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_MARGIN_SUMMARY);
        uint256 lev = s.maxLeverageX100;
        int256 av = ms.accountValue;
        uint256 n = RouteMath.notional(st, m);
        _capAfter(f, ms.ntlPos, av, szi, m, o, st, px, 0, lev);
        // ... and a quarter of the cap at most (`av` is positive: the cap at the mark passed)
        if (n * 10_000 > MAX_ORDER_X100 * lev * uint256(av)) revert OrderTooLarge();
        // growth is never urgent: it waits out a gap between the mark and the oracle
        if ((m > o ? m - o : o - m) * 10_000 > MARK_SLACK_BP * m) revert MarkOracleGap();
        // Hyperliquid's $10 minimum, at the limit
        if (RouteMath.notional(st, px) < MIN_ORDER_USD) revert BelowMinimum();
        // the budget: a bucket of one cap `C = L × accountValue`, refilled over 24 hours
        _spend(s, n, lev * uint256(av) / 100);
        // in flight until HyperCore's clock has run past it
        _addRisk(f, st, px, isBuy, 0, l1);
    }

    /// Takes `n` from the bucket of size `c`: full on the first growth (`growAt == 0`), else
    /// `min(c, growLeft + c × elapsed / 24 h)`. Counted as sent, not as filled.
    function _spend(HyperliquidStore.HyperliquidLayout storage s, uint256 n, uint256 c) internal {
        uint256 left = s.growAt == 0 ? c : s.growLeft + c * (block.timestamp - s.growAt) / GROW_REFILL;
        if (left > c) left = c;
        if (n > left) revert GrowthBudget();
        left -= n;
        s.growLeft = left > type(uint64).max ? type(uint64).max : uint64(left);
        s.growAt = uint64(block.timestamp);
    }
}
