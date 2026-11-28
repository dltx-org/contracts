// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {KeylessReferral} from "../src/lib/KeylessReferral.sol";
import {ReferralCode} from "../src/lib/ReferralCode.sol";

/// Hyperliquid's L1 signing scheme in full, as a reference the fixed construction is checked against:
/// any code, a vault or none, an expiry or none, mainnet's source or testnet's.
library HyperliquidScheme {
    bytes internal constant SET_REFERRER_HEAD = hex"82a474797065ab7365745265666572726572a4636f6465";

    /// `{type: "setReferrer", code}`, a fixstr code of 1 to 31 bytes.
    function setReferrer(bytes memory code) internal pure returns (bytes memory) {
        require(code.length > 0 && code.length < 32, "fixstr");
        return abi.encodePacked(SET_REFERRER_HEAD, bytes1(uint8(0xa0 | code.length)), code);
    }

    function connectionId(
        bytes memory action,
        uint64 nonce,
        bool hasVault,
        address vault,
        bool hasExpiry,
        uint64 expiresAfter
    ) internal pure returns (bytes32) {
        bytes memory v = hasVault ? abi.encodePacked(uint8(1), vault) : abi.encodePacked(uint8(0));
        bytes memory e = hasExpiry ? abi.encodePacked(uint8(0), expiresAfter) : bytes("");
        return keccak256(abi.encodePacked(action, nonce, v, e));
    }

    function domainSeparator() internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Exchange"),
                keccak256("1"),
                uint256(1337),
                address(0)
            )
        );
    }

    function digest(bytes32 cid, bool mainnet) internal pure returns (bytes32) {
        bytes32 source = mainnet ? keccak256("a") : keccak256("b");
        bytes32 h = keccak256(abi.encode(keccak256("Agent(string source,bytes32 connectionId)"), source, cid));
        return keccak256(abi.encodePacked(hex"1901", domainSeparator(), h));
    }
}

/// Calls the library externally, so `vm.expectRevert` sees its errors.
contract KeylessReferralHarness {
    function agentOf(bytes32 d, bytes32 s) external pure returns (address) {
        return KeylessReferral.agentOf(d, s);
    }
}

/*
 * The keyless referral's construction: `R` from its seed, the digest against Hyperliquid's scheme, `s`
 * low and never 0, a fresh agent per
 * attempt, every mutation of the action recovering another address, and the known raw-digest
 * signature from `2R`, which recovers the same agent over a digest that is no action built here.
 */
contract KeylessReferralTest is Test {
    uint256 internal constant P = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f;
    uint256 internal constant N = KeylessReferral.N;

    // The sample: chain 999, leg 0x1111…, attempt 0, nonce 1 800 000 000 000, expiry 600 000 ms later.
    address internal constant SAMPLE_LEG = 0x1111111111111111111111111111111111111111;
    uint64 internal constant SAMPLE_NONCE = 1_800_000_000_000;
    uint64 internal constant SAMPLE_EXPIRY = 1_800_000_600_000;
    bytes32 internal constant SAMPLE_CONNECTION_ID = 0x69fa65d82b8975f505fee1d653c674d8af15ee36624c7ca44969fee2273f4ac5;
    bytes32 internal constant SAMPLE_DIGEST = 0x4ea996630514f77335daa34d9067c7a3046013f54058d55f50f4a3b2fbfcc1c8;
    // a sample `s` (the sample leg's attempt 0 before attempts took a salt), and the agent it gives
    bytes32 internal constant SAMPLE_S = 0x15fa53f7e4bf20fb28c63c73d97fea4b142378ae92f7ea33508de7c93c5dfea8;
    // the sample leg's attempt 0 with the salt 1
    bytes32 internal constant SAMPLE_SALTED_S = 0x178620ae4bd58ceaf073fe75752ca584dc3d4cf7b3b900c0850020f1cd1335ff;
    address internal constant SAMPLE_AGENT = 0x1a78edE40965218324D69130fA5D17a646FB42AC;

    // The sample's raw-digest signature from 2R: the same agent over another digest.
    bytes32 internal constant TWIN_DIGEST = 0x0eacba592dfdab2ca0c182daf53d07d5f7d2664a61d2daa377221981c8883d72;
    bytes32 internal constant TWIN_R = 0x331e990507ce73650d9f254485ad77b64c707dd6b827ea3ece83ce2acbbe4a47;
    bytes32 internal constant TWIN_S = 0x133affaac32a5ce6f4776132bddb726d9a218de4b065b5b9e7ba41623441bbfa;
    uint8 internal constant TWIN_V = 28;

    bytes32 internal constant DLTX = bytes32("DLTX");

    KeylessReferralHarness internal lib;

    function setUp() public {
        lib = new KeylessReferralHarness();
    }

    // ── curve arithmetic ─────────────────────────────────────────────────────────────────────────────

    function _modexp(uint256 b, uint256 e, uint256 m) internal view returns (uint256 r) {
        (bool ok, bytes memory out) = address(5).staticcall(abi.encode(32, 32, 32, b, e, m));
        require(ok, "modexp");
        r = abi.decode(out, (uint256));
    }

    function _inv(uint256 a, uint256 m) internal view returns (uint256) {
        return _modexp(a, m - 2, m);
    }

    function _onCurve(uint256 x) internal view returns (bool ok, uint256 y) {
        uint256 rhs = addmod(mulmod(mulmod(x, x, P), x, P), 7, P);
        y = _modexp(rhs, (P + 1) / 4, P);
        ok = mulmod(y, y, P) == rhs;
    }

    function _double(uint256 x, uint256 y) internal view returns (uint256 x2, uint256 y2) {
        uint256 l = mulmod(mulmod(3, mulmod(x, x, P), P), _inv(mulmod(2, y, P), P), P);
        x2 = addmod(mulmod(l, l, P), P - mulmod(2, x, P), P);
        y2 = addmod(mulmod(l, addmod(x, P - x2, P), P), P - y, P);
    }

    // ── R ────────────────────────────────────────────────────────────────────────────────────────────

    /// `R` is the seed's hash plus its first increment that lands on the curve, below n, its y even (v 27).
    function test_RIsTheSeedsFirstPointOnTheCurve() public view {
        uint256 seed = uint256(keccak256(bytes(KeylessReferral.R_SEED)));
        for (uint256 k; k < KeylessReferral.R_INCREMENT; ++k) {
            (bool okK,) = _onCurve(seed + k);
            assertTrue(!okK || seed + k >= N, "an earlier increment lands on the curve");
        }
        uint256 x = seed + KeylessReferral.R_INCREMENT;
        assertEq(bytes32(x), KeylessReferral.R);
        assertLt(x, N, "r below n");
        assertGt(x, P - N, "r + n > p: no second point with x = r + n");
        (bool ok, uint256 y) = _onCurve(x);
        assertTrue(ok, "on the curve");
        uint256 even = y % 2 == 0 ? y : P - y;
        assertEq(even, KeylessReferral.R_Y);
        assertEq(mulmod(even, even, P), addmod(mulmod(mulmod(x, x, P), x, P), 7, P), "y^2 = x^3 + 7");
        assertEq(even % 2, 0);
        assertEq(KeylessReferral.V, 27);
        assertEq(KeylessReferral.HALF_N, N / 2);
    }

    // ── the digest ───────────────────────────────────────────────────────────────────────────────────

    /// The action is `{type: "setReferrer", code: "DLTX"}`, the code 4 ASCII bytes; the domain and the
    /// type hash are Hyperliquid's.
    function test_theActionAndTheDomainAreHyperliquids() public pure {
        assertEq(KeylessReferral.action(DLTX), HyperliquidScheme.setReferrer("DLTX"));
        assertEq(KeylessReferral.action(DLTX), hex"82a474797065ab7365745265666572726572a4636f6465a4444c5458");
        assertEq(KeylessReferral.DOMAIN_SEPARATOR, HyperliquidScheme.domainSeparator());
        assertEq(KeylessReferral.MAINNET_SOURCE, keccak256("a"));
    }

    /// A code of one byte and one of the longest: the head, the fixstr's length, the code's bytes only.
    function test_theActionForTheShortestAndTheLongestCode() public pure {
        assertEq(KeylessReferral.action(bytes32("A")), hex"82a474797065ab7365745265666572726572a4636f6465a141");
        bytes32 longest = bytes32("ABCDEFGHIJ0123456789");
        assertEq(ReferralCode.lengthOf(longest), ReferralCode.MAX_REFERRAL_CODE);
        assertEq(
            KeylessReferral.action(longest),
            abi.encodePacked(hex"82a474797065ab7365745265666572726572a4636f6465b4", "ABCDEFGHIJ0123456789")
        );
        assertEq(KeylessReferral.action(longest), HyperliquidScheme.setReferrer("ABCDEFGHIJ0123456789"));
    }

    /// Every valid code's action is the scheme's, and its digest the scheme's over it.
    function testFuzz_theActionIsTheSchemesForEveryCode(uint256 seed, uint8 len, uint64 nonce, uint64 exp) public pure {
        len = uint8(bound(len, 1, ReferralCode.MAX_REFERRAL_CODE));
        bytes memory raw = new bytes(len);
        bytes memory charset = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        for (uint256 i; i < len; ++i) {
            raw[i] = charset[uint256(keccak256(abi.encode(seed, i))) % charset.length];
        }
        bytes32 code = bytes32(raw);
        assertTrue(ReferralCode.isValid(code));
        assertEq(KeylessReferral.action(code), HyperliquidScheme.setReferrer(raw));
        bytes32 cid = HyperliquidScheme.connectionId(HyperliquidScheme.setReferrer(raw), nonce, false, address(0), true, exp);
        assertEq(KeylessReferral.digest(code, nonce, exp), HyperliquidScheme.digest(cid, true));
    }

    function test_theSampleIsHyperliquidsScheme() public pure {
        bytes32 cid = HyperliquidScheme.connectionId(
            HyperliquidScheme.setReferrer("DLTX"), SAMPLE_NONCE, false, address(0), true, SAMPLE_EXPIRY
        );
        assertEq(cid, SAMPLE_CONNECTION_ID);
        assertEq(HyperliquidScheme.digest(cid, true), SAMPLE_DIGEST);
        assertEq(KeylessReferral.digest(DLTX, SAMPLE_NONCE, SAMPLE_EXPIRY), SAMPLE_DIGEST);
        assertEq(KeylessReferral.sOf(999, SAMPLE_LEG, 0, bytes32(uint256(1))), SAMPLE_SALTED_S);
        assertEq(KeylessReferral.agentOf(SAMPLE_DIGEST, SAMPLE_S), SAMPLE_AGENT);
    }

    /// The nonce and the expiry at their whole uint64 range: 8 bytes, big-endian, the expiry always present.
    function testFuzz_theDigestIsTheSchemesOverTheWholeRange(uint64 nonce, uint64 expiresAfter) public pure {
        bytes32 cid =
            HyperliquidScheme.connectionId(HyperliquidScheme.setReferrer("DLTX"), nonce, false, address(0), true, expiresAfter);
        assertEq(KeylessReferral.digest(DLTX, nonce, expiresAfter), HyperliquidScheme.digest(cid, true));
    }

    function test_theRangesEnds() public pure {
        uint64 max = type(uint64).max;
        bytes memory act = KeylessReferral.action(DLTX);
        assertEq(
            KeylessReferral.digest(DLTX, max, max),
            HyperliquidScheme.digest(keccak256(abi.encodePacked(act, hex"ffffffffffffffff", hex"0000", hex"ffffffffffffffff")), true)
        );
        assertEq(
            KeylessReferral.digest(DLTX, 0, 0),
            HyperliquidScheme.digest(keccak256(abi.encodePacked(act, hex"0000000000000000", hex"0000", hex"0000000000000000")), true)
        );
        // an expiry of 0 is still present: not the digest of an action without one
        assertTrue(
            KeylessReferral.digest(DLTX, 1, 0)
                != HyperliquidScheme.digest(HyperliquidScheme.connectionId(act, 1, false, address(0), false, 0), true)
        );
    }

    // ── s and the agent ──────────────────────────────────────────────────────────────────────────────

    function testFuzz_sIsLowAndNeverZero(uint256 chainId, address leg, uint256 attempt, bytes32 salt) public pure {
        uint256 s = uint256(KeylessReferral.sOf(chainId, leg, attempt, salt));
        assertGt(s, 0);
        assertLe(s, N / 2);
    }

    /// Each attempt, leg, chain and salt its own agent; the agent's signature is valid over its digest.
    function testFuzz_everyAttemptItsOwnAgent(address leg, uint8 attempt, uint64 nonce, bytes32 salt) public pure {
        vm.assume(nonce < type(uint64).max - 600_000);
        bytes32 d = KeylessReferral.digest(DLTX, nonce, nonce + 600_000);
        bytes32 s = KeylessReferral.sOf(999, leg, attempt, salt);
        address a = KeylessReferral.agentOf(d, s);
        assertEq(ecrecover(d, 27, KeylessReferral.R, s), a);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(999, leg, uint256(attempt) + 1, salt)) != a);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(998, leg, attempt, salt)) != a);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(999, address(uint160(leg) ^ 1), attempt, salt)) != a);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(999, leg, attempt, salt ^ bytes32(uint256(1)))) != a);
    }

    /// An `ecrecover` that finds no key is refused (s = 0: the precompile answers zero).
    function test_aZeroAgentIsRefused() public {
        vm.expectRevert(KeylessReferral.NoAgent.selector);
        lib.agentOf(SAMPLE_DIGEST, bytes32(0));
        vm.expectRevert(KeylessReferral.NoAgent.selector);
        lib.agentOf(SAMPLE_DIGEST, bytes32(N));
    }

    // ── what the agent's signature is not valid for ──────────────────────────────────────────────────

    /// The agent's one signature, over any other action, code, nonce, expiry, vault or network, recovers
    /// another address.
    function testFuzz_everyMutationRecoversAnotherAddress(address leg, uint64 nonce, uint64 delta) public pure {
        vm.assume(nonce > 0 && nonce < type(uint64).max - 2e6);
        vm.assume(delta > 0 && delta < 1e6);
        uint64 exp = nonce + 600_000;
        bytes32 s = KeylessReferral.sOf(999, leg, 0, bytes32(0));
        bytes memory act = KeylessReferral.action(DLTX);
        address a = KeylessReferral.agentOf(KeylessReferral.digest(DLTX, nonce, exp), s);

        bytes32[] memory others = new bytes32[](12);
        // the code
        others[0] = HyperliquidScheme.digest(
            HyperliquidScheme.connectionId(HyperliquidScheme.setReferrer("DLTY"), nonce, false, address(0), true, exp), true
        );
        others[1] = HyperliquidScheme.digest(
            HyperliquidScheme.connectionId(HyperliquidScheme.setReferrer("dltx"), nonce, false, address(0), true, exp), true
        );
        // the nonce
        others[2] = KeylessReferral.digest(DLTX, nonce + delta, exp);
        others[3] = KeylessReferral.digest(DLTX, nonce - 1, exp);
        // the expiry: moved, or absent
        others[4] = KeylessReferral.digest(DLTX, nonce, exp + delta);
        others[5] = HyperliquidScheme.digest(HyperliquidScheme.connectionId(act, nonce, false, address(0), false, 0), true);
        // the vault: the leg, or the zero address (a zero address is not the null vault)
        others[6] = HyperliquidScheme.digest(HyperliquidScheme.connectionId(act, nonce, true, leg, true, exp), true);
        others[7] = HyperliquidScheme.digest(HyperliquidScheme.connectionId(act, nonce, true, address(0), true, exp), true);
        // testnet's source
        others[8] = HyperliquidScheme.digest(HyperliquidScheme.connectionId(act, nonce, false, address(0), true, exp), false);
        // another action type: `setReferrex`, and an order's shape
        others[9] = HyperliquidScheme.digest(
            HyperliquidScheme.connectionId(
                hex"82a474797065ab7365745265666572726578a4636f6465a4444c5458", nonce, false, address(0), true, exp
            ),
            true
        );
        others[10] = HyperliquidScheme.digest(
            HyperliquidScheme.connectionId(
                hex"83a474797065a56f72646572a66f726465727390a867726f7570696e67a26e61", nonce, false, address(0), true, exp
            ),
            true
        );
        // the code with an extra field after it
        others[11] = HyperliquidScheme.digest(
            HyperliquidScheme.connectionId(abi.encodePacked(hex"83", _tail(act), hex"a178a179"), nonce, false, address(0), true, exp),
            true
        );
        for (uint256 i; i < others.length; ++i) {
            assertTrue(others[i] != KeylessReferral.digest(DLTX, nonce, exp), "a mutation is the digest");
            assertTrue(ecrecover(others[i], 27, KeylessReferral.R, s) != a, "a mutation recovers the agent");
        }
        // the same s with v 28 is another key
        assertTrue(ecrecover(KeylessReferral.digest(DLTX, nonce, exp), 28, KeylessReferral.R, s) != a);
    }

    /// `act` without its first byte (the map's header).
    function _tail(bytes memory act) internal pure returns (bytes memory t) {
        t = new bytes(act.length - 1);
        for (uint256 i = 1; i < act.length; ++i) {
            t[i - 1] = act[i];
        }
    }

    /// ECDSA's twin `(r, n − s, 28)` is the same agent over the same digest: the same action, the same
    /// nonce, nothing new.
    function test_theMalleableTwinIsTheSameAction() public pure {
        uint256 s = uint256(SAMPLE_S);
        assertEq(ecrecover(SAMPLE_DIGEST, 28, KeylessReferral.R, bytes32(N - s)), SAMPLE_AGENT);
    }

    /// From the published signature anyone gets another one for the same agent without a key: with
    /// `R' = 2R`, `r' = x(R')`, `z' = z r' / r` and `s' = s r' / (2 r)`, `(r', s')` signs `z'`. It recovers the
    /// same agent, but `z'` is a raw digest: no action built here hashes to it, and making one would take
    /// a preimage of Hyperliquid's hashing. Hence the claim: no known feasible forgery of another
    /// admissible Hyperliquid action, never "one digest only".
    function test_theTwoRRawDigestRecoversTheAgentButIsNoAction() public view {
        uint256 r = uint256(KeylessReferral.R);
        (uint256 x2, uint256 y2) = _double(r, KeylessReferral.R_Y);
        uint256 r2 = x2 % N;
        uint256 z = uint256(SAMPLE_DIGEST);
        uint256 s = uint256(SAMPLE_S);
        uint256 z2 = mulmod(mulmod(z, r2, N), _inv(r, N), N);
        uint256 s2 = mulmod(mulmod(s, r2, N), _inv(mulmod(2, r, N), N), N);
        uint8 v2 = uint8(27 + (y2 & 1));
        if (s2 > N / 2) {
            s2 = N - s2;
            v2 = v2 == 27 ? 28 : 27;
        }
        assertEq(bytes32(z2), TWIN_DIGEST);
        assertEq(bytes32(r2), TWIN_R);
        assertEq(bytes32(s2), TWIN_S);
        assertEq(v2, TWIN_V);
        // the same agent ...
        assertEq(ecrecover(TWIN_DIGEST, TWIN_V, TWIN_R, TWIN_S), SAMPLE_AGENT);
        // ... over a digest that is not the referral's, nor any of its neighbours'
        assertTrue(TWIN_DIGEST != SAMPLE_DIGEST);
        for (int256 dn = -3; dn <= 3; ++dn) {
            for (int256 de = -3; de <= 3; ++de) {
                uint64 n = uint64(int64(SAMPLE_NONCE) + int64(dn));
                uint64 e = uint64(int64(SAMPLE_EXPIRY) + int64(de));
                assertTrue(KeylessReferral.digest(DLTX, n, e) != TWIN_DIGEST);
            }
        }
        // and the construction's fixed r never signs it: (R, s) over z' is another key
        assertTrue(ecrecover(TWIN_DIGEST, 27, KeylessReferral.R, SAMPLE_S) != SAMPLE_AGENT);
    }
}
