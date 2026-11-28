// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";

contract OwnerSigHarness {
    function domain() external pure returns (bytes32) {
        return OwnerSig.domainSeparator();
    }

    function digest(bytes32 h) external pure returns (bytes32) {
        return OwnerSig.digest(h);
    }

    function check(address owner, bytes32 d, bytes memory sig) external view returns (bool) {
        return OwnerSig.isOwnerSignature(owner, d, sig);
    }
}

contract MockWallet {
    bytes4 public magic;
    bool public shortReturn;

    constructor(bytes4 m, bool s) {
        magic = m;
        shortReturn = s;
    }

    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4) {
        bytes4 m = magic;
        if (shortReturn) {
            assembly {
                return(0, 0)
            }
        }
        return m;
    }
}

/// An ERC-1271 wallet that reverts (0), returns the magic word and trailing bytes (1), floods return data
/// behind the magic word (2), returns 31 bytes of the magic word (3), or 64 bytes behind another word (4).
contract OddWallet {
    uint8 public mode;

    constructor(uint8 m) {
        mode = m;
    }

    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4) {
        uint8 m = mode;
        if (m == 0) revert("no");
        if (m == 1) {
            assembly {
                mstore(0, 0x1626ba7e00000000000000000000000000000000000000000000000000000000)
                mstore(0x20, 0)
                return(0, 0x40)
            }
        }
        if (m == 3) {
            assembly {
                mstore(0, 0x1626ba7e00000000000000000000000000000000000000000000000000000000)
                return(0, 31)
            }
        }
        if (m == 4) {
            assembly {
                mstore(0, 0x1626ba7f00000000000000000000000000000000000000000000000000000000)
                mstore(0x20, 0x1626ba7e00000000000000000000000000000000000000000000000000000000)
                return(0, 0x40)
            }
        }
        assembly {
            mstore(0, 0x1626ba7e00000000000000000000000000000000000000000000000000000000)
            return(0, 0x40000)
        }
    }
}

contract OwnerSigTest is Test {
    OwnerSigHarness h = new OwnerSigHarness();
    uint256 constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function test_digest_is_eip712() public view {
        bytes32 s = keccak256("struct");
        assertEq(h.digest(s), keccak256(abi.encodePacked("\x19\x01", h.domain(), s)));
    }

    function test_ecdsa_owner_accepted() public view {
        uint256 pk = 0xA11CE;
        bytes32 d = keccak256("message");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        assertTrue(h.check(vm.addr(pk), d, abi.encodePacked(r, s, v)));
        assertFalse(h.check(vm.addr(pk + 1), d, abi.encodePacked(r, s, v)));
    }

    function test_high_s_refused() public view {
        uint256 pk = 0xA11CE;
        bytes32 d = keccak256("message");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        bytes32 s2 = bytes32(N - uint256(s));
        uint8 v2 = v == 27 ? 28 : 27;
        // exactly one of the two forms is low-s; the high-s form is refused, the low-s form accepted
        bool a = h.check(vm.addr(pk), d, abi.encodePacked(r, s, v));
        bool b = h.check(vm.addr(pk), d, abi.encodePacked(r, s2, v2));
        assertTrue(a != b);
        if (uint256(s) > N / 2) assertFalse(a);
        else assertFalse(b);
    }

    /// A contract owner's ERC-1271 answer counts on whatever chain the owner has code.
    function test_erc1271_on_any_chain() public {
        MockWallet w = new MockWallet(0x1626ba7e, false);
        uint256[3] memory chains = [uint256(1), 42161, 999];
        for (uint256 i; i < 3; ++i) {
            vm.chainId(chains[i]);
            assertTrue(h.check(address(w), keccak256("m"), hex"1234"));
        }
    }

    /// The domain names no chain: the same separator, so the same digest, on every chain.
    function test_domain_has_no_chain() public {
        bytes32 d = keccak256(
            abi.encode(keccak256("EIP712Domain(string name,string version)"), keccak256("DLTX Owner"), keccak256("1"))
        );
        vm.chainId(1);
        assertEq(h.domain(), d);
        vm.chainId(999);
        assertEq(h.domain(), d);
    }

    function test_erc1271_wrong_magic_refused() public {
        vm.chainId(1);
        assertFalse(h.check(address(new MockWallet(0xffffffff, false)), keccak256("m"), hex"1234"));
        assertFalse(h.check(address(new MockWallet(0x1626ba7e, true)), keccak256("m"), hex"1234"));
    }

    function test_eoa_without_valid_ecdsa_refused() public {
        vm.chainId(1);
        assertFalse(h.check(address(0xBEEF), keccak256("m"), hex"1234"));
    }

    function test_wrong_length_signatures_refused() public view {
        uint256 pk = 0xA11CE;
        bytes32 d = keccak256("message");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        // the compact 64-byte form of a valid signature is refused, and so is a 66-byte one
        bytes32 vs = bytes32(uint256(s) | (uint256(v - 27) << 255));
        assertFalse(h.check(vm.addr(pk), d, abi.encodePacked(r, vs)));
        assertFalse(h.check(vm.addr(pk), d, abi.encodePacked(r, s, v, uint8(0))));
        assertTrue(h.check(vm.addr(pk), d, abi.encodePacked(r, s, v)));
    }

    /// The answer counts when the call succeeds with at least 32 bytes whose first word is exactly the
    /// magic value, trailing bytes ignored (as OpenZeppelin's `SignatureChecker` reads it); a revert, a
    /// short answer or another first word does not.
    function test_erc1271_answer_shapes() public {
        vm.chainId(1);
        assertFalse(h.check(address(new OddWallet(0)), keccak256("m"), hex"1234"));
        assertTrue(h.check(address(new OddWallet(1)), keccak256("m"), hex"1234"));
        assertFalse(h.check(address(new OddWallet(3)), keccak256("m"), hex"1234"));
        assertFalse(h.check(address(new OddWallet(4)), keccak256("m"), hex"1234"));
        OddWallet flood = new OddWallet(2);
        uint256 g = gasleft();
        assertTrue(h.check(address(flood), keccak256("m"), hex"1234"));
        uint256 used = g - gasleft();
        emit log_named_uint("check against 256 KiB of return data", used);
        // the wallet pays for its own 256 KiB; the check never copies them into its own memory
        assertLt(used, 260_000);
    }
}
