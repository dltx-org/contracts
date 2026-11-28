// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../src/kernel/Kernel.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {KernelWorld} from "./KernelWorld.sol";

/// A successor listed by its address and code hash: a listing by address alone, a registry whose code
/// changed since its listing, and an EIP-7702 delegation are no successor.
contract KernelSuccessorCodeTest is KernelWorld {
    uint64 internal constant GROUP = 9;

    function _keyed() internal returns (Registry next) {
        next = new Registry(admin);
        vm.prank(admin);
        next.setExecutionKey(GROUP, address(0xE7EC));
    }

    function test_aSuccessorListedByItsAddressAloneIsNone() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        _listed(reg, 4, bytes32(0), abi.encode(address(next)));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(next));
        _successor(reg, address(next));
        vm.prank(owner);
        k().migrate(address(next));
        assertEq(k().registry(), address(next));
    }

    function test_aSuccessorWhoseCodeChangedSinceItsListingIsNone() public {
        m().setGroup(GROUP);
        Registry next = _keyed();
        _successor(reg, address(next));
        // the same address, other code (its storage kept): the listing names the code it had
        vm.etch(address(next), abi.encodePacked(address(next).code, hex"00"));
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(address(next));
        assertEq(k().registry(), address(reg));
    }

    function test_aDelegatedSuccessorIsNone() public {
        m().setGroup(GROUP);
        Registry target = _keyed();
        address eoa = address(0xDE1E6A7E);
        vm.etch(eoa, abi.encodePacked(hex"ef0100", address(target)));
        _successor(reg, eoa);
        vm.prank(owner);
        vm.expectRevert(Kernel.NotSuccessor.selector);
        k().migrate(eoa);
        assertEq(k().registry(), address(reg));
    }
}
