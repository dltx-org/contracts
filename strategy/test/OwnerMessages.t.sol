// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {OwnerStore} from "../src/OwnerStore.sol";

/// `OwnerStore`'s nonce rule, run in this test's own storage.
contract NonceHarness {
    function useNonce(uint64 nonce) external {
        OwnerStore.useNonce(nonce);
    }

    function last() external view returns (uint64) {
        return OwnerStore.get().lastOwnerNonce;
    }
}

/*
 * The owner's signed messages to a member: each type hash is the keccak256 of its exact type string, each
 * message's hash its type hash and its fields encoded in order; the owner's namespace sits at its ERC-7201
 * slot; a nonce is used only above the last one used, gaps allowed.
 */
contract OwnerMessagesTest is Test {
    function test_type_hashes_pinned() public pure {
        assertEq(
            OwnerMessages.ALLOW_TYPEHASH,
            keccak256(
                "Allow(uint256 chainId,address member,uint64 runEpoch,uint64 stopCount,uint64 generation,uint64 nonce,uint256 deadline)"
            )
        );
        assertEq(
            OwnerMessages.RUN_MEMBER_TYPEHASH, keccak256("RunMember(uint256 chainId,address member,uint64 generation)")
        );
        assertEq(
            OwnerMessages.RUN_TYPEHASH,
            keccak256(
                "Run(RunMember[] members,uint64 runEpoch,uint64 group,uint256 deadline)RunMember(uint256 chainId,address member,uint64 generation)"
            )
        );
        assertEq(
            OwnerMessages.CREATE_TYPEHASH,
            keccak256(
                "Create(bytes32 configHash,Run run)Run(RunMember[] members,uint64 runEpoch,uint64 group,uint256 deadline)RunMember(uint256 chainId,address member,uint64 generation)"
            )
        );
        assertEq(
            OwnerMessages.SET_SETTING_TYPEHASH,
            keccak256(
                "SetSetting(uint256 chainId,address member,uint8 key,bytes32 value,uint64 generation,uint64 nonce,uint256 deadline)"
            )
        );
        assertEq(
            OwnerMessages.REQUEST_WITHDRAW_TYPEHASH,
            keccak256(
                "RequestWithdraw(uint256 chainId,address member,uint256 amount,uint64 generation,uint64 nonce,uint256 deadline)"
            )
        );
    }

    /// The full EIP-712 digests the owner's wallet signs, for fixed messages, pinned as computed outside
    /// Solidity with Foundry's `cast` (the domain separator from `EIP712Domain(string name,string
    /// version)`, "DLTX Owner", "1", with no chain id; each struct hash the keccak256 of its
    /// type hash and fields abi-encoded; the digest keccak256(0x1901 ‖ domain separator ‖ struct hash)).
    function test_digests_pinned_outside_solidity() public pure {
        address m = address(0xA1);
        assertEq(OwnerSig.domainSeparator(), 0x3bb43bfda4c8321b7b06a1d9e9b4971ed6579496bd1292de5c0dd6bf76379255);
        assertEq(
            OwnerSig.digest(OwnerMessages.hash(OwnerMessages.Allow(999, m, 4, 2, 3, 7, 100))),
            0x719d221d3430df193193c6657c31f5d3de0ba215f3003527ac5b7116a7a806f0,
            "Allow"
        );
        assertEq(
            OwnerSig.digest(
                OwnerMessages.hash(OwnerMessages.SetSetting(999, m, 20, bytes32(uint256(5)), 3, 7, 100))
            ),
            0x8b339799f77c2ad7a7d5edbe18855512ae6152e0477b4d1a41d94c5ee436edf5,
            "SetSetting"
        );
        assertEq(
            OwnerSig.digest(OwnerMessages.hash(OwnerMessages.RequestWithdraw(1, m, 5e6, 3, 7, 100))),
            0xf3b5b592887f34b4221f7e37a3b9bf049db4026c6c680996449fa29561d22122,
            "RequestWithdraw"
        );
    }

    /// A Run of two members and the Create carrying it, pinned the same way (an array of structs is the
    /// keccak256 of its items' struct hashes, concatenated; `Create`'s `run` the Run's struct hash).
    function test_run_digests_pinned_outside_solidity() public pure {
        OwnerMessages.Run memory r;
        r.members = new OwnerMessages.RunMember[](2);
        r.members[0] = OwnerMessages.RunMember(1, address(0xA0), 3);
        r.members[1] = OwnerMessages.RunMember(999, address(0xA1), 0);
        r.runEpoch = 4;
        r.group = 2;
        r.deadline = 100;
        assertEq(
            OwnerSig.digest(OwnerMessages.hash(r)),
            0xfde3f4e07880392938a7bc6d4a175d2cf0a6669289d81e43341b31a68d7959fa,
            "Run"
        );
        assertEq(
            OwnerSig.digest(OwnerMessages.hashCreate(bytes32(uint256(0xC0)), r)),
            0x0dbb8032bd4879e55ad415df06939d383369fbf40281a2028d0cf45ad738ec33,
            "Create"
        );
    }

    /// The kernel's messages, pinned the same way: a Stop of one item, a Transfer of two members, an
    /// Upgrade of one item (an array of structs is the keccak256 of its items' struct hashes, concatenated).
    function test_kernel_digests_pinned_outside_solidity() public pure {
        address m = address(0xA1);
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](1);
        s.items[0] = KernelMessages.StopItem(999, m, 4, 2, 3);
        s.deadline = 100;
        assertEq(
            OwnerSig.digest(KernelMessages.hash(s)),
            0xe8c883eaf641ae5704832024a963b584f5c1efc942f8c6554a83f4644c786bef,
            "Stop"
        );
        KernelMessages.Transfer memory t;
        t.members = new KernelMessages.TransferMember[](2);
        t.members[0] = KernelMessages.TransferMember(1, address(0xA0), 3);
        t.members[1] = KernelMessages.TransferMember(999, m, 3);
        t.newOwner = address(0xB2);
        t.deadline = 100;
        assertEq(
            OwnerSig.digest(KernelMessages.hash(t)),
            0x866a4eba607334ced2d8d35d61495b4b68303c9bc468dc8505a8a5dfed2e1c33,
            "Transfer"
        );
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(999, m, 1, bytes32(uint256(5)), 3, 7);
        u.deadline = 100;
        assertEq(
            OwnerSig.digest(KernelMessages.hash(u)),
            0xd3fcf8a75f30477b9c46d059da5fbe18e59eadbde5127a6e7b87535bab16db0d,
            "Upgrade"
        );
    }

    /// Each hash encodes every field, in the type's order: a change of any field changes it.
    function test_hashes_encode_every_field() public pure {
        address m = address(0xA1);
        OwnerMessages.Allow memory a = OwnerMessages.Allow(999, m, 4, 2, 3, 7, 100);
        assertEq(OwnerMessages.hash(a), keccak256(abi.encode(OwnerMessages.ALLOW_TYPEHASH, 999, m, 4, 2, 3, 7, 100)));
        a.generation = 4;
        assertTrue(
            OwnerMessages.hash(a) != keccak256(abi.encode(OwnerMessages.ALLOW_TYPEHASH, 999, m, 4, 2, 3, 7, 100)),
            "the generation is signed"
        );
        OwnerMessages.SetSetting memory p = OwnerMessages.SetSetting(999, m, 20, bytes32(uint256(5)), 3, 7, 100);
        assertEq(
            OwnerMessages.hash(p),
            keccak256(abi.encode(OwnerMessages.SET_SETTING_TYPEHASH, 999, m, 20, bytes32(uint256(5)), 3, 7, 100))
        );
        p.value = bytes32(uint256(6));
        assertTrue(
            OwnerMessages.hash(p)
                != keccak256(abi.encode(OwnerMessages.SET_SETTING_TYPEHASH, 999, m, 20, bytes32(uint256(5)), 3, 7, 100))
        );
        OwnerMessages.RequestWithdraw memory w = OwnerMessages.RequestWithdraw(1, m, 5e6, 3, 7, 100);
        assertEq(
            OwnerMessages.hash(w), keccak256(abi.encode(OwnerMessages.REQUEST_WITHDRAW_TYPEHASH, 1, m, 5e6, 3, 7, 100))
        );
    }

    function test_owner_namespace_at_its_erc7201_slot() public {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("dltx.strategy.owner")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(OwnerStore.SLOT, slot);
        NonceHarness h = new NonceHarness();
        h.useNonce(42);
        assertEq(uint256(vm.load(address(h), slot)), 42, "lastOwnerNonce, the namespace's first field");
    }

    function test_nonce_only_above_the_last_gaps_allowed() public {
        NonceHarness h = new NonceHarness();
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        h.useNonce(0);
        h.useNonce(5);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        h.useNonce(5);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        h.useNonce(3);
        h.useNonce(9);
        assertEq(h.last(), 9);
    }
}
