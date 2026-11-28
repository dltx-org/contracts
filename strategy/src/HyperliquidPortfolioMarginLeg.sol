// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "./interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "./lib/HyperCorePortfolioMargin.sol";
import {MemberBase} from "./MemberBase.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginModules, HyperliquidPortfolioMarginStore} from "./HyperliquidPortfolioMarginLegState.sol";
import {MemberInit, MemberTypes, HyperliquidPortfolioMarginLegParams, HyperliquidPortfolioMarginSection, Section} from "./Types.sol";

/*
 * The PORTFOLIO-MARGIN LEG: the strategy's HYPE on Hyperliquid, held as collateral in portfolio margin,
 * a HYPE perp short against it and the USDC loan that bought it, all in one HyperCore account held by
 * this instance, which IS that account. Its HyperCore account is created by its first USDC deposit; it
 * trades only through its own CoreWriter and approves no agent, so no key outside this code can trade
 * it or move its money. The run's execution key operates it within limits that survive that key's
 * compromise; money leaves it only to the strategy's other members, while unwinding only to its hub,
 * and by the local exit only to the owner.
 *
 * The perp and the spot pair are the instance's stored section of its profile; the HyperEVM facts are
 * constants. Four modules, each its code hash checked here, all but the owner module their deployment
 * too, run by DELEGATECALL in this leg's storage: the route module (the key's orders, the switch to
 * portfolio margin, the checks at creation and the owner's later settings), the unwind module (the
 * permissionless unwind, the switch back to the standard mode, its readings and its reports), the
 * margin module (the key's moves of money between HyperEVM and HyperCore, the local exit) and the owner
 * module, one code for every leg (the owner's Allow, run and settings at this leg, by call or
 * signature), which takes every selector no other module claims and refuses one it does not know.
 */
contract HyperliquidPortfolioMarginLeg is MemberBase, HyperliquidPortfolioMarginLegState {
    address public immutable ROUTE;
    address public immutable UNWIND;
    address public immutable MARGIN;
    address public immutable LEG_OWNER;

    error NoCoreAccount();

    constructor(address usdc, HyperliquidPortfolioMarginModules memory m) MemberBase(usdc, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) HyperliquidPortfolioMarginLegState(usdc) {
        _checkModule(m.route, m.routeHash);
        _checkModule(m.unwind, m.unwindHash);
        _checkModule(m.margin, m.marginHash);
        _checkModule(m.owner, m.ownerHash);
        bytes32 h = DEPLOYMENT;
        if (
            HyperliquidPortfolioMarginLegState(m.route).DEPLOYMENT() != h || HyperliquidPortfolioMarginLegState(m.unwind).DEPLOYMENT() != h
                || HyperliquidPortfolioMarginLegState(m.margin).DEPLOYMENT() != h
        ) {
            revert BadModule();
        }
        ROUTE = m.route;
        UNWIND = m.unwind;
        MARGIN = m.margin;
        LEG_OWNER = m.owner;
    }

    function _module(bytes4 s) internal view override returns (address) {
        if (
            s == IHyperliquidPortfolioMarginLegRoute.order.selector || s == IHyperliquidPortfolioMarginLegRoute.enablePortfolioMargin.selector
                || s == IHyperliquidPortfolioMarginLegRoute.applySetting.selector || s == IHyperliquidPortfolioMarginLegRoute.inFlight.selector
        ) return ROUTE;
        if (
            s == IHyperliquidPortfolioMarginLegMargin.toCore.selector || s == IHyperliquidPortfolioMarginLegMargin.withdraw.selector
                || s == IHyperliquidPortfolioMarginLegMargin.exitReady.selector || s == IHyperliquidPortfolioMarginLegMargin.localExit.selector
                || s == IHyperliquidPortfolioMarginLegMargin.receiveMint.selector
        ) return MARGIN;
        if (
            s == IHyperliquidPortfolioMarginLegUnwind.unwindStep.selector || s == IHyperliquidPortfolioMarginLegUnwind.exitStandard.selector
                || s == IHyperliquidPortfolioMarginLegUnwind.sendHome.selector || s == IHyperliquidPortfolioMarginLegUnwind.owed.selector
                || s == IHyperliquidPortfolioMarginLegUnwind.status.selector || s == IHyperliquidPortfolioMarginLegUnwind.holdings.selector
                || s == IHyperliquidPortfolioMarginLegUnwind.report.selector || s == IHyperliquidPortfolioMarginLegUnwind.runAdmissible.selector
        ) return UNWIND;
        return LEG_OWNER;
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    /// The profile's section for this member type and the owner's bounds, checked on HyperCore by the
    /// route module, then stored. The account starts in the standard mode (`exited`), as every new
    /// HyperCore account does.
    function _initMember(MemberInit memory init) internal override {
        (Section memory sec, bytes32 underlying) = _section(init.profile);
        HyperliquidPortfolioMarginSection memory a = abi.decode(sec.data, (HyperliquidPortfolioMarginSection));
        _delegateTo(ROUTE, abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.checkCreation, (a, sec.holding, underlying, init.params)));
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        s.section = a;
        s.holding = sec.holding;
        s.params = abi.decode(init.params, (HyperliquidPortfolioMarginLegParams));
        s.exited = true;
        // the growth budget full on first use (`growAt` 0): its default
    }

    /// The profile's section as the leg stores it.
    function section() external view returns (HyperliquidPortfolioMarginSection memory) {
        return HyperliquidPortfolioMarginStore.get().section;
    }

    /// The owner's bounds as they stand.
    function limits() external view returns (HyperliquidPortfolioMarginLegParams memory) {
        return HyperliquidPortfolioMarginStore.get().params;
    }

    // ── HYPE ─────────────────────────────────────────────────────────────────────────────────────────

    /// HYPE from HyperCore only.
    receive() external payable {
        if (msg.sender != HYPE_SYSTEM) revert NotAllowed();
    }

    /// HyperEVM HYPE (this leg's, or brought with the call) to its HyperCore spot, where HyperCore's
    /// transfers take their fee: by the execution key, or by anyone while the leg is unwinding or
    /// revoked; only once the leg's HyperCore account exists (HYPE sent before its first USDC deposit is
    /// held apart until it lands). It changes no holding, so it is not counted.
    function topUpHype(uint256 amount) external payable nonReentrant {
        if (!_permissionless()) _checkExecution();
        if (amount == 0) revert ZeroAmount();
        if (!HyperCore.coreUserExists(address(this))) revert NoCoreAccount();
        (bool ok,) = HYPE_SYSTEM.call{value: amount}("");
        if (!ok) revert NotAllowed();
    }

    /// The leg's USDC to member `k` once it is ready; Circle's fee charged to the 24-hour fee budget, a
    /// share of the account's cash value.
    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external onlyExecution nonReentrant {
        HyperliquidPortfolioMarginLegParams storage p = HyperliquidPortfolioMarginStore.get().params;
        uint256 value = _value();
        uint256 fee = _send(k, amount, fast, maxFee, p.fastFeeCapBp);
        _chargeFee(fee, value, p.feeBudgetBp);
    }

    /// The account's cash value for the fee budget, USDC units, never below zero: DEX 0's account value,
    /// plus the USDC supplied less the USDC borrowed (or, when the account holds no USDC state there,
    /// spot USDC), plus the leg's USDC on HyperEVM. Its HYPE is not counted: a smaller value, a tighter
    /// budget. A read that fails counts nothing.
    function _value() internal view returns (uint256) {
        int256 t;
        (bool okm, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (okm) t = m.accountValue;
        (bool ok, uint64 borrow, uint64 supply) = HyperCorePortfolioMargin.tryBorrowLend(address(this), USDC_TOKEN);
        if (ok) {
            t += (int256(uint256(supply)) - int256(uint256(borrow))) / 100;
        } else {
            (bool oks, uint64 total,) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
            if (oks) t += int256(uint256(total / 100));
        }
        return (t > 0 ? uint256(t) : 0) + _usdcHeld();
    }
}
