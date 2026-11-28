// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/// An EIP-7702 delegation: an account whose code begins with the byte 0xEF, which no deployed contract
/// can, and which its holder may point elsewhere at any time.
library Eip7702 {
    /// Whether `a`'s code begins with 0xEF.
    function isDelegation(address a) internal view returns (bool d) {
        assembly ("memory-safe") {
            extcodecopy(a, 0, 0, 1)
            d := eq(byte(0, mload(0)), 0xEF)
        }
    }
}
