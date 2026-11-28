// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The owner's signed messages to a member's kernel, hashed per EIP-712: a struct's hash is the keccak256
 * of its type hash and its encoded fields, and an array of structs is encoded as the keccak256 of the
 * concatenation of its items' struct hashes.
 *
 * Every item names its target, `(chainId, member)`, so a member acts only on a message that names it on
 * its own chain, and the owner generation that member is at: a message signed before the member's owner
 * changed acts there no more. `UpgradeItem.what` is 1 for an upgrade (`target` is a release id) or 2 for
 * a registry migration (`target` is the new registry's address as a bytes32); each member takes at most
 * one item from an envelope, at its exact next `nonce`. A `StopItem` names the run the member records and
 * its count of stops when it was signed: once the member records another run, or any stop raised its
 * count, the item no longer acts. A `Transfer` names every member of the strategy and the new owner, who
 * signs it too.
 */
library KernelMessages {
    bytes32 internal constant UPGRADE_ITEM_TYPEHASH = keccak256(
        "UpgradeItem(uint256 chainId,address member,uint8 what,bytes32 target,uint64 generation,uint64 nonce)"
    );
    bytes32 internal constant UPGRADE_TYPEHASH = keccak256(
        "Upgrade(UpgradeItem[] items,uint256 deadline)UpgradeItem(uint256 chainId,address member,uint8 what,bytes32 target,uint64 generation,uint64 nonce)"
    );
    bytes32 internal constant STOP_ITEM_TYPEHASH = keccak256(
        "StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"
    );
    bytes32 internal constant STOP_TYPEHASH = keccak256(
        "Stop(StopItem[] items,uint256 deadline)StopItem(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation)"
    );
    bytes32 internal constant TRANSFER_MEMBER_TYPEHASH =
        keccak256("TransferMember(uint256 chainId,address member,uint64 generation)");
    bytes32 internal constant TRANSFER_TYPEHASH = keccak256(
        "Transfer(TransferMember[] members,address newOwner,uint256 deadline)TransferMember(uint256 chainId,address member,uint64 generation)"
    );

    struct UpgradeItem {
        uint256 chainId;
        address member;
        uint8 what;
        bytes32 target;
        uint64 generation;
        uint64 nonce;
    }

    struct Upgrade {
        UpgradeItem[] items;
        uint256 deadline;
    }

    struct StopItem {
        uint256 chainId;
        address member;
        uint64 runEpoch;
        uint64 stopCount;
        uint64 generation;
    }

    struct Stop {
        StopItem[] items;
        uint256 deadline;
    }

    struct TransferMember {
        uint256 chainId;
        address member;
        uint64 generation;
    }

    struct Transfer {
        TransferMember[] members;
        address newOwner;
        uint256 deadline;
    }

    function hash(UpgradeItem memory i) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(UPGRADE_ITEM_TYPEHASH, i.chainId, i.member, i.what, i.target, i.generation, i.nonce)
        );
    }

    function hash(Upgrade memory u) internal pure returns (bytes32) {
        bytes32[] memory h = new bytes32[](u.items.length);
        for (uint256 k = 0; k < h.length; ++k) {
            h[k] = hash(u.items[k]);
        }
        return keccak256(abi.encode(UPGRADE_TYPEHASH, keccak256(abi.encodePacked(h)), u.deadline));
    }

    function hash(StopItem memory i) internal pure returns (bytes32) {
        return keccak256(abi.encode(STOP_ITEM_TYPEHASH, i.chainId, i.member, i.runEpoch, i.stopCount, i.generation));
    }

    function hash(Stop memory s) internal pure returns (bytes32) {
        bytes32[] memory h = new bytes32[](s.items.length);
        for (uint256 k = 0; k < h.length; ++k) {
            h[k] = hash(s.items[k]);
        }
        return keccak256(abi.encode(STOP_TYPEHASH, keccak256(abi.encodePacked(h)), s.deadline));
    }

    function hash(TransferMember memory i) internal pure returns (bytes32) {
        return keccak256(abi.encode(TRANSFER_MEMBER_TYPEHASH, i.chainId, i.member, i.generation));
    }

    function hash(Transfer memory t) internal pure returns (bytes32) {
        bytes32[] memory h = new bytes32[](t.members.length);
        for (uint256 k = 0; k < h.length; ++k) {
            h[k] = hash(t.members[k]);
        }
        return keccak256(abi.encode(TRANSFER_TYPEHASH, keccak256(abi.encodePacked(h)), t.newOwner, t.deadline));
    }
}
