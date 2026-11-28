// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/*
 * The owner's signature, checked the same way on every chain.
 *
 * The EIP-712 domain is the name "DLTX Owner" and version "1", with no chain id and no verifying
 * contract: a wallet signs it on any network, and a signed message names its own targets, each a member
 * on a chain, so one signature is valid wherever the message says and nowhere else.
 *
 * An owner is accepted by an ECDSA signature (a high-s form is refused) or, when the owner is a contract
 * on the chain where the check runs, by ERC-1271: the call is a static call and counts only when it
 * returns at least 32 bytes, the first word exactly the magic value (trailing bytes ignored, as
 * OpenZeppelin's `SignatureChecker` reads it). A contract wallet exists only where it is deployed.
 * Where a signer must be able to sign on every chain a message reaches, only its ECDSA signature counts
 * (`isEcdsaSignature`).
 */
library OwnerSig {
    bytes32 private constant DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version)");
    bytes4 private constant MAGIC = 0x1626ba7e;

    function domainSeparator() internal pure returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("DLTX Owner"), keccak256("1")));
    }

    function digest(bytes32 structHash) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    /// Whether `sig` is `signer`'s ECDSA signature of `hash` (a high-s form refused).
    function isEcdsaSignature(address signer, bytes32 hash, bytes memory sig) internal pure returns (bool) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(hash, sig);
        return err == ECDSA.RecoverError.NoError && recovered == signer;
    }

    function isOwnerSignature(address owner, bytes32 hash, bytes memory sig) internal view returns (bool) {
        if (isEcdsaSignature(owner, hash, sig)) return true;
        if (owner.code.length == 0) return false;
        bytes memory data = abi.encodeWithSelector(MAGIC, hash, sig);
        bool ok;
        uint256 size;
        bytes32 word;
        // At most 32 bytes of the answer are copied, so a wallet returning more costs the caller nothing.
        assembly ("memory-safe") {
            ok := staticcall(gas(), owner, add(data, 0x20), mload(data), 0, 0x20)
            size := returndatasize()
            word := mload(0)
        }
        return ok && size >= 32 && word == bytes32(MAGIC);
    }
}
