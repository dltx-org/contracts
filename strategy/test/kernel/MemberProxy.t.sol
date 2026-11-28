// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MemberProxy} from "../../src/kernel/MemberProxy.sol";
import {ProxyInitCode} from "../../src/ProxyInitCode.sol";

// The hash of the 64 runtime bytes the pinned init code leaves behind, whatever logic it points at.
bytes32 constant PROXY_RUNTIME_HASH = 0xa21e3b338b4903a0fd92d446160782f40886bdb6851b8a56c24fe7c6feb81742;

contract Impl {
    function ping() external pure returns (uint256) {
        return 42;
    }
}

contract ProxyDeployer {
    address public proxyImplementation;

    constructor(address impl) {
        proxyImplementation = impl;
    }

    function deployPinned() external returns (address p) {
        bytes memory code = ProxyInitCode.INIT_CODE;
        assembly {
            p := create2(0, add(code, 0x20), mload(code), 1)
        }
    }

    function deployBuilt() external returns (address p) {
        p = address(new MemberProxy());
    }
}

contract MemberProxyTest is Test {
    function test_runtime_hash_unchanged() public {
        ProxyDeployer d = new ProxyDeployer(address(new Impl()));
        address p = d.deployPinned();
        assertTrue(p != address(0));
        assertEq(p.codehash, PROXY_RUNTIME_HASH);
        assertEq(Impl(p).ping(), 42);
        address q = d.deployBuilt();
        assertEq(q.codehash, PROXY_RUNTIME_HASH);
        assertEq(Impl(q).ping(), 42);
    }

    function test_init_code_hash_unchanged() public pure {
        assertEq(keccak256(type(MemberProxy).creationCode), ProxyInitCode.HASH);
    }

    function test_refuses_implementation_without_code() public {
        ProxyDeployer d = new ProxyDeployer(address(0xdead));
        assertEq(d.deployPinned(), address(0));
        vm.expectRevert();
        d.deployBuilt();
    }
}
