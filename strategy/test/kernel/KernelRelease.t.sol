// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {KernelWorld} from "./KernelWorld.sol";

/// A release whose logic is an EIP-7702 delegation is refused at every step that reads a release.
contract KernelReleaseTest is KernelWorld {
    address internal delegated = address(0xDE1E6A7E);

    function _designate(address account, address to) internal {
        vm.etch(account, abi.encodePacked(hex"ef0100", to));
    }

    function test_initialize_refuses_delegated_logic() public {
        _designate(delegated, address(v2));
        bytes32 line = keccak256("delegated line");
        bytes32 r = _listed(reg, 2, line, abi.encode(uint32(1), delegated, delegated.codehash));
        vm.expectRevert(Kernel.DelegatedCode.selector);
        deployer.create(bytes32(uint256(77)), owner, address(reg), line, r, abi.encode(uint256(5)));
    }

    function test_upgrade_refuses_delegated_logic() public {
        _designate(delegated, address(v2));
        bytes32 r2 = _version(2, delegated);
        vm.prank(owner);
        vm.expectRevert(Kernel.DelegatedCode.selector);
        k().upgrade(r2);
        KernelMessages.Upgrade memory u = _one(1, r2, 0);
        bytes memory sig = _sign(ownerPk, _upgradeDigest(u));
        vm.expectRevert(Kernel.DelegatedCode.selector);
        k().upgradeSigned(u, sig);
        assertEq(k().nonce(), 0);
        assertEq(k().logic(), address(v1));
    }

    function test_upgrade_refuses_logic_delegated_after_listing() public {
        bytes32 r2 = _version(2, address(v2));
        _designate(address(v2), address(v3));
        vm.prank(owner);
        vm.expectRevert(Kernel.DelegatedCode.selector);
        k().upgrade(r2);
        assertEq(k().logic(), address(v1));
        assertEq(k().number(), 1);
    }
}
