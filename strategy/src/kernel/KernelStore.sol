// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The kernel's storage: one namespace (ERC-7201) holding everything the kernel keeps for a member, so
 * the module that follows it in a member's code never shares a slot with it. All five of its words are
 * fixed: no delegated call may change them.
 */
library KernelStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.kernel")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x5e13cf88e962784cfce2e9f2a13554b7867a5217fe5c03a1c5c3ee2222d21d00;

    /// @custom:storage-location erc7201:dltx.kernel
    struct Layout {
        address owner;
        address registry;
        bytes32 line;
        address logic;
        uint32 number;
        uint64 nonce;
        uint64 generation; // the owner's generation: 0 at the creation, one more at each transfer
    }

    function get() internal pure returns (Layout storage l) {
        bytes32 slot = SLOT;
        assembly ("memory-safe") {
            l.slot := slot
        }
    }
}
