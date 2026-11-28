// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HubFeeStore, HubState, HubUnwindStore} from "./HubState.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";
import {IHubUnwind} from "./interfaces/IHub.sol";
import {ILeg} from "./interfaces/IMember.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {StrategyMessages} from "./lib/StrategyMessages.sol";
import {MemberTypes, StopBy} from "./Types.sol";

/*
 * The hub's UNWIND MODULE: how a strategy stops and how its owner's money comes home, run only by
 * DELEGATECALL from a hub (its fallback, or the hub's own call for a leg's stop and the escape hatch), in
 * the hub's storage. Called directly, or through a hub never initialised, every function refuses
 * (`delegated`).
 *
 * A STOP is always revoke and unwind, everywhere, whoever starts it: the owner (its Stop, through the
 * kernel, which refuses a hub already stopped), the escape hatch
 * once the registry stopped the run's group or failed to answer (`stopStopped`, anyone), or a leg that
 * stopped the current run or a later one (its call on this chain, its message from another). The hub then
 * tells every other leg: on this chain by a call, tried (a refusal is logged, and the unwind's steps stop
 * that leg again), on another by a fast message; a message Circle refuses is kept pending for `tellStop`
 * (anyone), never skipped, and a stop with less gas than its messages need reverts. A leg not yet revoked
 * stops the run it records, whatever run the hub names. A stop that changes nothing does nothing.
 *
 * THE UNWIND'S FIXED RULES: reduce only, no growth; every dollar goes to the hub, then to the owner; the
 * hub's free USDC first repays what each leg states it owes, on any chain (on this chain read now, on
 * another by its latest report, less what is already on its way to it), and the rest goes to the owner,
 * DLTX's fee taken on the way. Anyone may drive it (`unwindStep`), as often as needed; each route and the
 * settlement run alone, so one failing rolls back alone and is logged. The execution key may not act
 * while it lasts.
 *
 * THE UNWIND'S FEE: each settlement is a payout (`_payGross`): the cash up to the mark fee-free, the
 * part above it paying the performance fee at the rate in force (a raise waiting is discarded at the
 * stop), so capital that arrives during the unwind raises the mark and comes back fee-free. No
 * valuation, no price, no report. With no fee address (or a registry
 * that fails to name one) the fee is forgiven: the owner keeps it.
 *
 * NO SETTLEMENT PAYS A DEBT'S CASH. Each settlement keeps at the hub what the legs still need to repay
 * their debts: a leg on this chain what it owed at its latest reading the unwind took (a reading that
 * fails keeps the last one), less what the unwind then sent it; a leg on another chain its latest
 * report's debt less what is already on its way to it. A route that fails (Circle paused, a transfer
 * refused) leaves that cash where the next step retries it. The owner may release what is kept
 * (`releaseDebtReserve`): the next settlement then pays it, no leg declared settled.
 *
 * IT CLEARS ITSELF once the strategy is settled (nothing but dust in the hub, every leg settled, nothing
 * in flight; residue quarantined as unsellable does not hold it): the unwind and the run end, and the stop
 * stays until the owner allows execution again. Late arrivals after that go home by `payHome` (anyone),
 * as a payout (fee-free within the mark, its part above it paying the performance fee): residue
 * quarantined at the end, once sold and home, goes the same way.
 */
contract HubUnwind is HubState, IHubUnwind {
    /// The gas each of the unwind's routes and its settlement is admitted with, and a leg's debt read.
    uint256 internal constant ROUTE_GAS = 600_000;
    uint256 internal constant SETTLE_GAS = 450_000;
    uint256 internal constant OWED_GAS = 300_000;
    /// No link: every leg is told.
    uint8 internal constant NONE = type(uint8).max;

    event HubStopped(uint64 indexed runEpoch, uint8 by);
    event StopTold(uint8 indexed link);
    event StopTellPending(uint8 indexed link);
    event UnwindRouteFailed(uint8 indexed link, bytes reason);
    event UnwindStopFailed(uint8 indexed link, bytes reason);
    event UnwindSettleFailed(bytes reason);
    event PaidHome(uint256 amount);

    /// `usdc`: this chain's USDC.
    constructor(address usdc) MemberState(usdc, MemberTypes.HUB) {}

    // ── Circle's mints ───────────────────────────────────────────────────────────────────────────────

    /// Anyone, in every state: a Circle mint bound to the hub, completed and counted.
    function receiveMint(bytes calldata message, bytes calldata attestation) external delegated nonReentrant {
        _receiveMint(message, attestation);
    }

    // ── the stop ─────────────────────────────────────────────────────────────────────────────────────

    /// The hub's own call, for the owner's Stop through the kernel, once it checked it is not stopped:
    /// the strategy stops, its unwind begins, every leg is told. Under the hub's lock.
    function ownerStopped() external delegated {
        _halt(StopBy.OWNER, NONE);
    }

    /// Anyone, once the registry stopped the run's group or failed to answer: the hub stops as the
    /// owner's stop does. A hub stopped already with no run going is left as it is: the hatch never
    /// restarts an unwind that ended.
    function stopStopped() external delegated nonReentrant {
        _hatchOpen();
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.revoked && !c.runActive) return;
        _halt(StopBy.HATCH, NONE);
    }

    /// The hub's own call, once it checked that link `k` stopped the current run (the caller and the run
    /// are the hub's to check): the hub stops and tells every other leg. Under the hub's lock.
    function memberStopped(uint8 k) external delegated {
        _halt(StopBy.MEMBER, k);
    }

    /// Anyone, while the stop holds (revoked or unwinding): tells link `k` on another chain of the stop
    /// it was not yet told of. Reverts as Circle does.
    function tellStop(uint8 k) external delegated nonReentrant {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!(c.revoked || c.unwinding) || c.stopTellPending & (1 << k) == 0) {
            revert NotAllowed();
        }
        _message(k, StrategyMessages.stop(_number(), c.runEpoch, c.stopBy), FINALITY_FAST, false);
        c.stopTellPending &= ~uint8(1 << k);
        emit StopTold(k);
    }

    /// The hub's run stops `by`: revoked, the unwind begun unless it already was (its fee frozen), and
    /// every leg told but `skip`. A stop of a hub already revoked and unwinding changes nothing and tells
    /// no one.
    function _halt(uint8 by, uint8 skip) internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.revoked && c.unwinding) return;
        uint64 epoch = c.runEpoch;
        if (_stop(epoch, by)) _freeze();
        c.stopTellPending = 0;
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            if (k == skip) continue;
            if (_isLocal(k)) {
                // a leg on this chain not yet made holds nothing; one that refuses its stop is logged and
                // stopped again by the unwind's steps, never holding back the hub's own stop
                address leg = m.links[k];
                if (leg.code.length == 0) continue;
                (bool ok, bytes memory reason) = leg.call(abi.encodeCall(ILeg.stopFromHub, (by)));
                if (!ok) emit UnwindStopFailed(k, reason);
            } else if (_message(k, StrategyMessages.stop(_number(), epoch, by), FINALITY_FAST, true)) {
                emit StopTold(k);
            } else {
                c.stopTellPending |= uint8(1 << k);
                emit StopTellPending(k);
            }
        }
        emit HubStopped(epoch, by);
    }

    /// The unwind's entry: the money not yet counted taken in as capital, then its counters at 0; the fee
    /// raise still waiting is discarded (the unwind pays at most the rate in force now), and what was
    /// collectable is the settlement's.
    function _freeze() internal {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        _sync();
        (u.exitPaid, u.exitFeePaid, u.exitFeeForgiven) = (0, 0, 0);
        // an earlier unwind's debt readings are no evidence for this one
        uint8 n = MemberStore.get().linkCount;
        for (uint8 k; k < n; ++k) {
            if (u.owedSeen[k] != 0) u.owedSeen[k] = 0;
        }
        f.pendingFeeRateBp = 0;
        f.collectable = 0; // the unwind settles it all
    }

    // ── the unwind's steps ───────────────────────────────────────────────────────────────────────────

    /// Anyone, while unwinding: each leg on this chain stopped, at the run it records, unless it is
    /// unwinding or revoked already (a refusal logged); then the hub's free USDC to each leg that
    /// owes (`unwindRoute`), then the rest to the owner (`unwindSettle`), each admitted only with the gas
    /// it needs (`GasTooLow`) and run alone, its failure logged; then the end, once settled.
    function unwindStep() external delegated nonReentrant {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.unwinding) revert NotAllowed();
        _sync();
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            address leg = m.links[k];
            if (!_isLocal(k) || leg.code.length == 0) continue;
            (bool read, uint256[] memory w) = _read(leg, ILeg.status.selector, 6, STATUS_GAS);
            // unwinding, or revoked (at whatever run it records): a stop would change nothing there
            if (read && (w[1] != 0 || w[2] != 0)) continue;
            (bool ok, bytes memory reason) = leg.call(abi.encodeCall(ILeg.stopFromHub, (c.stopBy)));
            if (!ok) emit UnwindStopFailed(k, reason);
        }
        for (uint8 k; k < n; ++k) {
            if (gasleft() < ROUTE_GAS) revert GasTooLow();
            try IHubUnwind(address(this)).unwindRoute(k) {}
            catch (bytes memory reason) {
                emit UnwindRouteFailed(k, reason);
            }
        }
        if (gasleft() < SETTLE_GAS) revert GasTooLow();
        try IHubUnwind(address(this)).unwindSettle() {}
        catch (bytes memory reason) {
            emit UnwindSettleFailed(reason);
        }
        _finish();
    }

    /// One route of `unwindStep`, the hub's own call only: to leg `k` what it states it owes, up to the
    /// hub's free USDC. On this chain its `owed()` now, one word by a staticcall capped at `OWED_GAS`, kept
    /// as the leg's debt reading (a failure keeps the last), then a counted transfer that may fail without
    /// reverting (the reading then stays whole). On another chain the debt of its latest report
    /// less what is on its way to it (what the hub sent it that the report does not count as received),
    /// at most `BURN_CHUNK`, by a standard burn paying Circle's minimum fee within `MIN_FEE_CAP_BP`; nothing
    /// when it never reported.
    function unwindRoute(uint8 k) external delegated onlySelf {
        uint256 cash = _free();
        if (cash == 0) return;
        if (_isLocal(k)) {
            address leg = MemberStore.get().links[k];
            if (leg.code.length == 0) return;
            if (gasleft() < OWED_GAS + 50_000) revert GasTooLow();
            (bool read, uint256[] memory w) = _read(leg, ILeg.owed.selector, 1, OWED_GAS);
            if (!read) return;
            uint256 owed = w[0];
            HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
            uint256 routed = cash < owed ? cash : owed;
            u.owedSeen[k] = owed;
            if (routed != 0 && _tryToLocal(k, routed)) u.owedSeen[k] = owed - routed;
            return;
        }
        if (!_ready(k)) return;
        // a debt the owner released is neither kept nor routed until the leg's next report
        uint256 amount = _remoteOwed(k);
        if (amount == 0) return;
        if (amount > cash) amount = cash;
        if (amount > BURN_CHUNK) amount = BURN_CHUNK;
        uint256 fee = _minFee(amount);
        if (fee * 10_000 > amount * MIN_FEE_CAP_BP) revert FeeAboveCap();
        _burnTo(k, amount, fee, FINALITY_STANDARD);
    }

    /// The settlement of `unwindStep`, the hub's own call only: everything the hub holds free beyond what
    /// the legs still need for their debts (`_owedHere`) to the owner, as one payout (`_payGross`): the
    /// performance fee on its part above the mark. If USDC refuses the owner, the step's accounting rolls
    /// back with it.
    function unwindSettle() external delegated onlySelf {
        uint256 cash = _free();
        uint256 keep = _owedHere();
        if (cash <= keep) return;
        cash -= keep;
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        (uint256 fee, uint256 forgiven) = _payGross(cash);
        u.exitPaid += cash - fee;
        u.exitFeePaid += fee;
        u.exitFeeForgiven += forgiven;
        emit ExitSettled(u.exitFeePaid, u.exitFeeForgiven, u.exitPaid);
    }

    /// `amount` to leg `k` on this chain by a counted transfer the leg pulls, every step of it tried, never
    /// a revert: USDC may refuse the approval itself (a blacklisted leg). False, and nothing counted, when
    /// any step refuses (logged).
    function _tryToLocal(uint8 k, uint256 amount) internal returns (bool ok) {
        address link = MemberStore.get().links[k];
        bytes memory reason;
        (ok, reason) = USDC.call(abi.encodeCall(IERC20.approve, (link, amount)));
        ok = ok && (reason.length == 0 || (reason.length >= 32 && abi.decode(reason, (bool))));
        if (ok) {
            (ok, reason) = link.call(abi.encodeCall(ILeg.receiveLocal, (amount)));
            USDC.call(abi.encodeCall(IERC20.approve, (link, 0)));
        }
        if (!ok) {
            emit UnwindRouteFailed(k, reason);
            return false;
        }
        TransferStore.get().sentTo[k] += amount;
        _unbook(amount);
        emit Sent(k, amount, 0, 0);
    }

    /// Anyone, or the hub itself: once the strategy is settled the unwind and the run end. Otherwise
    /// nothing changes. No lock: the hub calls it under its own.
    function finishIfSettled() external delegated {
        _finish();
    }

    function _finish() internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.unwinding) return;
        if (!_settledNow()) return;
        uint64 epoch = c.runEpoch;
        c.unwinding = false;
        emit Unwound(epoch);
        if (c.runActive) {
            c.runActive = false;
            emit RunEnded(epoch);
        }
    }

    // ── late arrivals ────────────────────────────────────────────────────────────────────────────────

    /// Anyone, with no run active and no unwind (it pays the hub's free cash): what reached the hub since
    /// goes home to the owner as a payout (`_payGross`): fee-free within the mark, the part above it
    /// paying the performance fee.
    function payHome() external delegated nonReentrant {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.runActive || c.unwinding) revert NotAllowed();
        _sync();
        uint256 amount = _free();
        if (amount == 0) return;
        _payGross(amount);
        emit PaidHome(amount);
    }

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// The unwind's fee counters, when it began, who began it, and the links not yet told of the stop.
    function unwindState()
        external
        view
        delegated
        returns (
            uint256 exitPaid,
            uint256 exitFeePaid,
            uint256 exitFeeForgiven,
            uint64 unwindStartedAt,
            uint8 stopBy,
            uint8 stopTellPending
        )
    {
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        ControlStore.ControlLayout storage c = ControlStore.get();
        return (
            u.exitPaid,
            u.exitFeePaid,
            u.exitFeeForgiven,
            c.unwindStartedAt,
            c.stopBy,
            c.stopTellPending
        );
    }
}
