// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ReferralCode} from "../../src/lib/ReferralCode.sol";
import {IRegistry} from "../../src/registry/IRegistry.sol";
import {Registry} from "../../src/registry/Registry.sol";

/// The registry's referral code: set by the admin at once, its rule (1 to 20 bytes of ASCII capitals
/// and digits, left-aligned, zeros after), zero allowed as no code.
contract RegistryReferralCodeTest is Test {
    Registry reg;
    address admin = address(0xA11CE);

    function setUp() public {
        reg = new Registry(admin);
    }

    function _set(bytes32 code) internal {
        vm.prank(admin);
        reg.setReferralCode(code);
    }

    function _refused(bytes32 code) internal {
        vm.prank(admin);
        vm.expectRevert(IRegistry.BadReferralCode.selector);
        reg.setReferralCode(code);
    }

    function test_noCodeAtFirst() public view {
        assertEq(reg.referralCode(), bytes32(0));
    }

    function test_theAdminSetsItAtOnceWithItsEvent() public {
        vm.expectEmit(address(reg));
        emit IRegistry.ReferralCodeSet(bytes32(0), bytes32("DLTX"));
        _set("DLTX");
        assertEq(reg.referralCode(), bytes32("DLTX"));
        vm.expectEmit(address(reg));
        emit IRegistry.ReferralCodeSet(bytes32("DLTX"), bytes32("A1"));
        _set("A1");
        assertEq(reg.referralCode(), bytes32("A1"));
    }

    /// Zero is allowed: the referral off for attempts made from then on.
    function test_zeroTurnsItOff() public {
        _set("DLTX");
        vm.expectEmit(address(reg));
        emit IRegistry.ReferralCodeSet(bytes32("DLTX"), bytes32(0));
        _set(0);
        assertEq(reg.referralCode(), bytes32(0));
    }

    function test_onlyTheAdmin() public {
        address[2] memory others = [address(0xB0B), address(0)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(IRegistry.NotAllowed.selector);
            reg.setReferralCode("DLTX");
        }
        assertEq(reg.referralCode(), bytes32(0));
    }

    function test_theShortestAndTheLongestCode() public {
        _set("A");
        assertEq(reg.referralCode(), bytes32("A"));
        _set("9");
        _set("ABCDEFGHIJ0123456789");
        assertEq(ReferralCode.lengthOf(reg.referralCode()), 20);
    }

    function test_aMalformedCodeIsRefused() public {
        _set("DLTX");
        _refused("dltx"); // lowercase
        _refused("DLTx");
        _refused("DL TX"); // a space
        _refused("DL-X");
        _refused("DL\x00TX"); // an interior zero
        _refused(bytes32(uint256(1))); // right-aligned: zeros before its byte
        _refused("ABCDEFGHIJ0123456789X"); // 21 bytes
        _refused(bytes32(type(uint256).max));
        _refused(bytes32(abi.encodePacked("DLTX", bytes1(0x80))));
        assertEq(reg.referralCode(), bytes32("DLTX"), "unchanged");
    }

    /// Every byte other than an ASCII capital or digit, alone or after a valid byte, is refused; every
    /// capital and digit is admitted.
    function test_theCharsetByteByByte() public {
        for (uint256 b = 1; b < 256; ++b) {
            bool ok = (b >= 0x41 && b <= 0x5a) || (b >= 0x30 && b <= 0x39);
            bytes32 alone = bytes32(bytes1(uint8(b)));
            bytes32 after_ = bytes32(abi.encodePacked("A", bytes1(uint8(b))));
            assertEq(ReferralCode.isValid(alone), ok);
            assertEq(ReferralCode.isValid(after_), ok);
            if (ok) {
                _set(after_);
            } else {
                _refused(alone);
                _refused(after_);
            }
        }
    }

    function test_lengthOf() public pure {
        assertEq(ReferralCode.lengthOf(0), 0);
        assertEq(ReferralCode.lengthOf("A"), 1);
        assertEq(ReferralCode.lengthOf("DL\x00TX"), 5);
        assertEq(ReferralCode.lengthOf(bytes32(uint256(1))), 32);
        assertFalse(ReferralCode.isValid(0));
    }
}
