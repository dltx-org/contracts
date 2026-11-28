// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ReferralCode} from "./ReferralCode.sol";

/*
 * THE KEYLESS REFERRAL AGENT: a Hyperliquid agent whose private key no one knows, with one known
 * signature, of the action `setReferrer {code}` for one code, one nonce and one expiry.
 *
 * Hyperliquid signs an L1 action as EIP-712 over a "phantom agent" `{source, connectionId}`:
 * `connectionId` is keccak256 of the action's MessagePack bytes, the nonce (8 bytes, big-endian), the
 * vault flag (0x00 for none) and, when present, 0x00 and `expiresAfter` (8 bytes, big-endian); the
 * domain is `Exchange`, version 1, chain id 1337, verifying contract zero; mainnet's source is "a".
 *
 * For that action's digest `e`, a fixed `r` and an `s` of the leg's own, `ecrecover(e, 27, r, s)` is
 * the public key `Q = r^-1 (s R - e G)`, where `R` is the curve point whose x is `r`. `R` is hashed to
 * the curve from a fixed string, so no one knows its discrete log `k`; knowing `Q`'s would give `k`
 * (`k = s^-1 (r q + e)`). Approving `address(Q)` as an agent lets anyone submit that one signed action.
 *
 * The claim: no known feasible forgery of another admissible Hyperliquid action. A signature by that
 * address over another digest can be made without a key (from `2R`, say), but its digest is not one the
 * forger chooses: turning it into an action needs a preimage of Hyperliquid's hashing.
 *
 * - The code is read from the registry and checked by `ReferralCode`'s rule (1 to 20 bytes, ASCII
 *   capitals and digits) before it is used, so the action stays a `setReferrer` map with its keys in a
 *   fixed order, whose only varying part is the code, a fixstr of bounded length and charset: no input
 *   can change the map, its keys or the action's type.
 * - `R`: x = keccak256("dltx.hyperliquid.keyless-referral.v1") + 1, the first increment on the curve,
 *   below the group order; y the even root, so v = 27.
 * - `s`: keccak256(abi.encode(keccak256("dltx.hyperliquid.keyless-referral.v1.s"), chainId, leg,
 *   attempt, salt)) mod n, made low (n - s above n / 2), 1 if 0: a fresh agent for every attempt, unknown
 *   until the attempt's salt is.
 */
library KeylessReferral {
    /// secp256k1's group order, and half of it.
    uint256 internal constant N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141;
    uint256 internal constant HALF_N = N / 2;

    /// The string whose hash, plus `R_INCREMENT`, is `R`'s x.
    string internal constant R_SEED = "dltx.hyperliquid.keyless-referral.v1";
    uint256 internal constant R_INCREMENT = 1;
    /// `R`'s x: every referral signature's `r`.
    bytes32 internal constant R = 0x8c007052113fc3fd83b4e2c1a243840f4a8447572436598bbd7fd4c1f9496c25;
    /// `R`'s y, the even root.
    uint256 internal constant R_Y = 0x19cb127bbfd0f034860f0ebb0e7430e1c416d122ae8ba348bd286c4e97291b14;
    uint8 internal constant V = 27;
    /// The tag of `s`'s hash.
    string internal constant S_SEED = "dltx.hyperliquid.keyless-referral.v1.s";

    /// The MessagePack bytes of `{type: "setReferrer", code: ` before the code: a two-entry map, its
    /// keys in that order.
    bytes internal constant ACTION_HEAD = hex"82a474797065ab7365745265666572726572a4636f6465";

    /// EIP-712's domain separator for `{name: "Exchange", version: "1", chainId: 1337,
    /// verifyingContract: 0}`.
    bytes32 internal constant DOMAIN_SEPARATOR = 0xd79297fcdf2ffcd4ae223d01edaa2ba214ff8f401d7c9300d995d17c82aa4040;
    bytes32 internal constant AGENT_TYPEHASH = keccak256("Agent(string source,bytes32 connectionId)");
    /// keccak256 of mainnet's source, "a".
    bytes32 internal constant MAINNET_SOURCE = keccak256("a");

    error NoAgent();

    /// The MessagePack bytes of `{type: "setReferrer", code}`: the head, then the code as a fixstr of
    /// its length (`0xa0 | len`, then its `len` bytes). The caller passes a code `ReferralCode.isValid`
    /// admits, so `len` is 1 to 20, below a fixstr's 31.
    function action(bytes32 code) internal pure returns (bytes memory a) {
        uint256 len = ReferralCode.lengthOf(code);
        a = abi.encodePacked(ACTION_HEAD, bytes1(uint8(0xa0 | len)), code);
        assembly ("memory-safe") {
            mstore(a, sub(mload(a), sub(32, len)))
        }
    }

    /// The mainnet digest of the action for `code`, `nonce` and `expiresAfter`, no vault, the expiry
    /// always present.
    function digest(bytes32 code, uint64 nonce, uint64 expiresAfter) internal pure returns (bytes32) {
        bytes32 connectionId = keccak256(abi.encodePacked(action(code), nonce, uint8(0), uint8(0), expiresAfter));
        bytes32 structHash = keccak256(abi.encode(AGENT_TYPEHASH, MAINNET_SOURCE, connectionId));
        return keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, structHash));
    }

    /// The leg's `s` for an attempt and its salt: low, never 0.
    function sOf(uint256 chainId, address leg, uint256 attempt, bytes32 salt) internal pure returns (bytes32) {
        uint256 s = uint256(keccak256(abi.encode(keccak256(bytes(S_SEED)), chainId, leg, attempt, salt))) % N;
        if (s == 0) s = 1;
        if (s > HALF_N) s = N - s;
        return bytes32(s);
    }

    /// The address that `(R, s, V)` is a valid signature of over `digest_`; never zero.
    function agentOf(bytes32 digest_, bytes32 s) internal pure returns (address a) {
        a = ecrecover(digest_, V, R, s);
        if (a == address(0)) revert NoAgent();
    }
}
