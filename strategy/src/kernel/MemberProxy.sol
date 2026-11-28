// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The fixed ERC-1967 proxy of every member of a strategy.
 *
 * No constructor argument, so a member's address is CREATE2(deployer, salt, keccak256(init code)) and
 * never depends on any implementation. Its constructor asks its deployer (`msg.sender`) for the first
 * implementation, `proxyImplementation()`; an answer with no code is refused, so no member points
 * nowhere.
 *
 * The ERC-1967 slot is written by this constructor, and afterwards only by the kernel's own switch to a
 * newer kernel, which the member's owner calls; the kernel's guard reverts any change made by a logic.
 * The proxy has no admin and no function of its own: every
 * call is delegated, value included (`fallback` is payable and there is no `receive`). The proxy refuses
 * no plain transfer itself: it reaches the member's logic, whose own fallback takes no value, and that
 * refusal reverts it.
 *
 * Every member runs the same runtime bytes, so one code hash names a member proxy.
 */

/// What the proxy asks its deployer for, once, in its constructor.
interface IProxyDeployer {
    function proxyImplementation() external view returns (address);
}

contract MemberProxy {
    /// bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    event Upgraded(address indexed implementation);

    constructor() {
        address impl = IProxyDeployer(msg.sender).proxyImplementation();
        if (impl.code.length == 0) revert();
        assembly ("memory-safe") {
            sstore(IMPLEMENTATION_SLOT, impl)
        }
        emit Upgraded(impl);
    }

    fallback() external payable {
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), sload(IMPLEMENTATION_SLOT), 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }
}
