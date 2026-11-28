// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IERC20, IMessageTransmitterV2, ITokenMessengerV2} from "./interfaces/Protocols.sol";
import {IHubLink, ILeg} from "./interfaces/IMember.sol";
import {LegReport, LegStatus, StrategyMessages} from "./lib/StrategyMessages.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";

/*
 * What a member sends and receives between members: its money (on this chain by a counted transfer,
 * across chains by a Circle burn only the receiver completes, and the mint it completes in turn), its
 * messages (Circle's), a leg's report to its hub, and a leg's word to its hub of a stop it took by
 * itself. Inherited by the hub, the legs and their modules; its state is `MemberStore`, `ControlStore`
 * and `TransferStore`.
 */
abstract contract MemberTransport is MemberState {
    /// A leg stops run `epoch` `by` itself (the hatch, the owner's Stop through the kernel) and, if
    /// it was revoked here, tells its hub, whether or not its unwind began here (an unwind may outlive the
    /// owner's Allow and a new run); a failure to tell is kept pending for `tellHub`.
    function _stopAndTell(uint64 epoch, uint8 by) internal {
        if (_stopLocked(epoch, by)) _tellHub(by, true);
    }

    function _stopLocked(uint64 epoch, uint8 by) private nonReentrant returns (bool revokedHere) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        revokedHere = !c.revoked;
        _stop(epoch, by);
        revokedHere = revokedHere && c.revoked;
    }

    /// A leg tells its hub of a stop it took by itself (the hatch, the owner's Stop) or that a run it
    /// records finds it still revoked: on the hub's chain by a call, else by a fast Circle message. `soft`: a failure is kept pending for `tellHub`, never lost;
    /// otherwise it reverts as the hub or Circle does.
    function _tellHub(uint8 by, bool soft) internal {
        if (_isHub()) return;
        MemberStore.MemberLayout storage m = MemberStore.get();
        ControlStore.ControlLayout storage c = ControlStore.get();
        uint64 epoch = c.runEpoch;
        bool told;
        if (_isLocal(0)) {
            address hub = m.links[0];
            if (!soft) {
                IHubLink(hub).legStopped(epoch);
                told = true;
            } else if (hub.code.length > 0) {
                if (gasleft() < NOTIFY_GAS + 50_000) revert GasTooLow();
                try IHubLink(hub).legStopped(epoch) {
                    told = true;
                } catch {}
            }
        } else {
            told = _message(0, StrategyMessages.stop(_number(), epoch, by), FINALITY_FAST, soft);
        }
        if (told) {
            c.tellPending = 0;
            emit HubTold();
        } else {
            c.tellPending = by;
            emit HubToldPending();
        }
    }

    /// Money to member `k`, once it is ready: on this chain through its `receiveLocal`, else a CCTP V2
    /// burn whose mint only `k` can complete (`destinationCaller`). Across chains the finality is the
    /// caller's choice: standard (finalized) pays Circle's minimum fee only; fast (confirmed) pays up to
    /// `maxFee`, at most `fastFeeCapBp` of the amount. Either way the fee is at least Circle's minimum,
    /// refused above `MIN_FEE_CAP_BP`. Returns the `maxFee` passed.
    function _send(uint8 k, uint256 amount, bool fast, uint256 maxFee, uint16 fastFeeCapBp)
        internal
        returns (uint256)
    {
        if (amount == 0) revert ZeroAmount();
        if (!_ready(k)) revert NotReady();
        if (_isLocal(k)) {
            _toLocal(k, amount);
            return 0;
        }
        uint256 minFee = _minFee(amount);
        if (minFee * 10_000 > amount * MIN_FEE_CAP_BP) revert FeeAboveCap();
        if (!fast) maxFee = 0;
        else if (maxFee * 10_000 > amount * fastFeeCapBp) revert FeeAboveCap();
        if (maxFee < minFee) maxFee = minFee;
        _burnTo(k, amount, maxFee, fast ? FINALITY_FAST : FINALITY_STANDARD);
        return maxFee;
    }

    function _toLocal(uint8 k, uint256 amount) internal {
        address link = MemberStore.get().links[k];
        TransferStore.get().sentTo[k] += amount;
        _unbook(amount);
        IERC20(USDC).approve(link, amount);
        ILeg(link).receiveLocal(amount);
        IERC20(USDC).approve(link, 0);
        emit Sent(k, amount, 0, 0);
    }

    function _burnTo(uint8 k, uint256 amount, uint256 maxFee, uint32 finality) internal {
        MemberStore.MemberLayout storage m = MemberStore.get();
        bytes32 to = bytes32(uint256(uint160(m.links[k])));
        TransferStore.get().sentTo[k] += amount;
        _unbook(amount);
        IERC20(USDC).approve(TOKEN_MESSENGER, amount);
        ITokenMessengerV2(TOKEN_MESSENGER).depositForBurn(amount, m.linkDomains[k], to, USDC, to, maxFee, finality);
        emit Sent(k, amount, maxFee, finality);
    }

    /// Circle's minimum fee for `amount` (TokenMessengerV2 `getMinFeeAmount`), 0 where it has none.
    function _minFee(uint256 amount) internal view returns (uint256 fee) {
        (bool ok, bytes memory out) = TOKEN_MESSENGER.staticcall(abi.encodeWithSelector(MIN_FEE_SELECTOR, amount));
        if (ok && out.length >= 32) fee = abi.decode(out, (uint256));
    }

    /// Adds `fee` to the 24-hour fee budget, `budgetBp` of `valueBefore` (two day buckets: any 24 hours
    /// fall within two consecutive buckets, so no 24 hours pay more than the budget).
    function _chargeFee(uint256 fee, uint256 valueBefore, uint16 budgetBp) internal {
        if (fee == 0) return;
        TransferStore.TransferLayout storage y = TransferStore.get();
        uint256 day = block.timestamp / 1 days;
        if (day != y.feeDay) {
            y.feeYesterday = day == uint256(y.feeDay) + 1 ? y.feeToday : 0;
            y.feeToday = 0;
            y.feeDay = uint64(day);
        }
        uint256 total = uint256(y.feeToday) + y.feeYesterday + fee;
        if (total * 10_000 > valueBefore * budgetBp) revert OverFeeBudget();
        y.feeToday = uint96(y.feeToday + fee);
    }

    /// A counted move of `amount` (at most `BURN_CHUNK` across chains) to the leg's hub, never a revert.
    /// Exempt from readiness (a leg's hub exists before any money reaches the leg). On the hub's chain a
    /// counted transfer; else a standard burn only the hub completes, Circle's minimum fee within the
    /// cap. Returns what left and Circle's fee on it: nothing when it failed, to wait for the next try.
    /// Nothing once the leg exited locally (`localExited`): its money then goes to its owner only.
    function _toHub(uint256 amount) internal returns (uint256 sent, uint256 fee) {
        if (amount == 0 || TransferStore.get().localExited) return (0, 0);
        if (_isLocal(0)) {
            try this.localToHub(amount) {
                return (amount, 0);
            } catch {
                return (0, 0);
            }
        }
        if (amount > BURN_CHUNK) amount = BURN_CHUNK;
        fee = _minFee(amount);
        if (fee * 10_000 > amount * MIN_FEE_CAP_BP) return (0, 0);
        try this.remoteToHub(amount, fee) {
            return (amount, fee);
        } catch {
            return (0, 0);
        }
    }

    /// The same-chain half of `_toHub`, a self-call so that its failure stays inside its `try`.
    function localToHub(uint256 amount) external onlySelf {
        _toLocal(0, amount);
    }

    /// The cross-chain half of `_toHub`, a self-call so that its failure stays inside its `try`: the
    /// approval with the burn, so that a token refusing either (paused, an address blocked) leaves no
    /// allowance and undoes nothing else its caller did, such as an unwind's close.
    function remoteToHub(uint256 amount, uint256 fee) external onlySelf {
        _burnTo(0, amount, fee, FINALITY_STANDARD);
    }

    /// Completes a Circle mint bound to this member. It checks what Circle does not: the message
    /// addressed to this chain's TokenMessenger (only then does Circle check that its sender is the remote
    /// TokenMessenger and that it is a burn), this member as the caller and the mint's recipient, this
    /// chain as the destination. It relays it (Circle checks the attestation and the nonce), checks that
    /// exactly the amount less Circle's fee arrived, then counts it: a burn by member `k` from its own
    /// domain adds to `receivedFrom[k]` (gross) and `feesFrom[k]`; any other burn is accepted uncounted,
    /// its money this member's like any other USDC it holds (`ReceivedFromOutside`).
    function _receiveMint(bytes calldata message, bytes calldata attestation) internal {
        if (message.length < HEADER + BURN_BODY) revert BadMessage();
        bytes32 self = bytes32(uint256(uint160(address(this))));
        if (
            uint32(bytes4(message[8:12])) != IMessageTransmitterV2(MESSAGE_TRANSMITTER).localDomain()
                || bytes32(message[76:108]) != bytes32(uint256(uint160(TOKEN_MESSENGER)))
                || bytes32(message[108:140]) != self || bytes32(message[HEADER + 36:HEADER + 68]) != self
        ) revert BadMessage();
        uint32 source = uint32(bytes4(message[4:8]));
        uint256 amount = uint256(bytes32(message[HEADER + 68:HEADER + 100]));
        bytes32 from = bytes32(message[HEADER + 100:HEADER + 132]);
        uint256 fee = uint256(bytes32(message[HEADER + 164:HEADER + 196]));
        if (fee > amount) revert BadMessage();
        uint256 before = IERC20(USDC).balanceOf(address(this));
        if (!IMessageTransmitterV2(MESSAGE_TRANSMITTER).receiveMessage(message, attestation)) revert BadMessage();
        if (IERC20(USDC).balanceOf(address(this)) - before != amount - fee) revert BadMessage();
        MemberStore.MemberLayout storage m = MemberStore.get();
        TransferStore.TransferLayout storage y = TransferStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            if (!_isLocal(k) && m.linkDomains[k] == source && bytes32(uint256(uint160(m.links[k]))) == from) {
                y.receivedFrom[k] += amount;
                y.feesFrom[k] += fee;
                _onCredit(amount - fee);
                emit ReceivedFromLink(k, amount, fee);
                return;
            }
        }
        emit ReceivedFromOutside(address(uint160(uint256(from))), source, amount - fee);
    }

    // ── messages ─────────────────────────────────────────────────────────────────────────────────────

    /// One Circle message to member `k` on another chain: `soft` tries it with `NOTIFY_GAS` and returns
    /// whether it went (Circle may be paused), and REVERTS with less gas left than that try needs, so that
    /// a gas estimate can never buy a silently skipped message.
    function _message(uint8 k, bytes memory body, uint32 finality, bool soft) internal returns (bool sent) {
        MemberStore.MemberLayout storage m = MemberStore.get();
        bytes32 to = bytes32(uint256(uint160(m.links[k])));
        uint32 d = m.linkDomains[k];
        if (!soft) {
            IMessageTransmitterV2(MESSAGE_TRANSMITTER).sendMessage(d, to, bytes32(0), finality, body);
            return true;
        }
        if (gasleft() < NOTIFY_GAS + 50_000) revert GasTooLow();
        try IMessageTransmitterV2(MESSAGE_TRANSMITTER).sendMessage{gas: NOTIFY_GAS}(d, to, bytes32(0), finality, body)
        {
            return true;
        } catch {
            return false;
        }
    }

    /// A leg's report to its hub (link 0): its holdings, its counters and its status, every figure read in
    /// this one block; directly on the same chain, else by Circle at finalized. Reverts as Circle does.
    function _report() internal {
        if (_isHub()) revert NotAllowed();
        MemberStore.MemberLayout storage m = MemberStore.get();
        TransferStore.TransferLayout storage y = TransferStore.get();
        LegReport memory r;
        r.seq = ++y.reportSeq;
        r.observedAt = uint64(block.timestamp);
        (r.holdings, r.observationBlock, r.lastMoveBlock) = _holdings();
        r.sentTo = y.sentTo;
        r.receivedFrom = y.receivedFrom;
        r.feesFrom = y.feesFrom;
        r.status = _status();
        bytes memory body = StrategyMessages.report(_number(), r);
        if (_isLocal(0)) IHubLink(m.links[0]).receiveReport(body);
        else _message(0, body, FINALITY_STANDARD, false);
        emit ReportSent(r.seq);
    }

    /// A status from the frame's own fields and the three a member type knows.
    function _legStatus(bool settled, bool quarantined, uint256 owed) internal view returns (LegStatus memory s) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        s.runEpoch = c.runEpoch;
        s.revoked = c.revoked;
        s.unwinding = c.unwinding;
        s.settled = settled;
        s.quarantined = quarantined;
        s.owed = owed;
    }
}
