// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {MemberBase} from "../../src/MemberBase.sol";
import {TransferStore} from "../../src/MemberState.sol";
import {StrategyMessages} from "../../src/lib/StrategyMessages.sol";

/*
 * Mutated releases, for the compatibility harness to show it breaks: each runs a real logic (`REAL`,
 * by delegate call, in the member's storage) after rewriting one thing, as a later release would that
 * misread an earlier one. Listed with their own code hash like any release.
 */
abstract contract Mutant {
    address internal immutable REAL;

    /// Circle's handler, as the kernel passes it on: the body's data starts at this calldata offset (the
    /// selector, four head words, the body's length).
    uint256 internal constant BODY = 4 + 4 * 32 + 32;

    constructor(address real) {
        REAL = real;
    }

    function _forward(bytes memory data) internal {
        address real = REAL;
        assembly ("memory-safe") {
            let ok := delegatecall(gas(), real, add(data, 0x20), mload(data), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }

    /// The `tag` message's body words `a` and `b` swapped in Circle's delivery `data`; any other call as it is.
    function _swapped(bytes memory data, bytes32 tag, uint256 a, uint256 b) internal pure returns (bytes memory) {
        if (data.length < BODY + 32 || bytes4(data) != MemberBase.handleReceiveFinalizedMessage.selector) return data;
        bytes32 got;
        assembly ("memory-safe") {
            got := mload(add(add(data, 0x20), BODY))
        }
        if (got != tag) return data;
        assembly ("memory-safe") {
            let pa := add(add(add(data, 0x20), BODY), shl(5, a))
            let pb := add(add(add(data, 0x20), BODY), shl(5, b))
            let wa := mload(pa)
            mstore(pa, mload(pb))
            mstore(pb, wa)
        }
        return data;
    }
}

/// A hub that reads a REPORT's `sentTo` at `receivedFrom`'s offset and the reverse (the report's head
/// starts at body word 3: `sentTo[0]` is its word 5, `receivedFrom[0]` its word 9).
contract ReportOffsetHub is Mutant {
    constructor(address real) Mutant(real) {}

    fallback() external payable {
        bytes memory d = msg.data;
        for (uint256 i; i < 4; ++i) {
            d = _swapped(d, StrategyMessages.REPORT, 3 + 5 + i, 3 + 9 + i);
        }
        _forward(d);
    }
}

/// A member whose layout swaps `sentTo[0]` and `receivedFrom[0]`: as if it read each where the other
/// was, simulated by swapping the two words when the upgrade lands.
contract ReorderedMember is Mutant {
    constructor(address real) Mutant(real) {}

    fallback() external payable {
        if (msg.sig == MemberBase.kernelUpgraded.selector) {
            bytes32 s = TransferStore.SLOT;
            assembly ("memory-safe") {
                let a := sload(s)
                sstore(s, sload(add(s, 4)))
                sstore(add(s, 4), a)
            }
        }
        _forward(msg.data);
    }
}
