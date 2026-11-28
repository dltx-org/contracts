// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {TestTypedLeg} from "./TestLeg.sol";
import {LegStatus} from "../../src/lib/StrategyMessages.sol";
import {MemberTypes} from "../../src/Types.sol";

/*
 * A same-chain leg for a test-only kind: a leg on the hub's chain (as member type AAVE_V3_ETHEREUM) with
 * no market at all. It reads no profile and no parameter, and reads as settled once it holds no more
 * than dust.
 */
contract LocalTestLeg is TestTypedLeg {
    constructor(address usdc) TestTypedLeg(usdc, MemberTypes.AAVE_V3_ETHEREUM) {}

    function status() external view override returns (LegStatus memory) {
        return _status();
    }

    /// Settled once it holds dust at most.
    function _status() internal view override returns (LegStatus memory) {
        return _legStatus(_usdcHeld() <= DUST_USDC, false, 0);
    }
}
