// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IRegistry} from "../registry/IRegistry.sol";

/*
 * The bounded reads of a registry that decide whether a member may be stopped by anyone or moved: one
 * word by a staticcall given `GAS`, of which at most 32 bytes of the answer are copied; a revert, or an
 * answer shorter than a word, is a failure. A caller leaves at least `FLOOR` before the read, so that a
 * read that fails failed at the registry, never for the caller's lack of gas (the 63/64 rule, and some to
 * spare). The member's escape hatch and the kernel's migration read `stopped` the same way, so a registry
 * a member moves to answers the hatch as it answered the move.
 */
library RegistryReads {
    uint256 internal constant GAS = 30_000;
    uint256 internal constant FLOOR = GAS * 64 / 63 + 5_000;

    /// Too little gas left for a bounded read.
    error LowGas();
    /// The registry has no execution key for the group, or failed to say it has one.
    error NoKey();
    /// The registry has stopped the group, or failed to say it did not.
    error GroupStopped();

    /// One word from `registry` by a staticcall of `len` bytes of calldata (the selector, then `arg`).
    function word(address registry, bytes4 sel, uint256 arg, uint256 len) internal view returns (bool ok, uint256 w) {
        uint256 g = GAS;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, sel)
            mstore(add(p, 4), arg)
            ok := staticcall(g, registry, p, len, 0, 0x20)
            ok := and(ok, iszero(lt(returndatasize(), 0x20)))
            if ok { w := mload(0) }
        }
    }

    /// Whether `registry` stopped `group`: a read that fails, or answers a word other than 0, reads
    /// stopped.
    function stopped(address registry, uint64 group) internal view returns (bool) {
        (bool ok, uint256 w) = word(registry, IRegistry.stopped.selector, group, 0x24);
        return !ok || w != 0;
    }

    /// Whether `registry` has an execution key for `group`: a read that fails, or answers 0, reads none.
    /// Read only to admit a run or a member, never by an exit: a group whose key was cleared runs on
    /// until its check-ins run out, and nothing new enters it meanwhile.
    function keyed(address registry, uint64 group) internal view returns (bool) {
        (bool ok, uint256 w) = word(registry, IRegistry.executionKey.selector, group, 0x24);
        return ok && w != 0;
    }

    /// A run or a member admitted into `group`: refused unless `registry` has a key for it (`NoKey`)
    /// and has not stopped it, nor failed to say it did not (`GroupStopped`). A read that fails admits
    /// nothing. `LowGas` when the caller left too little gas for both reads. Never an exit's read.
    function checkAdmits(address registry, uint64 group) internal view {
        if (gasleft() < 2 * FLOOR) revert LowGas();
        if (!keyed(registry, group)) revert NoKey();
        if (stopped(registry, group)) revert GroupStopped();
    }
}
