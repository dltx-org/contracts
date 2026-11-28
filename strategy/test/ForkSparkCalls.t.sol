// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ForkSparkWorld, IRoundsRead} from "./fixtures/ForkSparkWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {IAaveOracle, IAavePool, IERC20} from "../src/interfaces/Protocols.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";
import {Domains} from "./Helpers.sol";

interface IAaveAddressesRead {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
}

/*
 * The family leg on Spark's pool, call by call (runs with MAINNET_RPC_URL): its constructor accepts the
 * deployment reading a reserve's cash from its aToken and refuses the one reading virtual accounting;
 * the key's sale on the set's first pool, supply, e-mode, borrow and repay with collateral through the
 * receiver; `status()` within the hub's read; then each unwind part on its own (the leg's own call), the
 * debt repaid from the leg's USDC, from its aUSDC, by a sale and through the receiver, the collateral and
 * the aUSDC withdrawn, the asset sold, the USDC home, the reward parts with nothing to do, and a step
 * that leaves the leg settled; the fallback's withdrawal held to the reserve's cash.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkSparkCallsTest is ForkSparkWorld {
    uint256 internal constant STATUS_GAS = 150_000;

    bool internal live;
    address internal hub;
    address internal leg;
    address internal aUsdc;
    address internal vDebt;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(5);
        aUsdc = IAavePool(SPARK_POOL).getReserveData(USDC_E).aTokenAddress;
        vDebt = IAavePool(SPARK_POOL).getReserveData(USDC_E).variableDebtTokenAddress;
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_sparkRefusesTheVirtualDeployment() public onFork {
        AaveDeployment memory d = _legDeployment();
        d.virtualLiquidity = true;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        new AaveV3LegUnwindResidue(d);
    }

    /// Spark's WETH source answers no `getRoundData`; the leg's latest read needs none, so it finds the
    /// source fresh, and its creation on the profile was accepted.
    function test_sparkSourceRevertsGetRoundDataAndTheLegReadsItsLatest() public onFork {
        address src = _wethSource();
        (uint80 id,,, uint256 updatedAt,) = IRoundsRead(src).latestRoundData();
        assertEq(updatedAt, block.timestamp, "the aggregate reports now: the age check is vacuous here");
        vm.expectRevert();
        IRoundsRead(src).getRoundData(id);
        assertEq(Kernel(payable(leg)).logic(), legImpl(), "the leg made on the section at the creation");
    }

    function test_sparkEveryLegCall() public onFork {
        _lever();
        // the key's repay with collateral through the receiver built for Spark's pool
        uint256 debt = IERC20(vDebt).balanceOf(leg);
        (,,,,, uint256 hf) = IAavePool(SPARK_POOL).getUserAccountData(leg);
        uint256 maxColl = _maxCollateral(300e6);
        vm.prank(key());
        AaveV3LegMarket(leg).repayWithCollateral(0, 300e6, maxColl);
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), debt - 300e6, 2, "300 USDC repaid with collateral");
        (,,,,, uint256 hfAfter) = IAavePool(SPARK_POOL).getUserAccountData(leg);
        assertGt(hfAfter, hf);
        // aUSDC at the leg, for the unwind's repay with aTokens
        _supplyUsdcFor(leg, 100e6);

        LegStatus memory st = IAaveLegUnwind(leg).status();
        assertFalse(st.settled);
        assertGt(IAaveLegUnwind(leg).owed(), 0, "its USDC and aUSDC cover part of the debt: the hub owes the rest");

        _stop();
        // part 1: the leg's own USDC to the debt
        debt = IERC20(vDebt).balanceOf(leg);
        uint256 own = IERC20(USDC_E).balanceOf(leg);
        assertGt(own, 0);
        _partByLeg(1, 0);
        assertEq(IERC20(USDC_E).balanceOf(leg), 0, "part 1");
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), debt - own, 2);
        // part 2: the aUSDC to the debt
        debt = IERC20(vDebt).balanceOf(leg);
        _partByLeg(2, 0);
        assertLe(IERC20(aUsdc).balanceOf(leg), 1, "part 2");
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), debt - 100e6, 2);
        // part 4: 200 USDC of the debt by a sale of collateral, the withdrawal capped at the reserve's cash
        debt = IERC20(vDebt).balanceOf(leg);
        uint256 coll = IERC20(SP_WETH).balanceOf(leg);
        _partByLeg(4, 200e6);
        assertLt(IERC20(SP_WETH).balanceOf(leg), coll, "part 4 withdrew collateral");
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), debt - 200e6, 2e6, "part 4 repaid about 200 USDC");
        // part 3: the rest through the receiver
        _partByLeg(3, 0);
        assertEq(IERC20(vDebt).balanceOf(leg), 0, "part 3");
        // aUSDC once more, for part 10
        _supplyUsdcFor(leg, 50e6);
        // part 5: the collateral withdrawn; part 10: the aUSDC withdrawn
        _partByLeg(5, 0);
        assertEq(IERC20(SP_WETH).balanceOf(leg), 0, "part 5");
        _partByLeg(10, 0);
        assertEq(IERC20(aUsdc).balanceOf(leg), 0, "part 10");
        // part 6: the asset sold
        assertGt(IERC20(WETH_E).balanceOf(leg), 0);
        _partByLeg(6, 0);
        assertEq(IERC20(WETH_E).balanceOf(leg), 0, "part 6");
        // part 7: the USDC to the hub beside
        uint256 atHub = IERC20(USDC_E).balanceOf(hub);
        uint256 usdc = IERC20(USDC_E).balanceOf(leg);
        assertGt(usdc, 0);
        _partByLeg(7, 0);
        assertEq(IERC20(USDC_E).balanceOf(leg), 0, "part 7");
        assertEq(IERC20(USDC_E).balanceOf(hub), atHub + usdc);
        // parts 8 and 9: no rewards path, nothing to do
        vm.startPrank(leg);
        AaveV3LegRewards(leg).rewardPart(8);
        AaveV3LegRewards(leg).rewardPart(9);
        vm.stopPrank();
        // a step leaves the leg settled and ends the unwind
        vm.prank(STRANGER);
        IAaveLegUnwind(leg).unwindStep(0, 0);
        assertTrue(IAaveLegUnwind(leg).status().settled, "settled");
        (,, bool unwinding) = _control(leg);
        assertFalse(unwinding, "the unwind ended");
    }

    /// The fallback's withdrawal on Spark is held to the WETH spWETH holds, and refused at none.
    function test_sparkReleasableCapsAtCash() public onFork {
        _lever();
        _stop();
        _partByLeg(1, 0);
        uint256 coll = IERC20(SP_WETH).balanceOf(leg);
        uint256 debt = IERC20(vDebt).balanceOf(leg);
        deal(WETH_E, SP_WETH, 0.01 ether);
        _partByLeg(4, 0);
        assertApproxEqAbs(coll - IERC20(SP_WETH).balanceOf(leg), 0.01 ether, 1, "the reserve's cash, no more");
        assertEq(IERC20(WETH_E).balanceOf(SP_WETH), 0);
        assertLt(IERC20(vDebt).balanceOf(leg), debt, "what it sold repaid");
        deal(WETH_E, SP_WETH, 0);
        vm.prank(leg);
        vm.expectRevert(AaveV3LegState.NoLiquidity.selector);
        IAaveLegUnwind(leg).unwindPart(4, 0);
    }

    function test_sparkStatusGasUnderReadCap() public onFork {
        _lever();
        _assertColdCalls();
        LegStatus memory s = IAaveLegUnwind(leg).status{gas: STATUS_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("AAVE leg status() on Spark's pool, levered, cold: gas", used);
        assertFalse(s.settled);
        assertLt(used, STATUS_GAS);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The hub's 5,000 USDC, its creation's, to the leg, bought into WETH on the set's first pool and
    /// supplied; e-mode 0; 2,000 USDC borrowed, 1,500 of it bought into WETH and supplied, 500 left at the
    /// leg.
    function _lever() internal {
        vm.startPrank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        AaveV3Leg(payable(leg)).setEMode(0);
        IAaveLegUnwind(leg).borrow(2_000e6);
        AaveV3LegMarket(leg).swap(0, false, 1_500e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        vm.stopPrank();
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), 2_000e6, 2);
        assertEq(IERC20(USDC_E).balanceOf(leg), 500e6);
    }

    /// The owner stops the strategy: the leg beside the hub revoked and unwinding.
    function _stop() internal {
        vm.prank(OWNER());
        _ownerStop(hub);
        (, bool revoked, bool unwinding) = _control(leg);
        assertTrue(revoked && unwinding);
    }

    /// One unwind part, as the leg's own call: it must not revert.
    function _partByLeg(uint8 part, uint256 arg) internal {
        vm.prank(leg);
        IAaveLegUnwind(leg).unwindPart(part, arg);
    }

    /// `amount` USDC supplied to Spark for `who` by a stranger: aUSDC at `who`.
    function _supplyUsdcFor(address who, uint256 amount) internal {
        deal(USDC_E, STRANGER, amount, true);
        vm.startPrank(STRANGER);
        IERC20(USDC_E).approve(SPARK_POOL, amount);
        IAavePool(SPARK_POOL).supply(USDC_E, amount, who, 0);
        vm.stopPrank();
    }

    /// The most spWETH that may pay `debt` USDC at Spark's oracle with the owner's 1 % bound.
    function _maxCollateral(uint256 debt) internal view returns (uint256) {
        IAaveOracle o =
            IAaveOracle(IAaveAddressesRead(IAaveAddressesRead(SPARK_POOL).ADDRESSES_PROVIDER()).getPriceOracle());
        return debt * o.getAssetPrice(USDC_E) * 1e18 * 10_100 / (o.getAssetPrice(WETH_E) * 1e6 * 10_000);
    }
}
