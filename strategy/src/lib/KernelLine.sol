// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The kernel line: the one registry line whose `VERSION` entries are kernels, each entry's data
 * `abi.encode(uint32 number, address kernel, bytes32 codeHash)`, as a logic release's. A kind's member
 * lines are `keccak256(abi.encode(kind, index))`, so none is this one. Every reader of a kernel entry
 * reads the kernel's own number from its code and requires it to equal the listed one, so an older kernel
 * listed under a higher number is never taken for a newer one.
 */
library KernelLine {
    bytes32 internal constant LINE = keccak256("dltx.kernel.line");

    /// The gas given to the read of a kernel's number: a pure answer of one word needs far less.
    uint256 internal constant GAS = 10_000;

    /// Whether `kernel` answers `kernelNumber()` with exactly `n`, read by a staticcall given `GAS`, of
    /// which one word of the answer is read; a revert, a short answer or another number is a no.
    function answers(address kernel, uint32 n) internal view returns (bool ok) {
        bytes4 sel = bytes4(keccak256("kernelNumber()"));
        uint256 g = GAS;
        assembly ("memory-safe") {
            mstore(0, sel)
            ok := staticcall(g, kernel, 0, 4, 0, 0x20)
            ok := and(ok, iszero(lt(returndatasize(), 0x20)))
            ok := and(ok, eq(mload(0), n))
        }
    }
}
