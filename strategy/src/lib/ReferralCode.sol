// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * A Hyperliquid referral code as one word: its ASCII bytes left-aligned, zero-padded. Zero is no code. A
 * code is 1 to `MAX_REFERRAL_CODE` bytes, each an ASCII capital or digit, and every byte after its last
 * is zero, so no zero byte sits inside it. The registry stores only a code this rule admits, and the
 * Hyperliquid leg checks the code it reads by the same rule, so no value read can change the shape of
 * the action the leg signs for.
 */
library ReferralCode {
    /// The longest code, in bytes.
    uint256 internal constant MAX_REFERRAL_CODE = 20;

    /// The code's length in bytes: the count up to its last non-zero byte; 0 for zero.
    function lengthOf(bytes32 code) internal pure returns (uint256 len) {
        for (uint256 i = 32; i != 0; --i) {
            if (code[i - 1] != 0) return i;
        }
    }

    /// Whether `code` is a code by the rule: 1 to `MAX_REFERRAL_CODE` bytes, each an ASCII capital or
    /// digit, zeros after. Zero is not.
    function isValid(bytes32 code) internal pure returns (bool) {
        uint256 len = lengthOf(code);
        if (len == 0 || len > MAX_REFERRAL_CODE) return false;
        for (uint256 i; i < len; ++i) {
            bytes1 b = code[i];
            if (!((b >= "A" && b <= "Z") || (b >= "0" && b <= "9"))) return false;
        }
        return true;
    }
}
