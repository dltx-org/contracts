// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test, Vm} from "forge-std/Test.sol";

/// Circle's MessageTransmitterV2, as the fork tests drive it: its admin for the test attester, its
/// receiving entry and its view of the chain.
interface ITransmitterFork {
    function attesterManager() external view returns (address);
    function enableAttester(address attester) external;
    function setSignatureThreshold(uint256 threshold) external;
    function signatureThreshold() external view returns (uint256);
    function isEnabledAttester(address attester) external view returns (bool);
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool);
    function localDomain() external view returns (uint32);
    function usedNonces(bytes32 nonce) external view returns (uint256);
    function sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) external;
}

/// A member's (or any contract's) completion of a Circle mint bound to it.
interface IMintCompleter {
    function receiveMint(bytes calldata message, bytes calldata attestation) external;
}

/*
 * Circle's CCTP V2 across forks: the REAL MessageTransmitterV2 and TokenMessengerV2 on every chain, with
 * one attester of this test's own. On each fork, the transmitter's real `attesterManager()` enables that
 * attester and sets the signature threshold to one; every message a fork's transmitter emits
 * (`MessageSent`) is captured from the recorded logs, given what Circle's attestation service fills in (a
 * unique nonce, the finality it was attested at, for a burn the fee executed and no expiry), signed by the
 * test attester and delivered on its destination fork: a message bound to a destination caller (every
 * member's burn) through that caller's `receiveMint`, any other through `receiveMessage` by anyone.
 * What Circle's own attesters would sign is therefore exactly what the real contracts verify; only the
 * signer is ours. Delivery is instant: a chain's real attestation and finality delays are not measured
 * here (a test warps the destination when it needs the age).
 */
abstract contract ForkCircle is Test {
    address internal constant TRANSMITTER = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    address internal constant MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    bytes32 internal constant MESSAGE_SENT = keccak256("MessageSent(bytes)");
    uint256 internal constant HEADER = 148;

    struct Sent {
        uint32 source;
        uint32 destination;
        bytes message; // as emitted: no nonce, no finality executed
        bool delivered;
    }

    /// Each Circle domain's fork id, and back.
    mapping(uint32 => uint256) internal forkOf;
    mapping(uint32 => bool) internal hasFork;
    mapping(uint256 => uint32) internal domainOfFork;

    Sent[] internal outbox;
    uint256 internal attesterPk;
    address internal attester;
    uint256 internal nonceCount;

    /// Registers the selected fork as Circle domain `d`, enables the test attester on its transmitter
    /// through the transmitter's own attester manager, and starts recording logs.
    function _circleOn(uint32 d) internal {
        if (attester == address(0)) (attester, attesterPk) = makeAddrAndKey("fork-circle-attester");
        ITransmitterFork t = ITransmitterFork(TRANSMITTER);
        require(t.localDomain() == d, "the fork is not this Circle domain");
        uint256 id = vm.activeFork();
        forkOf[d] = id;
        hasFork[d] = true;
        domainOfFork[id] = d;
        vm.startPrank(t.attesterManager());
        if (!t.isEnabledAttester(attester)) t.enableAttester(attester);
        if (t.signatureThreshold() != 1) t.setSignatureThreshold(1);
        vm.stopPrank();
        vm.recordLogs();
    }

    /// Every `MessageSent` recorded since the last capture, in emission order, into the outbox; returns
    /// every log recorded since (a test reads its own events from it).
    function _capture() internal returns (Vm.Log[] memory logs) {
        logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != TRANSMITTER || logs[i].topics.length == 0 || logs[i].topics[0] != MESSAGE_SENT) {
                continue;
            }
            bytes memory m = abi.decode(logs[i].data, (bytes));
            outbox.push(Sent(_u32(m, 4), _u32(m, 8), m, false));
        }
        vm.recordLogs();
    }

    /// How many of `logs` carry `topic0`, emitted by `emitter` (any: address(0)).
    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].topics.length > 0 && logs[i].topics[0] == topic0
                    && (emitter == address(0) || logs[i].emitter == emitter)
            ) {
                ++n;
            }
        }
    }

    /// The outbox's messages not yet delivered, from `source` to `destination` (any domain: type(uint32).max).
    function _pending(uint32 source, uint32 destination) internal returns (uint256[] memory ids) {
        _capture();
        uint256 n;
        for (uint256 i; i < outbox.length; ++i) {
            if (_matches(i, source, destination)) ++n;
        }
        ids = new uint256[](n);
        n = 0;
        for (uint256 i; i < outbox.length; ++i) {
            if (_matches(i, source, destination)) ids[n++] = i;
        }
    }

    function _matches(uint256 i, uint32 source, uint32 destination) private view returns (bool) {
        Sent storage s = outbox[i];
        return !s.delivered && (source == type(uint32).max || s.source == source)
            && (destination == type(uint32).max || s.destination == destination);
    }

    /// Delivers every captured message whose destination has a fork, in send order, those sent while
    /// delivering included; the fork selected before is selected again after.
    function _relay() internal {
        _relayOnly(type(uint32).max, type(uint32).max);
    }

    /// `_relay`, for the messages from `source` to `destination` only (type(uint32).max: any).
    function _relayOnly(uint32 source, uint32 destination) internal {
        uint256 back = vm.activeFork();
        _capture();
        for (uint256 i; i < outbox.length; ++i) {
            if (!_matches(i, source, destination) || !hasFork[outbox[i].destination]) continue;
            _deliver(i, _minFinality(outbox[i].message));
            _capture();
        }
        vm.selectFork(back);
    }

    /// Delivers outbox message `i` on its destination fork, attested at `finality`; reverts as Circle or
    /// the recipient does. The fork selected before is selected again after.
    function _deliver(uint256 i, uint32 finality) internal {
        uint256 back = vm.activeFork();
        Sent storage s = outbox[i];
        require(!s.delivered, "delivered already");
        require(hasFork[s.destination], "no fork for the destination");
        s.delivered = true;
        bytes memory m = _attested(s.message, finality);
        vm.selectFork(forkOf[s.destination]);
        _receive(m, _attest(m));
        vm.selectFork(back);
    }

    /// The message as Circle's attestation service completes it: a fresh nonce, the finality executed,
    /// and for a burn the fee executed (the burn's `maxFee` for a fast transfer, none at finalized) and no
    /// expiry.
    function _attested(bytes memory message, uint32 finality) internal returns (bytes memory m) {
        m = bytes.concat(message);
        bytes32 nonce = keccak256(abi.encode("fork-circle nonce", ++nonceCount));
        assembly ("memory-safe") {
            mstore(add(m, add(32, 12)), nonce)
        }
        _put32(m, 144, finality);
        if (_isBurn(m)) {
            uint256 maxFee = _word(m, HEADER + 132);
            _putWord(m, HEADER + 164, finality >= 2000 ? 0 : maxFee);
            _putWord(m, HEADER + 196, 0);
        }
    }

    /// The test attester's signature of `message`, as Circle's transmitter verifies it.
    function _attest(bytes memory message) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(attesterPk, keccak256(message));
        return abi.encodePacked(r, s, v);
    }

    /// Delivers an attested message on the selected fork: through its destination caller's `receiveMint`
    /// when it names one, else through the transmitter, from anyone.
    function _receive(bytes memory m, bytes memory attestation) internal {
        bytes32 caller = _word32(m, 108);
        if (caller != bytes32(0)) {
            IMintCompleter(address(uint160(uint256(caller)))).receiveMint(m, attestation);
        } else {
            require(ITransmitterFork(TRANSMITTER).receiveMessage(m, attestation), "Circle refused the message");
        }
    }

    /// A general message from `sender` on domain `source` to `recipient` on the selected fork's domain,
    /// attested at `finality`, as Circle would deliver one: for a message whose sender is not on a fork
    /// here, so its body is written by the test.
    function _messageFrom(uint32 source, address sender, address recipient, uint32 finality, bytes memory body)
        internal
        returns (bytes memory m)
    {
        m = abi.encodePacked(
            uint32(1),
            source,
            ITransmitterFork(TRANSMITTER).localDomain(),
            bytes32(0),
            bytes32(uint256(uint160(sender))),
            bytes32(uint256(uint160(recipient))),
            bytes32(0),
            finality,
            uint32(0),
            body
        );
        m = _attested(m, finality);
    }

    /// A CCTP V2 burn of `amount` of `burnToken` on domain `source` by `from`, minted to `to` on the
    /// selected fork's domain and bound to it as the destination caller, attested at `finality` with
    /// `fee` executed.
    function _burnFrom(
        uint32 source,
        address burnToken,
        address from,
        address to,
        uint256 amount,
        uint256 fee,
        uint32 finality
    ) internal returns (bytes memory m) {
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        bytes32 bound = bytes32(uint256(uint160(to)));
        m = abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                source,
                ITransmitterFork(TRANSMITTER).localDomain(),
                bytes32(0),
                messenger,
                messenger,
                bound,
                finality,
                uint32(0)
            ),
            abi.encodePacked(
                uint32(1),
                bytes32(uint256(uint160(burnToken))),
                bound,
                amount,
                bytes32(uint256(uint160(from))),
                fee,
                fee,
                uint256(0)
            )
        );
        m = _attested(m, finality);
        _putWord(m, HEADER + 164, fee);
    }

    // ── a message's fields ───────────────────────────────────────────────────────────────────────────

    /// A burn is a message from the TokenMessenger to the TokenMessenger with a burn's body.
    function _isBurn(bytes memory m) internal pure returns (bool) {
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        return m.length >= HEADER + 228 && _word32(m, 44) == messenger && _word32(m, 76) == messenger;
    }

    function _minFinality(bytes memory m) internal pure returns (uint32) {
        return _u32(m, 140);
    }

    function _recipientOf(bytes memory m) internal pure returns (address) {
        return address(uint160(uint256(_word32(m, 76))));
    }

    function _senderOf(bytes memory m) internal pure returns (address) {
        return address(uint160(uint256(_word32(m, 44))));
    }

    function _callerOf(bytes memory m) internal pure returns (address) {
        return address(uint160(uint256(_word32(m, 108))));
    }

    function _bodyOf(bytes memory m) internal pure returns (bytes memory b) {
        b = new bytes(m.length - HEADER);
        for (uint256 i; i < b.length; ++i) {
            b[i] = m[HEADER + i];
        }
    }

    /// A burn's mint recipient, amount, burner and max fee.
    function _burnOf(bytes memory m)
        internal
        pure
        returns (address mintRecipient, uint256 amount, address from, uint256 maxFee)
    {
        mintRecipient = address(uint160(uint256(_word32(m, HEADER + 36))));
        amount = _word(m, HEADER + 68);
        from = address(uint160(uint256(_word32(m, HEADER + 100))));
        maxFee = _word(m, HEADER + 132);
    }

    function _u32(bytes memory m, uint256 off) internal pure returns (uint32 v) {
        assembly ("memory-safe") {
            v := shr(224, mload(add(add(m, 32), off)))
        }
    }

    function _word32(bytes memory m, uint256 off) internal pure returns (bytes32 v) {
        assembly ("memory-safe") {
            v := mload(add(add(m, 32), off))
        }
    }

    function _word(bytes memory m, uint256 off) internal pure returns (uint256) {
        return uint256(_word32(m, off));
    }

    function _put32(bytes memory m, uint256 off, uint32 v) internal pure {
        for (uint256 i; i < 4; ++i) {
            m[off + i] = bytes1(uint8(v >> (24 - 8 * i)));
        }
    }

    function _putWord(bytes memory m, uint256 off, uint256 v) internal pure {
        assembly ("memory-safe") {
            mstore(add(add(m, 32), off), v)
        }
    }
}
