// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperliquidLegState, HyperliquidStore} from "./HyperliquidLegState.sol";
import {ICoreDepositWallet, IERC20} from "./interfaces/Protocols.sol";
import {HyperCore} from "./lib/HyperCore.sol";
import {KeylessReferral} from "./lib/KeylessReferral.sol";
import {ReferralCode} from "./lib/ReferralCode.sol";
import {RegistryReads} from "./lib/RegistryReads.sol";
import {IRegistry} from "./registry/IRegistry.sol";
import {MemberState, TransferStore} from "./MemberState.sol";
import {MemberTypes} from "./Types.sol";

/*
 * The Hyperliquid leg's MARGIN MODULE, run by DELEGATECALL in a leg's storage: the execution key's moves
 * of the leg's money between HyperEVM and HyperCore (`toMargin`, `fromMargin`, `prime`, each recording
 * HyperCore's block, which the leg's settlement waits on, and `fromMargin`'s leverage cap with every
 * action in flight counted), the keyless referral's attempts and their views, the local exit and the
 * leg's Circle mints.
 *
 * THE LOCAL EXIT (`localExit`): once DLTX is gone (the registry stopped the leg's group, the escape
 * hatch's own read), the leg revoked and flat (`exitReady`: no position, nothing in flight, no move of
 * money outstanding), anyone may have the leg pay its owner what it holds: on HyperEVM its USDC and its
 * HYPE; on HyperCore, DEX 0's withdrawable USDC to the leg's own spot, and by CoreWriter `sendAsset` to the
 * owner's own HyperCore account the spot balances of USDC, HYPE and the three pinned stablecoins. No
 * bridge, no fee, nothing counted toward the hub. A HyperCore action is an attempt, never proof: HyperCore
 * applies it after the block, or not at all. Each is recorded as a move, so `exitReady` reads false until
 * HyperCore has had its `MOVE_L1_BLOCKS`, and no call sends again against a balance an earlier send may
 * still take; once the window passed, a call reads the balances anew and sends what is still there, so a
 * send HyperCore dropped is sent again. Each amount is what is read, whole, but spot USDC's, which keeps
 * the unwind's rule for the account's first transfer fee (`_spotUsdcSend`): a send that can't pay it is
 * dropped, so a read not fallen since the last send keeps that fee's allowance back. The exit is confirmed
 * by the balances read empty after the window, never by its events. From the first local exit on, the
 * leg's unwind moves no money of its own; a late arrival (a Circle mint, a HyperCore credit) is paid by
 * the next call.
 */
contract HyperliquidLegMargin is HyperliquidLegState {
    uint64 internal constant PRIME_MARGIN = 1_200_000; // 1.2 USDC of perp margin (1e6): above the fee + the send
    uint64 internal constant PRIME_SEND = 5_000_000; // 0.05 USDC, Core wei (8 dp)
    /// The gas the local exit's HYPE payment gives the owner: an owner that needs more (or refuses it) is
    /// not paid it here, and the rest goes on; anyone's `topUpHype` then moves it to spot, where the next
    /// local exit sends it on HyperCore.
    uint256 internal constant HYPE_PAY_GAS = 100_000;

    constructor(address usdc) MemberState(usdc, MemberTypes.HYPERCORE) HyperliquidLegState(usdc) {}

    // ── the local exit ───────────────────────────────────────────────────────────────────────────────

    /// Flat for the local exit: no position open (as `runAdmissible`) and no move of money between
    /// HyperEVM and HyperCore outstanding (none in the last `SETTLE_BLOCKS` HyperEVM blocks nor the last
    /// `MOVE_L1_BLOCKS` HyperCore blocks; a move recorded with no readable clock is outstanding).
    function exitReady() external view delegated returns (bool) {
        return _flatNow() && _movesSettled();
    }

    /// Anyone, under the local exit's gate (the leg revoked, its group stopped at the registry, the leg
    /// flat by `exitReady`; else `NotAllowed` or `GroupNotStopped`): on HyperEVM the leg's USDC and its HYPE
    /// to the owner (`LocalExitPaid`, HYPE as token 0), each best-effort; on HyperCore, DEX 0's withdrawable
    /// USDC to the leg's own spot, which a later call sends on, and by CoreWriter `sendAsset` to the
    /// owner's spot the spot balances of USDC, HYPE and the three pinned stablecoins (`LocalExitSent`),
    /// each whole as read but spot USDC, sent by the unwind's rule for the first transfer fee, all
    /// recorded as one move. Counted when anything left or was sent.
    function localExit() external delegated nonReentrant {
        _localExitGate();
        _syncUnwind();
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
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
        // DEX 0's withdrawable margin to spot, as the unwind moves it: no transfer fee there
        uint64 wd = HyperCore.tryWithdrawable(address(this));
        bool sent = wd != 0;
        if (sent) HyperCore.usdClassTransfer(wd, false);
        for (uint256 i; i <= PINNED; ++i) {
            // spot USDC, then the pinned tokens (HYPE and the three stablecoins)
            uint64 token = USDC_TOKEN;
            if (i != 0) (token,) = _pinned(i - 1);
            (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), token);
            if (!ok) continue;
            uint64 amount = total > hold ? total - hold : 0;
            if (i == 0) {
                _forgetLanded(s, amount);
                uint64 read = amount;
                amount = _spotUsdcSend(s, read);
                if (amount != 0) s.toEvmRead = read;
            }
            if (amount == 0) continue;
            HyperCore.sendAsset(to, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, token, amount);
            emit LocalExitSent(token, amount);
            sent = true;
        }
        if (sent) _moved(HyperCore.tryL1BlockNumber());
        if (paid || sent) ++TransferStore.get().opCount;
    }

    // ── Circle's mints ───────────────────────────────────────────────────────────────────────────────

    /// Anyone, in every state: a Circle mint bound to the leg, completed and counted.
    function receiveMint(bytes calldata message, bytes calldata attestation) external delegated nonReentrant {
        _receiveMint(message, attestation);
    }

    // ── the keyless referral ─────────────────────────────────────────────────────────────────────────

    /// The execution key, in one transaction: a new attempt's agent derived here and approved under
    /// `dltx-referral` (CoreWriter 9). Its nonce is this block's time in ms, its expiry ten minutes later;
    /// its `s` is this leg's for the attempt and the key's `salt`, so every attempt has its own agent and
    /// no one knows it before the key's transaction is seen. That narrows the race to claim it first on
    /// HyperCore, but does not close it: the agent is public once the transaction is seen, before HyperCore
    /// processes the approval, so a watcher may still try; it costs at most the attempt, never money, and
    /// the key has three. The code is the registry's `referralCode`, read once per attempt and checked
    /// again by `ReferralCode`'s rule: a read that fails, no code, or a code the rule refuses is
    /// `NoReferralCode`, and nothing is recorded or sent. The attempt records its code, so a code changed
    /// later reaches only the next attempt. Anyone may then submit the signed `setReferrer {code}` that
    /// `referralAttempt` rebuilds; whether HyperCore took the approval and the code is read on
    /// Hyperliquid, never here. Only if the owner opted in, at most 3 attempts, only once HyperCore knows
    /// the account, and only before the leg's first order of any kind (perp or spot, by the key or by an
    /// unwind: `ordered`), never again after it.
    function prepareAndApproveReferral(bytes32 salt)
        external
        delegated
        onlyExecution
        nonReentrant
        returns (uint256 attempt, address agent)
    {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        if (!s.referral) revert ReferralNotOffered();
        if (s.ordered || block.timestamp > (type(uint64).max - REFERRAL_EXPIRY_MS) / 1000) revert ReferralClosed();
        attempt = s.referralAttempts.length;
        if (attempt >= MAX_REFERRAL_ATTEMPTS) revert ReferralAttemptsUsed();
        if (!HyperCore.coreUserExists(address(this))) revert NoCoreAccount();
        bytes32 code = _readReferralCode();
        uint64 nonce = uint64(block.timestamp) * 1000;
        uint64 expiresAfter = nonce + REFERRAL_EXPIRY_MS;
        bytes32 sig = KeylessReferral.sOf(block.chainid, address(this), attempt, salt);
        agent = KeylessReferral.agentOf(KeylessReferral.digest(code, nonce, expiresAfter), sig);
        s.referralAttempts.push(HyperliquidStore.ReferralAttempt(agent, nonce, expiresAfter, sig, code));
        emit ReferralApprovalSubmitted(attempt, agent, nonce, expiresAfter, sig, code);
        HyperCore.approveReferralAgent(agent);
    }

    /// The registry's referral code, by a bounded read (`LowGas` when the caller left too little gas for
    /// it); `NoReferralCode` when the read fails or answers a code `ReferralCode`'s rule refuses, zero
    /// among them.
    function _readReferralCode() internal view returns (bytes32 code) {
        if (gasleft() < RegistryReads.FLOOR) revert RegistryReads.LowGas();
        (bool ok, uint256 w) = RegistryReads.word(address(_registry()), IRegistry.referralCode.selector, 0, 4);
        code = bytes32(w);
        if (!ok || !ReferralCode.isValid(code)) revert NoReferralCode();
    }

    /// How many referral attempts were made.
    function referralAttempts() external view delegated returns (uint256) {
        return HyperliquidStore.get().referralAttempts.length;
    }

    /// Attempt `i`: its agent, and what its signed action is built from: the code read for it (ASCII,
    /// left-aligned, zero-padded), no vault, the signature `(r, s, 27)` with the construction's fixed `r`.
    function referralAttempt(uint256 i)
        external
        view
        delegated
        returns (address agent, uint64 nonce, uint64 expiresAfter, bytes32 s, bytes32 code)
    {
        HyperliquidStore.ReferralAttempt storage a = HyperliquidStore.get().referralAttempts[i];
        return (a.agent, a.nonce, a.expiresAfter, a.s, a.code);
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────
    // `toMargin`, `fromMargin` and `prime` move money between HyperEVM and HyperCore: each records HyperCore's
    // block, which the leg's settlement waits on. `fromMargin` and `prime` are refused while HyperCore's
    // clock can't be read; `toMargin`, which protects a position, still goes.

    /// Circle's `deposit(amount, 0)`: the leg's USDC into its perp margin (creates the account), then the
    /// account set to the standard mode (CoreWriter 16; every deposit sends it again, a no-op once in
    /// that mode): in a unified one spot's USDC would hold the perp's margin, so the leg's valuation would
    /// count it twice and `fromMargin` would skip its cap. With HyperCore's clock unreadable it still goes,
    /// recorded as never settling until a later move is timed or, once the leg unwinds, its step reads the
    /// clock again. Money in, it is never counted in flight; with the clock read, it times a reduction
    /// sent while it was not.
    function toMargin(uint256 amount) external delegated onlyExecution nonReentrant counted {
        IERC20(USDC).approve(CORE_DEPOSIT_WALLET, amount);
        ICoreDepositWallet(CORE_DEPOSIT_WALLET).deposit(amount, 0);
        HyperCore.setStandardMode(address(this));
        uint64 l1 = HyperCore.tryL1BlockNumber();
        _moved(l1);
        _liveInFlight(l1);
    }

    /// Perp margin → spot (CoreWriter 7), then spot → this contract on HyperEVM (CoreWriter 13). `amount`
    /// in USDC's 6 decimals. Needs HYPE on spot for the second.
    ///
    /// 7 moves only `debit`, what spot's available USDC lacks (a retry after a 13 dropped for lack of
    /// HYPE takes nothing twice), under the cap after it at the mark AND at the oracle with what is in
    /// flight counted, and joins what is in flight. `debit` 0 sends 13 alone, spot to the leg itself, no
    /// margin out: no cap, nothing in flight, so stranded money always comes back.
    function fromMargin(uint64 amount) external delegated onlyExecution nonReentrant counted {
        uint64 l1 = HyperCore.l1BlockNumber();
        uint64 spot = HyperCore.spotAvailable(address(this), USDC_TOKEN) / 100;
        uint64 debit = amount > spot ? amount - spot : 0;
        if (debit != 0) {
            _releaseCap(debit, l1);
            HyperCore.usdClassTransfer(debit, false);
        } else {
            _liveInFlight(l1);
        }
        HyperCore.sendAsset(USDC_SYSTEM, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, USDC_TOKEN, amount * 100);
        _moved(l1);
    }

    /// `fromMargin`'s cap, `debit` out of perp margin, with what is in flight counted (`_capAfter`, no
    /// order). The debit then joins what is in flight, at HyperCore's block `l1`.
    function _releaseCap(uint64 debit, uint64 l1) internal {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        uint32 p = s.perp;
        HyperliquidStore.InFlight storage f = _liveInFlight(l1);
        (bool ok, HyperCore.MarginSummary memory ms) = HyperCore.marginSummary(0, address(this));
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_MARGIN_SUMMARY);
        int256 szi = HyperCore.position(address(this), p).szi;
        uint64 m = HyperCore.markPx(p);
        uint64 o = HyperCore.oraclePx(p);
        if (m == 0 || o == 0) revert HyperCore.PrecompileFailed(m == 0 ? HyperCore.PX_MARK : HyperCore.PX_ORACLE);
        _capAfter(f, ms.ntlPos, ms.accountValue, szi, m, o, 0, 0, debit, s.maxLeverageX100);
        _addRisk(f, 0, 0, false, debit, l1);
    }

    /// Pays the account's first outgoing USDC transfer fee (~1 USDC, in USDC), which `fromMargin` can't on
    /// a fresh account (spot then holds only its amount, and the send is dropped silently): 1.2 USDC of
    /// perp margin → spot (CoreWriter 7), then 0.05 USDC spot → this contract on HyperEVM (CoreWriter 13),
    /// so amount and fee fit. Needs HYPE on spot. Only while DEX 0 is flat and nothing is in flight
    /// (`InFlight`), its margin then joining what is: unbounded, its 1.2 USDC each time would lever the
    /// account.
    function prime() external delegated onlyExecution nonReentrant counted {
        (bool ok, HyperCore.MarginSummary memory ms) = HyperCore.marginSummary(0, address(this));
        if (!ok) revert HyperCore.PrecompileFailed(HyperCore.PX_MARGIN_SUMMARY);
        if (ms.ntlPos != 0) revert NotFlat();
        uint64 l1 = HyperCore.l1BlockNumber();
        HyperliquidStore.InFlight storage f = _liveInFlight(l1);
        if (f.l1At != 0 || f.cutL1At != 0) revert InFlight();
        _addRisk(f, 0, 0, false, PRIME_MARGIN, l1);
        HyperCore.usdClassTransfer(PRIME_MARGIN, false);
        HyperCore.sendAsset(USDC_SYSTEM, HyperCore.SPOT_DEX, HyperCore.SPOT_DEX, USDC_TOKEN, PRIME_SEND);
        _moved(l1);
    }
}
