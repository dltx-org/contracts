// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/*
 * A debt in USDS repaid with collateral on the real pools: Spark and AAVE V3 on Ethereum, the real
 * Uniswap V3 WETH / USDC pool (0.05 %) and Sky's USDS PSM wrapper, at a pinned block. A position supplies
 * WETH and borrows USDS; the receiver flash-loans USDC, sells it to the wrapper, repays the USDS debt and
 * buys the loan back with the WETH. The wrapper's fee is set through the lite PSM's own `file`, by its
 * ward (Sky's pause proxy), to show a fee charged within the caller's bound, one above it refused, and a
 * halted wrapper refusing every call.
 */
import {Test} from "forge-std/Test.sol";
import {IERC20, IPool, ISwapRouter02, IUsdsPsmWrapper, RepayWithCollateral} from "../src/RepayWithCollateral.sol";

interface IPoolBorrow {
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
}

/// A token's allowance, which the receiver itself never reads.
interface IAllowance {
    function allowance(address owner, address spender) external view returns (uint256);
}

interface ILitePsm {
    function file(bytes32 what, uint256 data) external;
}

abstract contract ConvertedForkBase is Test {
    uint256 internal constant BLOCK = 26_394_000;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDS = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address internal constant PSM = 0xA188EEC8F81263234dA3622A406892F3D630f98c;
    address internal constant LITE_PSM = 0xf6e72Db5454dd049d0788e411b06CfAF16853042;
    /// Sky's pause proxy: a ward of the lite PSM.
    address internal constant PAUSE_PROXY = 0xBE8E3e3618f7474F8cB1d074A26afFef007E98FB;
    address internal constant ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    uint24 internal constant FEE = 500;

    address internal POOL_ADDR;
    address internal user = makeAddr("user");
    RepayWithCollateral internal rwc;
    address internal aWeth;
    address internal vUsds;

    function setUp() public virtual {
        vm.createSelectFork(vm.rpcUrl("mainnet"), BLOCK);
        rwc = new RepayWithCollateral(IPool(POOL_ADDR), ISwapRouter02(ROUTER), IUsdsPsmWrapper(PSM));
        aWeth = IPool(POOL_ADDR).getReserveData(WETH).aTokenAddress;
        vUsds = IPool(POOL_ADDR).getReserveData(USDS).variableDebtTokenAddress;
        deal(WETH, user, 10 ether);
        vm.startPrank(user);
        IERC20(WETH).approve(POOL_ADDR, 10 ether);
        IPool(POOL_ADDR).supply(WETH, 10 ether, user, 0);
        IPoolBorrow(POOL_ADDR).borrow(USDS, 8_000e18, 2, 0, user);
        IERC20(aWeth).approve(address(rwc), type(uint256).max);
        vm.stopPrank();
    }

    function _repay(uint256 flash, uint16 lossBp) internal returns (uint256 repaid, uint256 spent) {
        vm.prank(user);
        return rwc.repayConvertedWithCollateral(WETH, flash, 5 ether, FEE, lossBp);
    }

    function _setTin(uint256 tin) internal {
        vm.prank(PAUSE_PROXY);
        ILitePsm(LITE_PSM).file("tin", tin);
    }

    function _assertNoResidue() internal view {
        assertEq(IERC20(USDC).balanceOf(address(rwc)), 0, "no USDC left");
        assertEq(IERC20(USDS).balanceOf(address(rwc)), 0, "no USDS left");
        assertEq(IERC20(WETH).balanceOf(address(rwc)), 0, "no WETH left");
        assertEq(IERC20(aWeth).balanceOf(address(rwc)), 0, "no aWETH left");
        assertEq(IAllowance(USDC).allowance(address(rwc), PSM), 0);
    }

    function test_aPartOfTheUsdsDebtRepaidAtPar() public {
        uint256 debt = IERC20(vUsds).balanceOf(user);
        uint256 collBefore = IERC20(aWeth).balanceOf(user);
        (uint256 repaid, uint256 spent) = _repay(3_000e6, 0);
        assertEq(repaid, 3_000e18, "3,000 USDC bought exactly 3,000 USDS");
        assertApproxEqAbs(IERC20(vUsds).balanceOf(user), debt - 3_000e18, 1, "the debt fell by it");
        assertGt(spent, 0);
        assertApproxEqAbs(IERC20(aWeth).balanceOf(user), collBefore - spent, 2, "only the collateral sold left");
        assertEq(IERC20(USDS).balanceOf(user), 8_000e18, "the borrowed USDS untouched, nothing added");
        _assertNoResidue();
    }

    function test_theWholeUsdsDebtRepaidTheRestToTheCaller() public {
        uint256 debt = IERC20(vUsds).balanceOf(user);
        uint256 flash = (debt + 1e12 - 1) / 1e12;
        uint256 usdsBefore = IERC20(USDS).balanceOf(user);
        (uint256 repaid,) = _repay(flash, 0);
        assertEq(repaid, debt);
        assertEq(IERC20(vUsds).balanceOf(user), 0, "no debt left");
        uint256 rest = IERC20(USDS).balanceOf(user) - usdsBefore;
        assertEq(rest, flash * 1e12 - debt, "what the debt did not take");
        assertLt(rest, 1e12, "less than one USDC unit");
        _assertNoResidue();
    }

    function test_aFeeWithinTheBoundIsChargedAndOneAboveIsRefused() public {
        _setTin(0.001e18); // 10 bp
        uint256 debt = IERC20(vUsds).balanceOf(user);
        vm.prank(user);
        vm.expectRevert(RepayWithCollateral.ConversionShort.selector);
        rwc.repayConvertedWithCollateral(WETH, 1_000e6, 2 ether, FEE, 9);
        (uint256 repaid,) = _repay(1_000e6, 10);
        assertEq(repaid, 999e18, "the fee is never repaid debt");
        assertApproxEqAbs(IERC20(vUsds).balanceOf(user), debt - 999e18, 1);
        _assertNoResidue();
    }

    function test_aHaltedWrapperRefusesTheConversion() public {
        _setTin(type(uint256).max);
        uint256 debt = IERC20(vUsds).balanceOf(user);
        vm.prank(user);
        vm.expectRevert();
        rwc.repayConvertedWithCollateral(WETH, 1_000e6, 2 ether, FEE, 50);
        assertEq(IERC20(vUsds).balanceOf(user), debt, "nothing repaid");
    }
}

contract SparkConvertedForkTest is ConvertedForkBase {
    function setUp() public override {
        POOL_ADDR = 0xC13e21B648A5Ee794902342038FF3aDAB66BE987;
        super.setUp();
    }
}

contract AaveEthereumConvertedForkTest is ConvertedForkBase {
    function setUp() public override {
        POOL_ADDR = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
        super.setUp();
    }
}
