// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {Domains} from "./Helpers.sol";

/*
 * The unwind's close order bounded in value: at most half Hyperliquid's maximum market order value for the
 * perp's maximum leverage, at the oracle, in whole size steps; a larger position closes over the paced
 * steps that follow, each reading the position again.
 */
contract HyperliquidLegUnwindCloseBoundTest is HyperCoreWorld {
    /// The strategy stopped by its owner with a short of `steps` size steps open.
    function _stoppedShort(int64 steps) internal {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-steps, EQUITY);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
    }

    /// One unwind step: the size of the order it sent (1e-8), none when it sent no order.
    function _stepSize() internal returns (uint64) {
        uint256 n = _count();
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(address(legH)).unwindStep();
        if (_count() == n) return 0;
        (uint24 id, bytes memory body) = _action(n);
        assertEq(id, 1, "an order");
        (,,, uint64 sz, bool ro,,) = abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
        assertTrue(ro, "reduce-only");
        return sz;
    }

    /// The bound in size steps at the world's oracle price.
    function _most(uint256 usd) internal pure returns (uint64) {
        return uint64(usd * 1e6 / PX);
    }

    function _boundAt(uint8 maxLev, uint256 usd) internal {
        _stoppedShort(int64(uint64(_most(usd))) * 10);
        core.setMaxLeverage(PERP, maxLev); // as HyperCore answers it at the step
        assertEq(_stepSize(), _most(usd) * STEP, "the order at the tier's bound");
    }

    function test_theBoundFollowsTheTier() public {
        _boundAt(40, 15_000_000);
    }

    function test_theBoundAt20x() public {
        _boundAt(20, 2_500_000);
    }

    function test_theBoundAt10x() public {
        _boundAt(10, 1_000_000);
    }

    function test_theBoundBelow10x() public {
        _boundAt(5, 250_000);
    }

    /// A position worth three times the bound closes in three paced steps, each sending the bound.
    function test_aLargePositionClosesOverPacedSteps() public {
        uint64 most = _most(15_000_000);
        _stoppedShort(int64(most) * 3);
        for (uint256 i; i < 3; ++i) {
            assertEq(_stepSize(), most * STEP, "one bound's worth");
            core.setPosition(address(legH), uint16(PERP), -int64(most) * int64(uint64(2 - i))); // the fill
            vm.roll(vm.getBlockNumber() + 20);
        }
        assertEq(_stepSize(), 0, "flat: no order");
    }

    /// A position under the bound goes whole in one order.
    function test_aSmallPositionClosesInOne() public {
        _stoppedShort(400_000);
        assertEq(_stepSize(), 400_000 * STEP, "the whole position");
    }
}
