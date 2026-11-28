// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The owner's signed messages to a strategy member's own logic, hashed per EIP-712 under the owner's
 * domain (`OwnerSig`): a struct's hash is the keccak256 of its type hash and its encoded fields.
 *
 * Every message but `Run` names its target, `(chainId, member)`, so a member acts only on a message that
 * names it on its own chain, and carries a `deadline` and a `nonce` above the member's last used one,
 * which it then becomes, so using a newer message voids every older unused one. `generation` is the
 * member's owner generation when it was signed: once its owner changed, the message no longer acts.
 * `Allow.stopCount` is the member's count of stops when it was signed: any stop since voids it.
 *
 * `Run` tells a strategy's legs the run they follow and its execution group: it names every leg it
 * reaches, each on its chain at its owner generation, so one signature covers every leg. It carries no nonce: the run number is its stream, and a leg takes only a
 * run above the one it records. `Create` is the owner's signature of a strategy's creation: the hash of
 * its configuration and its first run, the same `Run` each leg checks.
 */
library OwnerMessages {
    bytes32 internal constant ALLOW_TYPEHASH = keccak256(
        "Allow(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation,uint64 nonce,uint256 deadline)"
    );
    bytes32 internal constant RUN_MEMBER_TYPEHASH =
        keccak256("RunMember(uint256 chainId,address member,uint64 generation)");
    bytes32 internal constant RUN_TYPEHASH = keccak256(
        "Run(RunMember[] members,uint64 runEpoch,uint64 group,uint256 deadline)RunMember(uint256 chainId,address member,uint64 generation)"
    );
    bytes32 internal constant CREATE_TYPEHASH = keccak256(
        "Create(bytes32 configHash,Run run)Run(RunMember[] members,uint64 runEpoch,uint64 group,uint256 deadline)RunMember(uint256 chainId,address member,uint64 generation)"
    );
    bytes32 internal constant SET_SETTING_TYPEHASH = keccak256(
        "SetSetting(uint256 chainId,address member,uint8 key,bytes32 value,uint64 generation,uint64 nonce,uint256 deadline)"
    );
    bytes32 internal constant REQUEST_WITHDRAW_TYPEHASH = keccak256(
        "RequestWithdraw(uint256 chainId,address member,uint256 amount,uint64 generation,uint64 nonce,uint256 deadline)"
    );

    struct Allow {
        uint256 chainId;
        address member;
        uint64 runEpoch;
        uint64 stopCount;
        uint64 generation;
        uint64 nonce;
        uint256 deadline;
    }

    struct RunMember {
        uint256 chainId;
        address member;
        uint64 generation;
    }

    struct Run {
        RunMember[] members;
        uint64 runEpoch;
        uint64 group;
        uint256 deadline;
    }

    struct SetSetting {
        uint256 chainId;
        address member;
        uint8 key;
        bytes32 value;
        uint64 generation;
        uint64 nonce;
        uint256 deadline;
    }

    struct RequestWithdraw {
        uint256 chainId;
        address member;
        uint256 amount;
        uint64 generation;
        uint64 nonce;
        uint256 deadline;
    }

    function hash(Allow memory m) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ALLOW_TYPEHASH, m.chainId, m.member, m.runEpoch, m.stopCount, m.generation, m.nonce, m.deadline
            )
        );
    }

    function hash(RunMember memory i) internal pure returns (bytes32) {
        return keccak256(abi.encode(RUN_MEMBER_TYPEHASH, i.chainId, i.member, i.generation));
    }

    /// An array of structs is encoded as the keccak256 of the concatenation of its items' struct hashes.
    function hash(Run memory r) internal pure returns (bytes32) {
        bytes32[] memory h = new bytes32[](r.members.length);
        for (uint256 k = 0; k < h.length; ++k) {
            h[k] = hash(r.members[k]);
        }
        return keccak256(abi.encode(RUN_TYPEHASH, keccak256(abi.encodePacked(h)), r.runEpoch, r.group, r.deadline));
    }

    /// The creation's struct hash: the configuration's hash and its first run.
    function hashCreate(bytes32 configHash, Run memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(CREATE_TYPEHASH, configHash, hash(r)));
    }

    function hash(SetSetting memory m) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                SET_SETTING_TYPEHASH, m.chainId, m.member, m.key, m.value, m.generation, m.nonce, m.deadline
            )
        );
    }

    function hash(RequestWithdraw memory m) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(REQUEST_WITHDRAW_TYPEHASH, m.chainId, m.member, m.amount, m.generation, m.nonce, m.deadline)
        );
    }
}
