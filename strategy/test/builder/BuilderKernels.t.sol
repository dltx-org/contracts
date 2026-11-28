// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IBuilder} from "../../src/builder/IBuilder.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {MemberProxy} from "../../src/kernel/MemberProxy.sol";
import {StrategyConfig} from "../../src/Types.sol";
import {BuilderWorld} from "./BuilderWorld.sol";
import {Kernel2} from "../kernel/mocks/NextKernels.sol";

/*
 * Each member's kernel, named by the owner's configuration: the newest at `create`, exactly the named one
 * at `createRemote`, its code and number checked, and handed to the proxy only during its creation.
 */
contract BuilderKernelsTest is BuilderWorld {
    Kernel2 internal k2;

    function setUp() public virtual override {
        super.setUp();
        k2 = new Kernel2();
    }

    function _impl(address m) internal view returns (address) {
        return address(uint160(uint256(vm.load(m, IMPL_SLOT))));
    }

    function _named(StrategyConfig memory c, bytes32 id) internal pure returns (StrategyConfig memory) {
        for (uint256 i; i < c.kernels.length; ++i) {
            c.kernels[i] = id;
        }
        return c;
    }

    // ── create ───────────────────────────────────────────────────────────────────────────────────────

    function test_create_on_the_newest_kernel() public {
        StrategyConfig memory c = _arbConfig();
        address hub = _create(c);
        assertEq(_impl(hub), address(kernel));
        assertEq(_impl(_member(c, 1)), address(kernel));
        assertEq(vm.load(address(builder), bytes32(0)), bytes32(0), "pendingKernel empty after the creation");
        vm.expectRevert(IBuilder.NoKernel.selector);
        builder.proxyImplementation();
    }

    function test_create_on_a_newer_kernel_named() public {
        bytes32 id2 = _kernelRelease(2, address(k2));
        StrategyConfig memory c = _named(_arbConfig(), id2);
        address hub = _create(c);
        assertEq(_impl(hub), address(k2));
        assertEq(_impl(_member(c, 1)), address(k2));
        assertEq(Kernel(payable(hub)).kernelNumber(), 2);
        assertEq(Kernel(payable(hub)).owner(), owner);
    }

    function test_create_refuses_a_kernel_not_newest() public {
        _kernelRelease(2, address(k2));
        _expectCreateRevert(_arbConfig(), IBuilder.NotNewest.selector);
    }

    function test_create_refuses_a_kernel_not_listed() public {
        StrategyConfig memory c = _named(_arbConfig(), keccak256("nothing"));
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        // a logic release is no kernel
        c = _named(_arbConfig(), _arbConfig().releases[0]);
        _expectCreateRevert(c, IBuilder.NotListed.selector);
        // a retired kernel
        _retire(kernelRelease);
        _expectCreateRevert(_arbConfig(), IBuilder.NotListed.selector);
    }

    /// An older kernel listed under a higher number.
    function test_number_mismatch() public {
        bytes32 id = _kernelRelease(2, address(new Kernel()));
        _expectCreateRevert(_named(_arbConfig(), id), IBuilder.NumberMismatch.selector);
    }

    function test_kernel_code_checked() public {
        bytes32 id = _list(2, _line(), abi.encode(uint32(2), address(k2), keccak256("other")));
        _expectCreateRevert(_named(_arbConfig(), id), IBuilder.BadKernel.selector);
        id = _list(2, _line(), abi.encode(uint32(3), address(0xC0DE), bytes32(0)));
        _expectCreateRevert(_named(_arbConfig(), id), IBuilder.BadKernel.selector);
        address d = address(0x7702);
        vm.etch(d, abi.encodePacked(hex"ef0100", address(k2)));
        id = _list(2, _line(), abi.encode(uint32(4), d, d.codehash));
        _expectCreateRevert(_named(_arbConfig(), id), IBuilder.BadKernel.selector);
    }

    function test_one_kernel_per_member() public {
        StrategyConfig memory c = _arbConfig();
        c.kernels = new bytes32[](1);
        c.kernels[0] = kernelRelease;
        _expectCreateRevert(c, IBuilder.BadConfig.selector);
    }

    /// The named kernel is in the configuration's hash, so in every member's address.
    function test_address_changes_with_the_kernel_release() public {
        bytes32 id2 = _kernelRelease(2, address(k2));
        StrategyConfig memory a = _arbConfig();
        StrategyConfig memory b = _named(_arbConfig(), id2);
        assertTrue(_hash(a) != _hash(b));
        for (uint256 i; i < 2; ++i) {
            assertTrue(_member(a, i) != _member(b, i));
        }
    }

    // ── createRemote ─────────────────────────────────────────────────────────────────────────────────

    /// A remote member is created on exactly its named kernel, even once a newer one is listed.
    function test_create_remote_on_the_named_kernel() public {
        StrategyConfig memory c = _spreadConfig();
        _kernelRelease(2, address(k2));
        vm.chainId(ETH);
        address leg = builder.createRemote(owner, c, 1);
        assertEq(_impl(leg), address(kernel));
        assertEq(vm.load(address(builder), bytes32(0)), bytes32(0));
    }

    function test_create_remote_refuses_a_retired_kernel() public {
        StrategyConfig memory c = _spreadConfig();
        _retire(kernelRelease);
        vm.chainId(ETH);
        vm.expectRevert(IBuilder.NotListed.selector);
        builder.createRemote(owner, c, 1);
    }

    /// A remote member named on another kernel than its hub's: each on its own.
    function test_remote_member_on_another_kernel_than_its_hub() public {
        bytes32 id2 = _kernelRelease(2, address(k2));
        StrategyConfig memory c = _named(_spreadConfig(), id2);
        c.kernels[2] = kernelRelease; // the HyperEVM leg stays on kernel 1
        address hub = _create(c);
        vm.chainId(HL);
        address leg = builder.createRemote(owner, c, 2);
        assertEq(_impl(hub), address(k2));
        assertEq(_impl(leg), address(kernel));
    }

    // ── the proxy's question ─────────────────────────────────────────────────────────────────────────

    /// A proxy created by the builder outside a creation finds no kernel to take.
    function test_no_kernel_outside_a_creation() public {
        vm.prank(address(builder));
        vm.expectRevert(IBuilder.NoKernel.selector);
        new MemberProxy();
    }

    function _line() internal pure returns (bytes32) {
        return keccak256("dltx.kernel.line");
    }
}
