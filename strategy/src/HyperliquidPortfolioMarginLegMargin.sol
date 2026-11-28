// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHyperliquidPortfolioMarginLegMargin} from "./interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {ICoreDepositWallet, IERC20} from "./interfaces/Protocols.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "./lib/HyperCorePortfolioMargin.sol";
import {PortfolioMarginRatio} from "./lib/PortfolioMarginRatio.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "./HyperliquidPortfolioMarginLegState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {MemberTypes, HyperliquidPortfolioMarginLegParams} from "./Types.sol";

/*
 * The portfolio-margin leg's MARGIN MODULE, run by DELEGATECALL in a leg's storage: the execution key's
 * moves of the leg's money between HyperEVM and HyperCore, the local exit's readiness, and the local exit.
 *
 * MONEY IN (`toCore`) goes to the account's spot, never its perp side: the first USDC deposit creates
 * the HyperCore account, before which no HYPE is sent there. A deposit ends any bootstrap of the switch
 * to portfolio margin under way, so that money arriving while its short is out can't pass for the
 * fingerprint.
 *
 * MONEY OUT to HyperEVM (`withdraw`) changes the account's risk, so it is checked as growth is: nothing
 * in flight, no loan of USDC nor of HYPE (under a loan HyperCore refuses it without a trace), never more
 * than the USDC supplied (in portfolio margin spot's `hold` reads below zero, so `total - hold` would
 * count the cash twice), and the account after it either holds no exposure (no position) or stays in
 * bounds, the first transfer's fee counted out of it: in the domain, the short within the owner's
 * notional, the legs within the mismatch bound, and at the instant a loan would begin there (a price
 * move that takes the cash below zero) the ratio at or under the owner's cap. Its debit is then held in
 * flight, refusing growth and another withdrawal until HyperCore's clock has run past it; then the next
 * withdrawal or the local exit judges it, landed or dropped, by what reached the leg on HyperEVM. While
 * the account reads as standard (before the switch is seen, or after the switch back) the cash is spot
 * USDC: the ceiling is spot's `total - hold` (nothing when the hold reads above the total), a borrow-lend
 * read that fails is no loan, and only an account with no position may withdraw.
 *
 * Every move is timed: `toCore` and the local exit are refused while HyperCore's clock can't be read.
 *
 * THE LOCAL EXIT (`localExit`): once DLTX is gone (the registry stopped the leg's group), the leg
 * revoked, flat, its moves settled and its account back in the standard mode (`exitReady`), anyone may
 * have the leg pay its owner: on HyperEVM its USDC and HYPE; on HyperCore DEX 0's withdrawable USDC to
 * its own spot, and by CoreWriter `sendAsset` to the owner's own HyperCore account its spot USDC, all
 * its spot HYPE (a dust no order can sell included) and any of three stablecoins given to it. A spot-to-spot send to another account needs no
 * HYPE for its fee; an owner's HyperCore account not yet activated takes its activation fee from the USDC
 * sent. A HyperCore send is an attempt: each is recorded as a move, so `exitReady` reads false until
 * HyperCore's window has passed, and a later call reads the balances anew and sends what is still
 * there, spot USDC keeping the first transfer fee's allowance back when its read has not fallen.
 */
contract HyperliquidPortfolioMarginLegMargin is HyperliquidPortfolioMarginLegState, MemberTransport, IHyperliquidPortfolioMarginLegMargin {
    /// The gas the local exit's HYPE payment gives the owner: an owner that needs more (or refuses it) is
    /// not paid it here, and the rest goes on; anyone's `topUpHype` then moves it to spot, where the next
    /// local exit sends it on HyperCore.
    uint256 internal constant HYPE_PAY_GAS = 100_000;

    /// The local exit sent HyperCore a `sendAsset` of `amount` of `token` (its wei) to the owner's own
    /// HyperCore account: sent, not known to have landed.
    event LocalExitSent(uint64 token, uint64 amount);

    error Borrowed();
    error AboveCash();

    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) HyperliquidPortfolioMarginLegState(usdc) {}

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// Circle's `deposit(usdc, spot)`: the leg's HyperEVM USDC (6 decimals) to its HyperCore spot, which
    /// creates the account. Any bootstrap under way ends. Refused while HyperCore's clock can't be read
    /// (`PrecompileFailed`), so that every move it records is timed. Money in, it is never counted in
    /// flight.
    function toCore(uint256 usdc) external delegated onlyExecution nonReentrant counted {
        if (usdc == 0) revert ZeroAmount();
        uint64 l1 = HyperCore.l1BlockNumber();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        s.bootL1 = 0;
        s.deposited += uint128(usdc);
        IERC20(USDC).approve(CORE_DEPOSIT_WALLET, usdc);
        ICoreDepositWallet(CORE_DEPOSIT_WALLET).deposit(usdc, HyperCore.SPOT_DEX);
        _moved(l1);
    }

    /// HyperCore's spot USDC `usdc1e8` (Core wei) to the leg on HyperEVM (CoreWriter 13 to the USDC system
    /// address), checked as the module's header says, its debit (with the first transfer fee's allowance)
    /// then held in flight. An earlier withdrawal past its window is judged first.
    function withdraw(uint64 usdc1e8) external delegated onlyExecution nonReentrant counted {
        if (usdc1e8 == 0) revert ZeroAmount();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        Check memory c = _readAccount(s);
        if (c.l1 == 0) revert HyperCore.PrecompileFailed(HyperCore.PX_L1_BLOCK);
        _judgeWithdrawal(s, c.l1);
        uint64[9] memory f = c.f;
        if ((f[0] | f[2] | f[4] | f[6] | f[8]) != 0 || s.wdAmount != 0) revert InFlight();
        PortfolioMarginRatio.Reading memory r = c.r;
        bool standard = s.exited;
        if (!c.okUsdc && !standard) revert HyperCore.PrecompileFailed(HyperCorePortfolioMargin.PX_BORROW_LEND_USER);
        // a borrow-lend read that fails is no loan while the account reads as standard: no loan exists
        // there, and between the switch's sending and its fingerprint no growth goes (growth waits for
        // `portfolioMarginSeen`), so nothing can have borrowed HYPE meanwhile
        if (r.borrowUsdc != 0 || (c.okHype ? r.borrowHype != 0 : !standard)) revert Borrowed();
        uint64 debit = uint64((uint256(usdc1e8) + FEE_ALLOWANCE + 99) / 100);
        if (standard) {
            // the standard mode's cash is spot USDC; a hold read above its total (as portfolio margin
            // answers) leaves nothing, so an account read as standard by mistake fails closed; and only
            // with no position
            (, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), USDC_TOKEN);
            if (usdc1e8 > (hold <= total ? total - hold : 0)) revert AboveCash();
            if (!c.okPos || r.szi != 0) revert OutOfDomain();
        } else {
            if (usdc1e8 > r.supplyUsdc) revert AboveCash();
            if (!c.okPos || r.szi != 0) _checkAfter(c, s.params, debit, _allowance(s.section));
        }
        _sendWithdrawal(s, usdc1e8, c.l1);
    }

    /// The account after a withdrawal of `debit` (USD x 1e6), nothing else in flight: every read answered
    /// and in the domain, the short within the owner's notional (`OutOfDomain`); at or under the ratio
    /// cap, loan-free at the instant a loan begins there (`RatioCap`); the legs within the mismatch bound
    /// (`Mismatch`).
    function _checkAfter(Check memory c, HyperliquidPortfolioMarginLegParams memory p, uint64 debit, uint64 a8) internal pure {
        if (!c.complete) revert OutOfDomain();
        c.f[8] = debit;
        (PortfolioMarginRatio.Reading memory x, PortfolioMarginRatio.Case k) = _domainAt(c, 0, p);
        if (k == PortfolioMarginRatio.Case.OutOfDomain) revert OutOfDomain();
        if (PortfolioMarginRatio.ratioBp(k == PortfolioMarginRatio.Case.InForm ? x : _loanStart(x)) > p.maxRatioBp) revert RatioCap();
        (uint256 mis, uint256 bound) = _mismatch(x, c.spotHype, a8, p.maxMismatchBp);
        if (mis > bound) revert Mismatch();
    }

    /// The local exit's HyperCore tokens: USDC, the section's HYPE, then the three stablecoins any
    /// Hyperliquid leg sends its owner (USDE 235, USDT0 268, USDH 360), so none given to the account is
    /// stranded.
    function _exitToken(HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s, uint256 i) internal view returns (uint64) {
        if (i == 0) return USDC_TOKEN;
        if (i == 1) return s.section.spotToken;
        if (i == 2) return 235;
        if (i == 3) return 268;
        return 360;
    }

    // ── Circle's mints ───────────────────────────────────────────────────────────────────────────────

    /// Anyone, in every state: a Circle mint bound to the leg, completed and counted.
    function receiveMint(bytes calldata message, bytes calldata attestation) external delegated nonReentrant {
        _receiveMint(message, attestation);
    }

    // ── the local exit ───────────────────────────────────────────────────────────────────────────────

    /// Ready for the local exit: the account back in the standard mode (`exited`) with no switch to
    /// portfolio margin pending (`portfolioMarginEnabledL1`) and the latest switch back past its window
    /// (`SETTLE_L1_BLOCKS`, a switch not yet timed never), no move of money between HyperEVM and HyperCore
    /// outstanding, flat, and nothing left supplied (`_flatAt` emptied): the switch back sent is not taken
    /// as applied until the reserve reads empty, so one HyperCore dropped waits for `exitStandard` again. HyperCore's clock is read once for all, so the whole fits the
    /// local exit's fixed gas with every read at its cap.
    function exitReady() external view delegated returns (bool) {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        if (!s.exited || s.portfolioMarginEnabledL1 != 0) return false;
        uint64 now_ = HyperCore.tryL1BlockNumber();
        uint64 sw = s.switchL1;
        return (sw == 0 || _expired(sw, now_)) && _movesSettledAt(now_) && _flatAt(now_, true);
    }

    /// Anyone, under the local exit's gate (the leg revoked, its group stopped at the registry,
    /// `exitReady`; else `NotAllowed` or `GroupNotStopped`), HyperCore's clock read (else
    /// `PrecompileFailed`, nothing sent, so no move is left untimed): a withdrawal past its window judged; on
    /// HyperEVM the leg's USDC and HYPE to the owner (`LocalExitPaid`, HYPE as token 0), each
    /// best-effort; on HyperCore, DEX 0's withdrawable USDC to the leg's own spot, which a later call sends
    /// on, and by CoreWriter `sendAsset` to the owner's spot the spot USDC (by the first transfer fee's
    /// rule, `_spotUsdcSend`), all the spot HYPE and the three stablecoins (`_exitToken`; `LocalExitSent`),
    /// together recorded as a move. A spot
    /// balance is sent less what HyperCore holds for an order, but whole when the hold reads above it,
    /// which no order of this leg makes. Counted when anything left or was sent.
    function localExit() external delegated nonReentrant {
        _localExitGate();
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s = HyperliquidPortfolioMarginStore.get();
        // every move it records is timed: with HyperCore's clock unreadable nothing is sent
        uint64 l1 = HyperCore.l1BlockNumber();
        _judgeWithdrawal(s, l1);
        (s.wdAmount, s.wdL1, s.wdMark) = (0, 0, 0);
        address to = _owner();
        bool paid = _payLocal(USDC);
        uint256 hype = address(this).balance;
        if (hype != 0) {
            (bool ok,) = to.call{value: hype, gas: HYPE_PAY_GAS}("");
            if (ok) {
                emit LocalExitPaid(address(0), hype);
                paid = true;
            }
        }
        uint64 wd = HyperCore.tryWithdrawable(address(this));
        bool sent = wd != 0;
        if (sent) HyperCore.usdClassTransfer(wd, false);
        for (uint256 i; i < 5; ++i) {
            uint64 token = _exitToken(s, i);
            (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), token);
            if (!ok) continue;
            uint64 amount = hold <= total ? total - hold : total;
            if (i == 0) {
                _forgetLanded(s, amount);
                uint64 read = amount;
                amount = _spotUsdcSend(s, read);
                if (amount != 0) (s.toEvmRead, s.toEvmFor) = (read, ControlStore.get().unwindStartedAt);
            }
            if (amount == 0) continue;
            HyperCore.sendAsset(to, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, token, amount);
            emit LocalExitSent(token, amount);
            sent = true;
        }
        if (sent) _moved(l1);
        if (paid || sent) ++TransferStore.get().opCount;
    }
}
