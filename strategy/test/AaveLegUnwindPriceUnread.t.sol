// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockERC20} from "./mocks/Mocks.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";

/*
 * The AAVE V3 leg's unwind when AAVE gives no price for the leg's asset (its source reverting, or 0):
 * the step still does its work and records its attempts, the asset reads unsettled rather than dust,
 * and a day of attempts quarantines it unpriced, so the unwind ends.
 */
contract AaveLegUnwindPriceUnreadTest is AaveWorld {
    function u(AaveV3Leg l) internal pure returns (IAaveLegUnwind) {
        return IAaveLegUnwind(address(l));
    }

    function _sentHome(AaveV3Leg l) internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = l.counters();
        return sentTo[0];
    }

    function _unwinding(AaveV3Leg l) internal view returns (bool unwinding) {
        (,,,, unwinding,,) = l.control();
    }

    /// legE stopped, debt-free, holding 1 WETH supplied that cannot come home (no liquidity) and 10 USDC.
    function _stoppedWithStuckAsset() internal {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.prank(_key());
        legE.supply(1e18);
        MockERC20(USDC_ETHEREUM).mint(address(legE), 10e6);
        eth.aave.setLiquidity(address(eth.weth), 0);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
    }

    function _step() internal {
        vm.prank(STRANGER);
        u(legE).unwindStep(0, 0);
    }

    /// AAVE's price for the asset: reverting (`fails`) or 0.
    function _noPrice(bool fails) internal {
        bytes memory call = abi.encodeWithSignature("getAssetPrice(address)", address(eth.weth));
        if (fails) vm.mockCallRevert(address(eth.aave), call, "");
        else vm.mockCall(address(eth.aave), call, abi.encode(uint256(0)));
    }

    function _stepsWithoutPrice(bool fails) internal {
        _stoppedWithStuckAsset();
        _noPrice(fails);
        _step();
        assertEq(_sentHome(legE), 10e6, "the cash went home");
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(legE)), 0);
        LegStatus memory s = u(legE).status();
        assertFalse(s.settled, "no price: the asset is no dust");
        assertTrue(_unwinding(legE), "the unwind goes on");
        for (uint256 i; i < 2; ++i) {
            vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            _noPrice(fails);
            _step();
        }
        s = u(legE).status();
        assertTrue(s.settled && s.quarantined, "a day of attempts: quarantined, unpriced");
        assertFalse(_unwinding(legE), "the unwind ended");
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18, "the asset stays where it is");
    }

    function test_aRevertingPriceUndoesNothingAndQuarantines() public {
        _stepsWithoutPrice(true);
    }

    function test_aZeroPriceIsNoDust() public {
        _stepsWithoutPrice(false);
    }

    /// With AAVE's price read, a holding worth less than the dust still settles at once.
    function test_dustAtAPriceStillSettles() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e9);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        _step();
        assertTrue(u(legE).status().settled, "1 gwei of WETH is dust");
        assertFalse(u(legE).status().quarantined);
    }
}
