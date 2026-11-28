// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/*
 * The edge cases on the forks: six on each venue (a supply cap that refuses the re-supply, a call
 * without an allowance then a retry in the same transaction, a failed swap rolled back, a flash loan
 * started by someone else, repeated calls and their approvals, an amount above the live debt) and two
 * on WBTC collateral (Aave V3 Arbitrum, 8 decimals).
 *
 * They share the main tests' fixture, not its cases: `EdgeCasesBtc` runs its own two only (the main tests' cases are
 * sized in ETH). The fixture's `WETH` is the collateral, WBTC on `EdgeCasesBtc`.
 */
import {RepayWithCollateralForkBase, IReceiver, IAddressesProvider, IAllowance} from "./RepayWithCollateral.t.sol";
import {IERC20, IPool} from "../src/RepayWithCollateral.sol";

abstract contract EdgeCases is RepayWithCollateralForkBase {
    function test_edge_supplyCapFallback() public {
        openAtLtvCeiling(1 ether);
        uint256 r = debtOf(user) / 10;
        IPool.ReserveConfigurationMap memory cfg = pool.getConfiguration(WETH);
        cfg.data = (cfg.data & ~(((uint256(1) << 36) - 1) << 116)) | (uint256(1) << 116);
        vm.prank(IAddressesProvider(pool.ADDRESSES_PROVIDER()).getPoolConfigurator());
        pool.setConfiguration(WETH, cfg);
        uint256 before = IERC20(WETH).balanceOf(user);
        (uint256 paid,) = repay(r);
        assertApproxEqAbs(paid, r, 1);
        assertGt(IERC20(WETH).balanceOf(user), before, "fallback returns unspent collateral");
        assertEq(IAllowance(WETH).allowance(address(rwc), POOL_ADDR), 0);
        assertNoResidue();
    }

    function test_edge_noAllowanceRollbackThenRetry() public {
        openAtLtvCeiling(1 ether);
        uint256 debt = debtOf(user);
        uint256 collateral = IERC20(aWeth).balanceOf(user);
        uint256 r = debt / 10;
        uint256 maxIn = sizePull(r);
        vm.prank(user);
        vm.expectRevert();
        rwc.repayWithCollateral(WETH, USDC, r, maxIn, FEE);
        assertEq(debtOf(user), debt);
        assertEq(IERC20(aWeth).balanceOf(user), collateral);
        assertNoResidue();
        repay(r); // reverted transient lock must not poison a later call in this transaction
        assertNoResidue();
    }

    function test_edge_swapFailureRollback() public {
        openAtLtvCeiling(1 ether);
        uint256 debt = debtOf(user);
        uint256 collateral = IERC20(aWeth).balanceOf(user);
        uint256 r = debt / 10;
        uint256 small = quoteIn(r + premiumOn(r)) / 2;
        allowPull(small);
        vm.prank(user);
        vm.expectRevert();
        rwc.repayWithCollateral(WETH, USDC, r, small, FEE);
        assertEq(debtOf(user), debt);
        assertEq(IERC20(aWeth).balanceOf(user), collateral);
        assertEq(IAllowance(aWeth).allowance(user, address(rwc)), small, "the rolled-back call spent no allowance");
        assertNoResidue();
        repay(r);
    }

    function test_edge_foreignFlashInitiator() public {
        openAtLtvCeiling(1 ether);
        uint256 debt = debtOf(user);
        uint256 collateral = IERC20(aWeth).balanceOf(user);
        vm.prank(user);
        IERC20(aWeth).approve(address(rwc), type(uint256).max);
        vm.prank(makeAddr("foreign initiator"));
        vm.expectRevert(IReceiver.NotInitiator.selector);
        pool.flashLoanSimple(address(rwc), USDC, 100e6, bytes(""), 0);
        assertEq(debtOf(user), debt);
        assertEq(IERC20(aWeth).balanceOf(user), collateral);
        assertNoResidue();
    }

    function test_edge_repeatedCallsAndApprovals() public {
        openAtLtvCeiling(1 ether);
        uint256 debt = debtOf(user);
        uint256 r = debt / 10;
        (uint256 first,) = repay(r);
        (uint256 second,) = repay(r / 2);
        assertApproxEqAbs(first, r, 1);
        assertApproxEqAbs(second, r / 2, 1);
        assertApproxEqAbs(debtOf(user), debt - first - second, 3);
        assertEq(IAllowance(USDC).allowance(address(rwc), POOL_ADDR), 0);
        assertEq(IAllowance(WETH).allowance(address(rwc), ROUTER), 0);
        assertEq(IAllowance(WETH).allowance(address(rwc), POOL_ADDR), 0);
        assertNoResidue();
    }

    function test_edge_partialAmountAboveLiveDebt() public {
        openAtLtvCeiling(1 ether);
        uint256 debt = debtOf(user);
        (uint256 paid,) = repay(debt * 3 / 2);
        assertEq(debtOf(user), 0);
        assertApproxEqAbs(paid, debt, 1);
        assertEq(IAllowance(USDC).allowance(address(rwc), POOL_ADDR), 0);
        assertNoResidue();
    }
}

contract EdgeCasesAave is EdgeCases {
    function setUp() public override {
        rpcAlias = "arbitrum";
        POOL_ADDR = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
        WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
        USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        super.setUp();
    }
}

contract EdgeCasesSpark is EdgeCases {
    function setUp() public override {
        rpcAlias = "mainnet";
        POOL_ADDR = 0xC13e21B648A5Ee794902342038FF3aDAB66BE987;
        WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        super.setUp();
    }
}

contract EdgeCasesBtc is RepayWithCollateralForkBase {
    function setUp() public override {
        rpcAlias = "arbitrum";
        POOL_ADDR = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
        WETH = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f; // WBTC, 8 decimals
        USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        super.setUp();
    }

    function test_edge_btcPartialWithParkedBalances() public {
        openAtLtvCeiling(0.1e8);
        parkATokens(1e8);
        parkRaw(1e8);
        uint256 r = debtOf(user) / 10;
        Seen memory before = snap();
        (uint256 paid, uint256 spent) = repay(r);
        assertApproxEqAbs(paid, r, 1);
        assertGt(spent, 0);
        assertParkedUntouched(before, snap(), r);
    }

    function test_edge_btcFullClose() public {
        openAtLtvCeiling(0.1e8);
        uint256 debt = debtOf(user);
        (uint256 paid,) = repay(debt * 10020 / 10000 + 1);
        assertApproxEqAbs(paid, debt, 1);
        assertEq(debtOf(user), 0);
        assertNoResidue();
    }
}
