// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Kernel} from "../../../src/kernel/Kernel.sol";

/// The kernel's own source with its number 2: a later kernel on the kernel line.
contract Kernel2 is Kernel {
    function kernelNumber() public pure override returns (uint32) {
        return 2;
    }
}

/// The kernel's own source with its number 3.
contract Kernel3 is Kernel {
    function kernelNumber() public pure override returns (uint32) {
        return 3;
    }
}

/// A kernel whose number read burns every gas it is given.
contract HeavyNumberKernel is Kernel {
    function kernelNumber() public pure override returns (uint32) {
        uint256 x;
        for (uint256 i; i < 10_000; ++i) {
            x = uint256(keccak256(abi.encode(x, i)));
        }
        return x == 0 ? 1 : 2;
    }
}
