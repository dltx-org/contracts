// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {KernelStore} from "./kernel/KernelStore.sol";
import {OwnerSig} from "./kernel/OwnerSig.sol";

/*
 * The owner's own namespace at a member, beside the kernel's (whose upgrade nonce is a separate stream,
 * never read nor written here): the last owner nonce the member used, and the checks every signed owner
 * message passes there.
 *
 * A signed message holds only while its `deadline` has not passed: nothing else about time. It names this
 * member on this chain, at the owner generation the kernel holds now (a message signed before the
 * member's owner changed acts no more, a transfer back included), and is the owner's signature
 * (`OwnerSig`: ECDSA, or ERC-1271 for a contract owner on this chain). It then needs a nonce above the
 * last used, which it becomes: gaps are allowed, so a newer message voids every older one not yet used.
 * The owner's own call of an entry that also takes a signed message uses the next nonce (`useByCall`):
 * the message signed at it, not yet relayed, can no longer land after the call and undo it. The nonce is
 * one stream for every kind of message, so the call voids the message at the next nonce whatever its
 * kind: a signed Allow not yet relayed, then the owner's own `setSetting` at the same member, and the
 * Allow is refused (`StaleNonce`) and must be signed again. A message at a nonce further ahead still
 * lands. An ownership transfer leaves the nonce as it is.
 */
library OwnerStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.owner")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x898f7df81553510a915e28ade60dccb6427397de923605418a38edb3fdd99a00;

    /// @custom:storage-location erc7201:dltx.strategy.owner
    struct OwnerLayout {
        uint64 lastOwnerNonce; // the highest owner nonce used here; 0 none yet
    }

    /// The message names another member, or this member on another chain.
    error NotNamed();
    /// The message's nonce is not above the last one used here.
    error StaleNonce();
    /// The message's deadline has passed.
    error Expired();
    /// The signature is not the owner's.
    error NotOwner();
    /// The message names another owner generation than the member's now.
    error StaleGeneration();

    function get() internal pure returns (OwnerLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }

    /// A signed message of struct hash `structHash`, naming `(chainId, member)` at owner generation
    /// `generation` with `deadline`, checked as above against `owner`; reverts otherwise. Its nonce is the
    /// caller's to use.
    function checkSigned(
        address owner,
        uint256 chainId,
        address member,
        uint64 generation,
        uint256 deadline,
        bytes32 structHash,
        bytes memory sig
    ) internal view {
        if (deadline < block.timestamp) revert Expired();
        if (chainId != block.chainid || member != address(this)) revert NotNamed();
        if (generation != KernelStore.get().generation) revert StaleGeneration();
        if (!OwnerSig.isOwnerSignature(owner, OwnerSig.digest(structHash), sig)) revert NotOwner();
    }

    /// The owner's own call: the next nonce used (none past the last a nonce can be).
    function useByCall() internal {
        OwnerLayout storage l = get();
        if (l.lastOwnerNonce != type(uint64).max) ++l.lastOwnerNonce;
    }

    /// Uses owner nonce `nonce`: refused (`StaleNonce`) unless above the last one used, then stored.
    function useNonce(uint64 nonce) internal {
        OwnerLayout storage l = get();
        if (nonce <= l.lastOwnerNonce) revert StaleNonce();
        l.lastOwnerNonce = nonce;
    }
}
