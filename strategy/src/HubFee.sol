// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HubFeeStore, HubState} from "./HubState.sol";
import {ControlStore, MemberState} from "./MemberState.sol";
import {IHubValue} from "./interfaces/IHub.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {FeeMath} from "./lib/FeeMath.sol";
import {MAX_MEMBERS, MemberTypes, Profile, Profiles} from "./Types.sol";

/*
 * The hub's FEE MODULE: the fees charged on the strategy's value, the payouts, the execution key's
 * sends to the legs and the profile's price pins, run only by DELEGATECALL from a hub (its fallback, its
 * own `send`, or its own call at its creation), in the hub's storage. Called directly, or through a hub
 * never initialised, every function refuses (`delegated`). The value a charge counts is the value
 * module's, asked of the hub itself (`valuation`): see there what it is and when it is refused.
 *
 * WHERE FEES GO. Every fee is paid to DLTX's fee address as the hub's registry names it at the payment,
 * and nowhere else; with none, the fee waits. A fee whose transfer is refused is set aside in the hub,
 * outside the value, and paid later to that same address by anyone (`claimFee`). The owner's money is
 * paid only to the owner. No argument of any function here names a recipient.
 *
 * THE FEE, one only, within a cap compiled here: the PERFORMANCE fee, a rate (at most
 * `FeeMath.MAX_FEE_BP`) of the profit above the high-water mark, by two ways only: the periodic charge
 * (`crystallize`, at most once a day, the profit one charge counts capped on the mark: 0.5 % a day, over
 * at most 7 days, so no report can make a charge larger than that cap), and every payout to the owner, on
 * its part above the mark, at once (`_payGross`: hub facts only, so profit never leaves with its fee owed
 * and the mark is never below 0). The owner signs the starting rate. The
 * registry's admin key may set it within its cap; a change applies forward only. A cut applies at once.
 * A raise is due at once: it applies from the first charge on a value whose snapshot is in a later block
 * than the raise and that leaves no profit earned before it uncharged; a stop before then discards it.
 *
 * CAPITAL ONLY AS THE HUB SEES IT. Every charge first takes in as capital what reached the hub outside its
 * counted moves, and the value module's views count it the same way, so money sent to the hub never shows
 * as profit. Money that reaches any other member of the strategy is the strategy's cash: profit above the
 * mark. No report moves the mark.
 */
contract HubFee is HubState {
    /// A collect paid `amount` of profit to the owner (its `Payout` beside it).
    event Collected(uint256 amount);

    /// The owner's payout settings say compound.
    error NotCollecting();
    /// Above the profit net of every fee charged and owed.
    error AboveProfit();

    constructor(address usdc) MemberState(usdc, MemberTypes.HUB) {}

    // ── the profile ──────────────────────────────────────────────────────────────────────────────────

    /// The hub's own call, once, at its creation, with the profile's data:
    /// its pins and sections as the hub takes them (`_takeProfile`; a creation never waits for a feed, so
    /// their freshness is not read). The price pins are stored, and the profile's registry entry id with
    /// them; only the owner's profile switch replaces them.
    function initProfile(bytes calldata profile) external delegated {
        _takeProfile(abi.decode(profile, (Profile)), Profiles.entryId(profile));
    }

    // ── the fees set aside ───────────────────────────────────────────────────────────────────────────

    /// Anyone: the fees set aside, to the fee address the registry names now; nothing when there is none
    /// or the transfer is refused.
    function claimFee() external delegated nonReentrant {
        _claimFee();
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// USDC to leg `k`, once it is ready: never the fees set aside; Circle's fee
    /// charged to the hub's 24-hour fee budget, a share of its USDC before the send.
    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external delegated onlyExecution nonReentrant {
        _sync();
        if (amount > _free()) revert NeedUsdc();
        uint256 held = IERC20(USDC).balanceOf(address(this));
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        uint256 fee = _send(k, amount, fast, maxFee, f.fastFeeCapBp);
        _chargeFee(fee, held, f.feeBudgetBp);
    }

    /// Charges the performance fee on the profit above the mark, at most once a day, capped. Refused with
    /// the value's reason, `TooSoon`, or `NeedUsdc`; with no fee address it waits.
    function crystallize(uint80[] calldata rounds) external delegated onlyExecution nonReentrant {
        _sync();
        if (block.timestamp < uint256(HubFeeStore.get().lastFeeAt) + FeeMath.MIN_FEE_INTERVAL) revert TooSoon();
        (bool ok, int256 v, bytes4 why, uint64[MAX_MEMBERS - 1] memory seqs) = _value(rounds);
        if (!ok) _revert(why);
        why = _charge(v, seqs);
        if (why != 0) emit FeeDeferred(why);
    }

    /// `amount` leaves the hub to the owner, its account on this chain, and to no one else: the gross, its
    /// part above the mark paying the performance fee at once (`_payGross`). Hub facts only: no value.
    function payout(uint256 amount) external delegated onlyExecution nonReentrant {
        _sync();
        if (amount > _free()) revert NeedUsdc();
        _payGross(amount);
    }

    /// In collect mode only (`NotCollecting`): `amount` of profit to the owner, its account on this
    /// chain, and to no one else, never 0 (`ZeroAmount`), fee-free, and only from the profit already
    /// charged and not yet collected (`collectable`); above it it is refused (`AboveProfit`). It reads no
    /// value: a valuation becomes profit only through the capped, daily charge. That profit is as the
    /// charge recognised it, so a forged report can make some of it fictitious, at most the cap: its
    /// collect returns that much of the owner's own capital to the owner, no fee added.
    function collect(uint256 amount) external delegated onlyExecution nonReentrant {
        _sync();
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        if (!f.collect) revert NotCollecting();
        if (amount == 0) revert ZeroAmount();
        if (amount > f.collectable) revert AboveProfit();
        if (amount > _free()) revert NeedUsdc();
        f.collectable -= amount;
        _paySplit(amount, amount);
        emit Collected(amount);
    }

    /// The capped charge; returns why it deferred (no fee address), 0 otherwise. A raise waiting
    /// (`pendingFeeRateBp`) takes effect after a charge on a snapshot taken strictly after it was set, in a
    /// later block (a usable value's reports are observed after its snapshot, so the whole value is from
    /// after the raise; a snapshot from the raise's own block may precede it and miss money that arrived
    /// between them), that leaves no profit earned before it above the mark: none above it, or all of it
    /// counted (not capped). While a raise waits, or at a rate of 0, a charge whose fee is 0 still counts
    /// its capped profit (the mark and the time of the last fee move, `FeeCharged` with a fee of 0), so a
    /// dust fee never holds the raise and collect has profit to pay; otherwise a fee that rounds to 0
    /// counts nothing. A cap of 0 (a mark at 0) counts nothing, so the raise waits until the mark is above
    /// 0 again or the unwind discards it; after a deferral it waits on. What it counts, net of its fee,
    /// becomes collectable.
    function _charge(int256 v, uint64[MAX_MEMBERS - 1] memory seqs) internal returns (bytes4) {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        int256 before = f.mark;
        (uint256 profit, uint256 fee) = FeeMath.charge(v, before, f.lastFeeAt, block.timestamp, f.feeRateBp);
        uint16 next = f.pendingFeeRateBp;
        // a value from after the raise only: its snapshot, and so its every report, strictly after it
        bool switching =
            next != 0 && (v <= before || profit == uint256(v - before)) && f.snapshotAt > f.pendingFeeRateAt;
        if (fee != 0 || (profit != 0 && (next != 0 || f.feeRateBp == 0))) {
            if (fee != 0) {
                address to = _readFeeAddress();
                if (to == address(0)) return NoFeeAddress.selector;
                if (_free() < fee) revert NeedUsdc();
                _payFee(to, fee);
            }
            f.mark = FeeMath.markAfter(before, profit, fee);
            f.collectable += profit - fee; // charged, so collectable fee-free
            f.lastFeeAt = uint64(block.timestamp);
            emit FeeCharged(v, before, profit, fee, f.mark, f.feeRateBp, f.snapshotAt, seqs);
        }
        if (switching) {
            emit FeeRateSet(f.feeRateBp, next, address(this));
            (f.feeRateBp, f.pendingFeeRateBp) = (next, 0);
        }
        return 0;
    }

    // ── the rates ────────────────────────────────────────────────────────────────────────────────────

    /// The admin key of the hub's registry sets the performance fee's rate anywhere from 0 to
    /// `FeeMath.MAX_FEE_BP` (`BadRate` above), whatever the owner signed (the signed rate is only the
    /// starting one); a raise never touches profit already earned. A cut, or the current rate again,
    /// applies at once to every profit not yet charged, the unwind's payouts still to come included, and
    /// clears a raise waiting. A raise outside the unwind is due at once (`pendingFeeRateBp`, replacing
    /// one waiting, set now): it waits only for a charge on a valuation whose snapshot is strictly after it
    /// that leaves no earlier profit uncharged, and applies from there. A raise while unwinding is refused
    /// (`BadRate`): the unwind pays at most the rate in force when it began, and a stop discards a raise
    /// waiting.
    function setFeeRate(uint16 newBp) external delegated nonReentrant {
        if (msg.sender != _registry().admin()) revert NotAllowed();
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        if (newBp > FeeMath.MAX_FEE_BP || (ControlStore.get().unwinding && newBp > f.feeRateBp)) revert BadRate();
        if (newBp > f.feeRateBp) {
            (f.pendingFeeRateBp, f.pendingFeeRateAt) = (newBp, uint64(block.timestamp));
            emit FeeRatePending(f.feeRateBp, newBp, msg.sender);
            return;
        }
        if (f.pendingFeeRateBp != 0) f.pendingFeeRateBp = 0;
        // every later charge and payout takes it (each payout's fee was taken at its own payout)
        emit FeeRateSet(f.feeRateBp, newBp, msg.sender);
        f.feeRateBp = newBp;
    }

    /// The value, or why not, as the value module forms it (`valuation`), asked of this hub.
    function _value(uint80[] calldata rounds) internal view returns (bool, int256, bytes4, uint64[MAX_MEMBERS - 1] memory) {
        return IHubValue(address(this)).valuation(rounds);
    }
}
