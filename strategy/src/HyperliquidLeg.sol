// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperliquidLegMargin} from "./HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "./HyperliquidLegRoute.sol";
import {HyperliquidLegState, HyperliquidModules, HyperliquidStore} from "./HyperliquidLegState.sol";
import {IHyperliquidLegUnwind} from "./interfaces/IHyperliquidLeg.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {MemberBase} from "./MemberBase.sol";
import {HyperliquidLegParams, HyperliquidSection, MemberInit, MemberTypes, Profiles, Section} from "./Types.sol";

/*
 * The HYPERLIQUID LEG (one code for every perp): the strategy's short on Hyperliquid's DEX 0, held by
 * this instance, which IS the Hyperliquid account. Its HyperCore account is created by its first Circle
 * deposit, and every deposit of the key sets it to the standard account mode (CoreWriter 16), the one
 * whose reads this code values. It trades only through its own CoreWriter, so no key outside this code
 * can trade it or move its money: the one agent it may approve is the keyless referral's, which no one
 * holds a key for and whose one known signature sets the registry's referral code (`prepareAndApproveReferral`;
 * no known feasible forgery of another admissible Hyperliquid action). The run's execution key operates
 * it within limits that survive that key's compromise: orders IOC on the strategy's perp within bands of
 * its oracle and mark, under a leverage cap and a daily growth budget (the route module); margin out of
 * the account only under that cap; money only to the strategy's other members, while unwinding only to
 * its hub, and by the local exit only to the owner.
 *
 * The perp is the instance's stored section of its profile; the HyperEVM facts (USDC, Circle's deposit
 * wallet, the system addresses, the pinned tokens) are constants of this code, and a deployment names
 * nothing but this chain's USDC, which must be HyperEVM's. Four modules, each its code hash checked here,
 * all but the owner module their deployment too, run by DELEGATECALL in this leg's storage: the route
 * module (the key's orders, the pinned tokens' sales, the checks at creation and the owner's later
 * settings), the unwind module (the permissionless unwind, its readings and its reports), the margin
 * module (the key's moves of money between HyperEVM and HyperCore, the keyless referral, the local exit,
 * Circle's mints) and the owner module, one code for every leg (the owner's Allow, run and settings at
 * this leg, by call or signature), which takes every selector no other module claims and refuses one it
 * does not know.
 */
contract HyperliquidLeg is MemberBase, HyperliquidLegState {
    address public immutable ROUTE;
    address public immutable UNWIND;
    address public immutable MARGIN;
    address public immutable LEG_OWNER;

    constructor(address usdc, HyperliquidModules memory m)
        MemberBase(usdc, MemberTypes.HYPERCORE)
        HyperliquidLegState(usdc)
    {
        _checkModule(m.route, m.routeHash);
        _checkModule(m.unwind, m.unwindHash);
        _checkModule(m.margin, m.marginHash);
        _checkModule(m.owner, m.ownerHash);
        bytes32 h = DEPLOYMENT;
        if (
            HyperliquidLegState(m.route).DEPLOYMENT() != h || HyperliquidLegState(m.unwind).DEPLOYMENT() != h
                || HyperliquidLegState(m.margin).DEPLOYMENT() != h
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
            s == HyperliquidLegRoute.order.selector || s == HyperliquidLegRoute.sellResidue.selector
                || s == HyperliquidLegRoute.inFlight.selector || s == HyperliquidLegRoute.applySetting.selector
        ) return ROUTE;
        if (
            s == IHyperliquidLegUnwind.unwindBandBp.selector || s == IHyperliquidLegUnwind.unwindStep.selector
                || s == IHyperliquidLegUnwind.unwindStepAtMost.selector || s == IHyperliquidLegUnwind.sendHome.selector
                || s == IHyperliquidLegUnwind.owed.selector || s == IHyperliquidLegUnwind.status.selector
                || s == IHyperliquidLegUnwind.holdings.selector || s == IHyperliquidLegUnwind.report.selector
                || s == IHyperliquidLegUnwind.runAdmissible.selector
        ) return UNWIND;
        if (
            s == HyperliquidLegMargin.toMargin.selector || s == HyperliquidLegMargin.fromMargin.selector
                || s == HyperliquidLegMargin.prime.selector
                || s == HyperliquidLegMargin.prepareAndApproveReferral.selector
                || s == HyperliquidLegMargin.referralAttempts.selector
                || s == HyperliquidLegMargin.referralAttempt.selector || s == HyperliquidLegMargin.localExit.selector
                || s == HyperliquidLegMargin.exitReady.selector || s == HyperliquidLegMargin.receiveMint.selector
        ) return MARGIN;
        return LEG_OWNER;
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    /// The profile's section for this member type and the owner's bounds, checked on HyperCore by the
    /// route module, then stored.
    function _initMember(MemberInit memory init) internal override {
        (Section memory sec, bytes32 underlying) = _section(init.profile);
        HyperliquidSection memory a = abi.decode(sec.data, (HyperliquidSection));
        _delegateTo(ROUTE, abi.encodeCall(HyperliquidLegRoute.checkCreation, (a, sec.holding, underlying, init.params)));
        HyperliquidLegParams memory p = abi.decode(init.params, (HyperliquidLegParams));
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        s.perp = a.perp;
        s.asset = sec.holding;
        s.szDecimals = a.szDecimals;
        s.orderBoundBp = p.orderBoundBp;
        s.fastFeeCapBp = p.fastFeeCapBp;
        s.feeBudgetBp = p.feeBudgetBp;
        s.side = p.side;
        s.maxLeverageX100 = p.maxLeverageX100;
        s.growBoundBp = p.growBoundBp;
        s.reduceBoundBp = p.reduceBoundBp;
        s.profile = Profiles.entryId(init.profile);
        s.referral = p.hyperliquidReferral;
        // the growth budget full on first use (`growAt` 0): its default
    }

    /// The owner's bounds as they stand.
    function limits()
        external
        view
        returns (
            uint16 orderBoundBp,
            uint16 fastFeeCapBp,
            uint16 feeBudgetBp,
            uint8 side,
            uint16 maxLeverageX100,
            uint16 growBoundBp,
            uint16 reduceBoundBp
        )
    {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        return
            (s.orderBoundBp, s.fastFeeCapBp, s.feeBudgetBp, s.side, s.maxLeverageX100, s.growBoundBp, s.reduceBoundBp);
    }

    /// The short's part: its perp, its id in a report, its size decimals, and the profile's entry id.
    function shortPart() external view returns (uint32 perp, bytes32 asset, uint8 szDecimals, bytes32 profile) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        return (s.perp, s.asset, s.szDecimals, s.profile);
    }

    // ── HYPE ─────────────────────────────────────────────────────────────────────────────────────────

    /// HYPE from HyperCore only.
    receive() external payable {
        if (msg.sender != HYPE_SYSTEM) revert NotAllowed();
    }

    /// HyperEVM HYPE (this leg's, or brought with the call) to its HyperCore spot, where HyperCore's
    /// transfers take their fee: by the execution key, or by anyone while the leg is unwinding or
    /// revoked. It changes no holding, so it is not counted.
    function topUpHype(uint256 amount) external payable nonReentrant {
        if (!_permissionless()) _checkExecution();
        if (amount == 0) revert ZeroAmount();
        (bool ok,) = HYPE_SYSTEM.call{value: amount}("");
        if (!ok) revert NotAllowed();
    }

    /// The leg's USDC to member `k` once it is ready; Circle's fee charged to the 24-hour fee budget, a
    /// share of the account's value.
    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external onlyExecution nonReentrant {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        uint256 value = _value();
        uint256 fee = _send(k, amount, fast, maxFee, s.fastFeeCapBp);
        _chargeFee(fee, value, s.feeBudgetBp);
    }

    /// The account's value for the fee budget, USDC units: DEX 0's account value (never below zero) + spot
    /// USDC + the leg's USDC on HyperEVM.
    function _value() internal view returns (uint256 v) {
        (, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (m.accountValue > 0) v = uint256(uint64(m.accountValue));
        v += uint256(HyperCore.spotBalance(address(this), USDC_TOKEN).total) / 100 + _usdcHeld();
    }
}
