// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCore} from "./lib/HyperCore.sol";
import {RouteMath} from "./lib/RouteMath.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {MemberTypes} from "./Types.sol";

/// The Hyperliquid leg's modules, each with its code hash.
struct HyperliquidModules {
    address route;
    bytes32 routeHash;
    address unwind;
    bytes32 unwindHash;
    address margin;
    bytes32 marginHash;
    address owner;
    bytes32 ownerHash;
}

/// The Hyperliquid leg's own state: the short's part of its profile, the owner's bounds and opt-ins, the
/// actions in flight and the growth budget, the unwind's counters, the pacing of its actions and the
/// keyless referral's attempts.
library HyperliquidStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.hyperliquid")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0xc129cd89bc6ab640c400fa22e52132fc2a909a57a98ed840a6b5e32cd7759200;

    /// @custom:storage-location erc7201:dltx.strategy.hyperliquid
    struct HyperliquidLayout {
        // the short's section of the profile, fixed at creation
        uint32 perp; // its DEX 0 perp
        bytes32 asset; // the short's id in a report
        uint8 szDecimals; // the perp's size decimals, as the profile states them
        // the owner's bounds
        uint16 orderBoundBp; // the widest any automatic order may stray from its reference, bp
        uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
        uint16 feeBudgetBp; // the most Circle's fees may take in any 24 hours, bp of the value before
        uint8 side; // the leg's position on its perp (`Sides`)
        uint16 maxLeverageX100; // the most leverage the account may carry, × 100
        uint16 growBoundBp; // the band, around the stricter price, within which an order may grow
        uint16 reduceBoundBp; // the band, around both prices, within which an order may reduce
        bool referral; // the owner's opt-in to the keyless referral
        bool ordered; // an order was ever sent (CoreWriter 1, any market, by any path); never cleared
        // the growth: what was sent and HyperCore may not show yet, and the 24-hour budget
        InFlight inFlight;
        uint64 growLeft; // what is left of the bucket, USD × 1e6
        uint64 growAt; // when it was last taken from; 0: full
        bytes32 profile; // the profile's registry entry id, fixed at creation
        // the unwind
        uint8 purchases; // HYPE purchases in the current unwind
        uint64 toEvmRead; // the spot USDC read at this unwind's last spot USDC send (home, or the local exit's), Core wei
        mapping(bytes32 => uint256) lastSent; // a paced action's last block, by its kind and its subject
        uint64 purchasesFor; // the unwind `purchases` counts in, by its start (`unwindStartedAt`)
        uint40 closeFrom; // the unwind's first close sent: the close's band widens from it; 0 none yet
        uint40 spotFrom; // the unwind's first spot order sent: the spot band widens from it; 0 none yet
        uint32 purchasesStep; // the spot band's step `purchases` counts in
        bool ended; // the unwind `purchasesFor` names has ended: the next, even in the same second, is new
        uint64 moveL1; // HyperCore's block at the latest move of money between HyperEVM and HyperCore
        Offer[4] offers; // each pinned token's offers at the widest band, in this unwind
        ReferralAttempt[] referralAttempts; // the keyless referral's attempts, in order: at most 3
    }

    /// What the leg sent HyperCore that the precompiles may not show yet, in two halves, each on its own
    /// clock: the leverage-raising actions (growth orders, margin out, `prime`) and the reductions. Sizes
    /// in size steps, limits in the mark's unit, the debit in the account value's unit (USD × 1e6),
    /// clocks in HyperCore's blocks.
    struct InFlight {
        uint64 steps; // the growth orders' size steps
        uint64 px; // their worst limit: the lowest for a sale, the highest for a buy
        uint64 debit; // the margin taken out of the perp account
        uint64 l1At; // HyperCore's block at the latest leverage-raising action; 0 none
        uint64 cutSteps; // the reductions' size steps
        uint64 cutPx; // their worst limit, on the other side
        uint64 cutL1At; // HyperCore's block at the latest reduction (max: not yet timed); 0 none
    }

    /// A keyless referral attempt: its agent, the nonce and expiry of the one action it signs, its
    /// signature's `s`, and the referral code that action sets (ASCII, left-aligned, zero-padded).
    struct ReferralAttempt {
        address agent;
        uint64 nonce;
        uint64 expiresAfter;
        bytes32 s;
        bytes32 code;
    }

    /// A pinned token's offers at the widest band in one unwind: the first's time and available balance,
    /// the last's time, how many.
    struct Offer {
        uint40 firstAt;
        uint40 lastAt;
        uint64 firstBalance;
        uint8 count;
    }

    function get() internal pure returns (HyperliquidLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/*
 * The HYPERLIQUID LEG's constants, immutables and shared internals: inherited by the leg (`HyperliquidLeg`, whose
 * header states what the leg is and the rules it trades by) and by its modules, which run by
 * DELEGATECALL in the leg's storage. Its state is `HyperliquidStore`.
 */
abstract contract HyperliquidLegState is MemberTransport {
    // ── pinned on HyperEVM ───────────────────────────────────────────────────────────────────────────
    address internal constant HYPEREVM_USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    /// HyperEVM HYPE sent here credits the sender's HyperCore spot; HyperCore HYPE comes back from it.
    address internal constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    /// HyperCore USDC sent here (spot → spot) returns Circle USDC to the sender on HyperEVM.
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint64 internal constant USDC_TOKEN = 0;
    uint64 internal constant HYPE_TOKEN = 150;
    uint32 internal constant HYPE_SPOT = 107; // the HYPE/USDC spot market
    uint32 internal constant HYPE_PERP = 159; // the HYPE perp's validator oracle prices HYPE spot
    uint32 internal constant SPOT_ASSET_OFFSET = 10_000;
    /// The pinned tokens: HYPE by its perp's oracle, and three USD stablecoins at 1 USD. All: szDecimals 2,
    /// weiDecimals 8.
    uint256 internal constant PINNED = 4;
    uint64 internal constant STEP_WEI = 1e6; // one size step (0.01) of a pinned token, in its wei (8 dp)

    // ── the route's compiled bounds ──────────────────────────────────────────────────────────────────
    uint16 internal constant MIN_BOUND_BP = 30;
    uint16 internal constant MAX_ORDER_BOUND_BP = 1_000;
    uint16 internal constant MAX_FAST_FEE_CAP_BP = 50;
    uint16 internal constant MAX_FEE_BUDGET_BP = 500;
    uint16 internal constant MIN_BAND_BP = 10;
    uint16 internal constant MAX_LEVERAGE_X100 = 2_000; // 20x
    /// Growth waits while the mark and the oracle are more than this apart, of the mark
    uint256 internal constant MARK_SLACK_BP = 20;
    /// A growth order is at most this share of the cap, in hundredths
    uint256 internal constant MAX_ORDER_X100 = 25;
    /// Hyperliquid's $10 order minimum, USD × 1e6, and in Core wei of USDC (8 dp)
    uint256 internal constant MIN_ORDER_USD = 10e6;
    uint64 internal constant SALE_MIN_USDC = 10e8;
    /// The growth budget refills one cap over this
    uint256 internal constant GROW_REFILL = 24 hours;
    /// HyperCore blocks an action sent through CoreWriter is counted in flight for: ten times the 26
    /// blocks between an action and HyperCore applying it
    uint64 internal constant SETTLE_L1_BLOCKS = 260;

    // ── HyperCore's transfers and the unwind ─────────────────────────────────────────────────────────
    uint256 internal constant PACING_BLOCKS = 20;
    uint8 internal constant MAX_PURCHASES = 3;
    /// HYPE kept on spot for the transfers' fee: above the 0.00016 HYPE a transfer costs at 1 gwei. Core
    /// wei, 8 dp. The least: `_hypeReserve` raises it with HyperEVM's base fee.
    uint64 internal constant HYPE_FEE_RESERVE = 20_000;
    uint256 internal constant HYPE_FEE_GAS = 200_000;
    /// What a spot → HyperEVM send leaves on spot for the account's first outgoing USDC transfer fee,
    /// charged in USDC on top of the amount (about 1 USDC); an action that can't pay it is dropped
    /// silently. Core wei, 8 dp.
    uint64 internal constant FEE_ALLOWANCE = 105_000_000;
    /// An account value under this is dust: 0.01 USD (USD × 1e6).
    int64 internal constant DUST_VALUE = 10_000;
    /// USDC under this, on HyperEVM or on spot, neither holds the leg unsettled nor is moved by the
    /// unwind: 1 USDC (6 dp). So a stranger holds the unwind open only by giving the leg at least this
    /// each time, which becomes the owner's.
    uint256 internal constant RESIDUE_USDC = 1e6;
    /// The unwind's band widens by its base every this long, to at most `UNWIND_MAX_BAND_BP`.
    uint256 internal constant UNWIND_WIDEN_EVERY = 6 hours;
    uint16 internal constant UNWIND_MAX_BAND_BP = 1_000;
    /// HyperEVM blocks a move between HyperEVM and HyperCore is held unsettled for.
    uint64 internal constant SETTLE_BLOCKS = 3;
    /// HyperCore blocks a move between HyperEVM and HyperCore is held unsettled for: about twice the 26
    /// between an action and HyperCore applying it.
    uint64 internal constant MOVE_L1_BLOCKS = 50;

    // ── the keyless referral ─────────────────────────────────────────────────────────────────────────
    /// The most referral attempts in the leg's life.
    uint256 internal constant MAX_REFERRAL_ATTEMPTS = 3;
    /// How long a referral's signed action stays valid, ms: ten minutes.
    uint64 internal constant REFERRAL_EXPIRY_MS = 600_000;

    // kinds of paced actions
    uint8 internal constant K_CLOSE = 2;
    uint8 internal constant K_MARGIN = 3;
    uint8 internal constant K_BUY = 5;
    uint8 internal constant K_TO_EVM = 6;
    uint8 internal constant K_SELL = 7;

    /// The hash of the deployment this code was built from: a leg accepts only modules of its own.
    bytes32 public immutable DEPLOYMENT;

    /// The route's order as sent: its client id, side, size (1e-8) and limit (1e8)
    event RouteOrder(uint128 indexed cloid, bool isBuy, uint64 sz, uint64 limit, bool reduceOnly);
    /// A pinned token's sale as sent: the token's index, its size (its wei) and limit (1e8)
    event ResidueSale(uint256 indexed token, uint64 sz, uint64 limit);
    /// The local exit sent HyperCore a `sendAsset` of `amount` of `token` (its wei) to the owner's own
    /// HyperCore account: sent, not known to have landed.
    event LocalExitSent(uint64 token, uint64 amount);
    /// A keyless referral agent approved under `dltx-referral` (CoreWriter 9) as sent: submitted, not
    /// known to have landed. Its one signed action: `setReferrer {code}` at `nonce`, valid until
    /// `expiresAfter` (ms), signed `(r, s, 27)` with the construction's fixed `r`; `code` ASCII,
    /// left-aligned, zero-padded.
    event ReferralApprovalSubmitted(
        uint256 indexed attempt, address indexed agent, uint64 nonce, uint64 expiresAfter, bytes32 s, bytes32 code
    );

    error BadDeployment();
    error BadParams();
    error BadAsset();
    error TooEarly();
    error NotGrowth();
    error CapExceeded();
    error OrderTooLarge();
    error BelowMinimum();
    error MarkOracleGap();
    error GrowthBudget();
    error Isolated();
    error InFlight();
    error NotFlat();
    error ReferralNotOffered();
    error ReferralClosed();
    error ReferralAttemptsUsed();
    error NoReferralCode();
    error NoCoreAccount();

    /// `usdc`: this chain's USDC, which must be HyperEVM's (Circle's deposit wallet and HyperCore's
    /// system address move only it).
    constructor(address usdc) {
        if (usdc != HYPEREVM_USDC) revert BadDeployment();
        DEPLOYMENT = keccak256(abi.encode(MemberTypes.HYPERCORE, usdc));
    }

    // ── shared internals ─────────────────────────────────────────────────────────────────────────────

    /// Every order the leg sends, on its perp or on spot, by the key or by the unwind: an IOC through
    /// CoreWriter 1, recorded for good as the leg's having ordered (the keyless referral is never prepared
    /// after it).
    function _orderIoc(uint32 asset, bool isBuy, uint64 px, uint64 sz, bool reduceOnly, uint128 cloid) internal {
        HyperliquidStore.get().ordered = true;
        HyperCore.orderIoc(asset, isBuy, px, sz, reduceOnly, cloid);
    }

    /// The leverage cap, `notional ≤ L × equity` (`lev` = L × 100): below zero equity, no room; at zero,
    /// none but for nothing (a flat account may release its last dollar; growth always adds notional).
    function _cap(uint256 notional, int256 equity, uint256 lev) internal pure {
        if (equity < 0 || notional * 100 > lev * uint256(equity)) revert CapExceeded();
    }

    /// The leverage cap after an action, with what is in flight counted (`S` its growth steps, `C` its
    /// cost): `st` growth steps more at the limit `px` (`w` their worst fill, `RouteMath.worstFill`) and
    /// `debit` out of the perp margin. At the mark, `ntlPos + (S + st) × M ≤ L × (accountValue − debit −
    /// C_M − w_M)` (every DEX 0 position); at the oracle, `(|szi| + S + st) × O ≤ L × (E_O − debit − C_O −
    /// w_O)`, the equity re-valued there (`E_O = accountValue + szi × (O − M)`), so a depressed mark can't
    /// make room.
    function _capAfter(
        HyperliquidStore.InFlight storage f,
        uint256 ntlPos,
        int256 av,
        int256 szi,
        uint64 m,
        uint64 o,
        uint64 st,
        uint64 px,
        uint64 debit,
        uint256 lev
    ) internal view {
        int256 left = av - int256(uint256(debit));
        _cap(
            ntlPos + RouteMath.notional(f.steps, m) + RouteMath.notional(st, m),
            left - int256(_inFlightCost(f, m)) - int256(RouteMath.worstFill(st, m, px)),
            lev
        );
        _cap(
            (uint256(szi < 0 ? -szi : szi) + f.steps + st) * o,
            left + szi * (int256(uint256(o)) - int256(uint256(m))) - int256(_inFlightCost(f, o))
                - int256(RouteMath.worstFill(st, o, px)),
            lev
        );
    }

    // ── actions in flight ────────────────────────────────────────────────────────────────────────────
    // HyperCore applies a CoreWriter action after its HyperEVM block, the precompiles showing the account
    // before it meanwhile. So the leg remembers what it sent and counts it at its worst in every cap check:
    // an action not yet applied is counted once, one already applied twice (the reading shows it too),
    // which is only stricter. A half is forgotten once HyperCore's own clock has run `SETTLE_L1_BLOCKS`
    // past its latest action, every action in it sent at or before that one; a stalled HyperCore keeps
    // it. `toMargin`, money in, is never counted: a reading without it only understates the equity.

    /// The record as an action at HyperCore's block `now_` sees it, each expired half cleared; `now_` 0
    /// (unreadable) clears nothing. A reduction sent while the clock was unreadable is timed here, at the
    /// first block read since (at or after its send), by any action that reads the clock and goes.
    function _liveInFlight(uint64 now_) internal returns (HyperliquidStore.InFlight storage f) {
        f = HyperliquidStore.get().inFlight;
        if (now_ != 0 && f.cutL1At == type(uint64).max) f.cutL1At = now_;
        if (_expired(f.l1At, now_)) (f.steps, f.px, f.debit, f.l1At) = (0, 0, 0, 0);
        if (_expired(f.cutL1At, now_)) (f.cutSteps, f.cutPx, f.cutL1At) = (0, 0, 0);
    }

    /// Whether a half last added to at HyperCore's block `l1At` is past `SETTLE_L1_BLOCKS` at `now_`.
    function _expired(uint64 l1At, uint64 now_) internal pure returns (bool) {
        return l1At != 0 && now_ >= l1At && now_ - l1At >= SETTLE_L1_BLOCKS;
    }

    /// What the record can still cost the equity, valued at `ref` (the mark, or the oracle) read now: the
    /// debit, and every step in flight filled at the worst limit of its side with its fee
    /// (`RouteMath.worstFill`). An order not yet applied fills at the prices of the moment it is applied,
    /// never beyond its limit, so this bounds it whichever way the price moved since it was sent.
    function _inFlightCost(HyperliquidStore.InFlight storage f, uint64 ref) internal view returns (uint256) {
        return uint256(f.debit) + RouteMath.worstFill(f.steps, ref, f.px)
            + RouteMath.worstFill(f.cutSteps, ref, f.cutPx);
    }

    /// A leverage-raising action sent at HyperCore's block `now_`: `st` growth steps at the limit `px` on
    /// the side `isBuy` (none: 0), and `debit` out of the perp margin.
    function _addRisk(HyperliquidStore.InFlight storage f, uint64 st, uint64 px, bool isBuy, uint64 debit, uint64 now_)
        internal
    {
        if (st != 0) {
            f.px = f.steps == 0 ? px : _worse(f.px, px, isBuy);
            f.steps += st;
        }
        f.debit += debit;
        f.l1At = now_;
    }

    /// A reduction sent at HyperCore's block `now_` (0: unreadable, timed by the next action that reads
    /// the clock): `st` steps at the limit `px` on the side `isBuy`. Checked against nothing.
    function _addCut(HyperliquidStore.InFlight storage f, uint64 st, uint64 px, bool isBuy, uint64 now_) internal {
        f.cutPx = f.cutSteps == 0 ? px : _worse(f.cutPx, px, isBuy);
        f.cutSteps += st;
        f.cutL1At = now_ == 0 ? type(uint64).max : now_;
    }

    /// The worse of two limits for the side: the higher for a buy, the lower for a sale.
    function _worse(uint64 a, uint64 b, bool isBuy) internal pure returns (uint64) {
        return isBuy == (a > b) ? a : b;
    }

    /// A move of money between HyperEVM and HyperCore went: its HyperEVM block, and HyperCore's (`l1`),
    /// which the leg's settlement waits on; `l1` 0 (the clock unreadable) is recorded untimed, as the
    /// most a block can be.
    function _moved(uint64 l1) internal {
        TransferStore.get().lastMoveBlock = uint64(block.number);
        HyperliquidStore.get().moveL1 = l1 == 0 ? type(uint64).max : l1;
    }

    /// No position open: no position on the perp, no notional on DEX 0, nothing in flight (as `inFlight()`
    /// reads it). A summary that fails is not flat; a position that can't be read is none while DEX 0
    /// shows no notional.
    function _flatNow() internal view returns (bool) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        (bool ok, HyperCore.Position memory pos) = HyperCore.tryPosition(address(this), s.perp);
        (bool okm, HyperCore.MarginSummary memory m) = HyperCore.marginSummary(0, address(this));
        if (!okm || m.ntlPos != 0 || (ok && pos.szi != 0)) return false;
        HyperliquidStore.InFlight storage f = s.inFlight;
        (bool grow, bool cut,) = _liveNow(f);
        return ((f.steps | f.debit) == 0 || !grow) && (f.cutSteps == 0 || !cut);
    }

    /// The record as the next action would see it, read-only, at HyperCore's block read now: whether each
    /// half is still in flight (not past `SETTLE_L1_BLOCKS`), a reduction not yet timed read as timed now
    /// (`cutAt`, the reductions' block so read).
    function _liveNow(HyperliquidStore.InFlight storage f) internal view returns (bool grow, bool cut, uint64 cutAt) {
        uint64 now_ = HyperCore.tryL1BlockNumber();
        cutAt = f.cutL1At == type(uint64).max && now_ != 0 ? now_ : f.cutL1At;
        return (!_expired(f.l1At, now_), !_expired(cutAt, now_), cutAt);
    }

    /// No move of money between HyperEVM and HyperCore outstanding: none in the last `SETTLE_BLOCKS`
    /// HyperEVM blocks nor in the last `MOVE_L1_BLOCKS` of HyperCore's. A move recorded with HyperCore's
    /// clock unreadable (the most a block can be) is outstanding until a step times it, and so is any while
    /// the clock can't be read now.
    function _movesSettled() internal view returns (bool) {
        uint64 moved = TransferStore.get().lastMoveBlock;
        if (moved != 0 && block.number < uint256(moved) + SETTLE_BLOCKS) return false;
        uint64 sentAt = HyperliquidStore.get().moveL1;
        if (sentAt == 0) return true;
        uint64 l1 = HyperCore.tryL1BlockNumber();
        // in 256 bits: an untimed move (`type(uint64).max`) never passes
        return l1 != 0 && uint256(l1) >= uint256(sentAt) + MOVE_L1_BLOCKS;
    }

    /// Pacing: an action sent in the last 20 blocks is not sent again. Marks it sent when due.
    function _due(uint8 kind, uint64 a) internal returns (bool) {
        mapping(bytes32 => uint256) storage sent = HyperliquidStore.get().lastSent;
        bytes32 k = keccak256(abi.encode(kind, a));
        uint256 last = sent[k];
        if (last != 0 && block.number < last + PACING_BLOCKS) return false;
        sent[k] = block.number;
        return true;
    }

    /// The HYPE kept for a transfer's fee at this block's base fee (a fixed 0.0002 HYPE pays 200,000 gas
    /// at 1 gwei only; past it the transfer is dropped silently). Core wei.
    function _hypeReserve() internal view returns (uint64) {
        uint256 r = HYPE_FEE_GAS * block.basefee / 1e10; // wei (18 dp) to Core wei (8 dp)
        return r > HYPE_FEE_RESERVE ? uint64(r) : HYPE_FEE_RESERVE;
    }

    /// Pinned token `i`: its HyperCore token and its spot market against USDC.
    function _pinned(uint256 i) internal pure returns (uint64 token, uint32 spot) {
        if (i == 0) return (HYPE_TOKEN, HYPE_SPOT);
        if (i == 1) return (235, 150); // USDE/USDC
        if (i == 2) return (268, 166); // USDT0/USDC
        return (360, 230); // USDH/USDC
    }

    /// Pinned token `i`'s sale: HYPE above its fee reserve, a stablecoin whole, in whole size steps, IOC
    /// below its oracle (HYPE's perp; 1 USD for a stablecoin) by the spot band (`_spotBand`), paced 20
    /// blocks. Nothing is sent under Hyperliquid's $10 minimum, nor for HYPE whose oracle reads nothing,
    /// nor while the token's balance can't be read (`PrecompileFailed`). An offer at the widest band is
    /// recorded (`Offer`). Returns why nothing went: 0 sent, else the refusal's selector.
    function _sellPinned(uint256 i) internal returns (bytes4) {
        // once the leg exited locally its spot balances are the local exit's to send
        if (TransferStore.get().localExited) return NotAllowed.selector;
        _syncUnwind();
        (uint64 token, uint32 spot) = _pinned(i);
        // a balance that can't be read sends nothing, and the rest of a step goes on
        (bool ok, uint64 total, uint64 hold) = HyperCore.trySpotBalance(address(this), token);
        if (!ok) return HyperCore.PrecompileFailed.selector;
        uint64 avail = total > hold ? total - hold : 0;
        uint64 bal = avail;
        uint256 px = 1e8;
        if (i == 0) {
            uint64 reserve = _hypeReserve();
            bal = bal > reserve ? bal - reserve : 0;
            px = uint256(HyperCore.tryPx(HyperCore.PX_ORACLE, HYPE_PERP)) * 1e4; // the HYPE perp: szDecimals 2
        }
        uint16 band = _spotBand();
        uint64 limit = HyperCore.boundedPx(px, band, false, 6);
        uint64 steps = bal / STEP_WEI;
        if (uint256(steps) * limit / 100 < SALE_MIN_USDC) return BelowMinimum.selector;
        if (!_due(K_SELL, token)) return TooEarly.selector;
        _orderIoc(SPOT_ASSET_OFFSET + spot, false, limit, steps * STEP_WEI, false, 0);
        emit ResidueSale(i, steps * STEP_WEI, limit);
        _spotSent();
        if (band == UNWIND_MAX_BAND_BP && _permissionless()) {
            // a balance under the first offer's means part of it filled: the offers count afresh
            HyperliquidStore.Offer storage o = HyperliquidStore.get().offers[i];
            if (o.count == 0 || avail < o.firstBalance) {
                (o.firstAt, o.firstBalance, o.count) = (uint40(block.timestamp), avail, 0);
            }
            o.lastAt = uint40(block.timestamp);
            if (o.count < type(uint8).max) ++o.count;
        }
        return 0;
    }

    // ── the unwind's clocks ──────────────────────────────────────────────────────────────────────────

    /// While unwinding, a new unwind (by its start, or one begun after the last ended, in the same second
    /// too) resets the unwind's counters: its purchases, its clocks, its offers, its last send's read.
    function _syncUnwind() internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        if (!c.unwinding || (s.purchasesFor == c.unwindStartedAt && !s.ended)) return;
        s.purchasesFor = c.unwindStartedAt;
        (s.purchases, s.purchasesStep, s.closeFrom, s.spotFrom, s.ended, s.toEvmRead) = (0, 0, 0, 0, false, 0);
        delete s.offers;
    }

    /// Whether the counters are the current unwind's (or, once it ended, the last one's).
    function _current() internal view returns (bool) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        return s.purchasesFor == c.unwindStartedAt && !(c.unwinding && s.ended);
    }

    /// What a spot USDC send of the read `usdc` sends, home or by the local exit. The account's first
    /// outgoing transfer pays about 1 USDC on top, and one that can't is dropped silently: a read that has
    /// not fallen since the last send means it may have been, so this one leaves that fee's allowance on
    /// spot (what it keeps back goes whole later); a read under that allowance that has not changed since
    /// its own send sends nothing (`_dropped`). The caller records the read when it sends.
    function _spotUsdcSend(HyperliquidStore.HyperliquidLayout storage s, uint64 usdc) internal view returns (uint64) {
        if (_dropped(s, usdc)) return 0;
        uint64 last = s.toEvmRead;
        if (last != 0 && usdc >= last && usdc >= FEE_ALLOWANCE + uint64(DUST_USDC) * 100) return usdc - FEE_ALLOWANCE;
        return usdc;
    }

    /// Spot USDC `usdc`, under the first transfer's fee allowance, read exactly as when the last send of
    /// it went: an account that never paid that fee drops every send of such an amount, so it is not sent
    /// again and, once that send's settling is over, is quarantined. Any change of the read (a top-up to
    /// the allowance and above, which the next send keeps the fee back from) moves it again. The send's
    /// read is evidence in its own unwind only, and until a step or the unwind's end sees the read fall
    /// under it (the send landed), or a step moves margin to spot.
    function _dropped(HyperliquidStore.HyperliquidLayout storage s, uint64 usdc) internal view returns (bool) {
        return usdc != 0 && usdc == s.toEvmRead && usdc < FEE_ALLOWANCE + uint64(DUST_USDC) * 100 && _current();
    }

    /// Spot read at `usdc`, under the last send's read: that send landed, and its read is evidence for
    /// nothing later.
    function _forgetLanded(HyperliquidStore.HyperliquidLayout storage s, uint64 usdc) internal {
        if (usdc < s.toEvmRead) s.toEvmRead = 0;
    }

    /// Whole `UNWIND_WIDEN_EVERY` periods since `from` in the current unwind while anyone may act; else 0.
    function _steps(uint40 from) internal view returns (uint256) {
        if (from == 0 || !_permissionless() || !_current()) return 0;
        return (block.timestamp - from) / UNWIND_WIDEN_EVERY;
    }

    /// `base` widened by itself every `UNWIND_WIDEN_EVERY` since `from`, to at most `UNWIND_MAX_BAND_BP`.
    function _widened(uint256 base, uint40 from) internal view returns (uint16) {
        uint256 band = base * (1 + _steps(from));
        return uint16(band < UNWIND_MAX_BAND_BP ? band : UNWIND_MAX_BAND_BP);
    }

    /// The band of a sale or a purchase on spot: the owner's order bound, widened from the unwind's first
    /// spot order.
    function _spotBand() internal view returns (uint16) {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        return _widened(s.orderBoundBp, s.spotFrom);
    }

    /// A spot order went: while anyone may act, the spot band's clock starts at the unwind's first.
    function _spotSent() internal {
        HyperliquidStore.HyperliquidLayout storage s = HyperliquidStore.get();
        if (_permissionless() && s.spotFrom == 0) s.spotFrom = uint40(block.timestamp);
    }
}
