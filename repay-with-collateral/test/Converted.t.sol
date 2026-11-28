// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/*
 * A debt in USDS repaid with collateral, on mock tokens, pool, router and PSM wrapper: no fork. The flash
 * loan is the wrapper's gem (6 decimals), sold to the wrapper for USDS (18 decimals) at its fee in; the
 * conversion held to par less the caller's bound; the route and the converter checked against the pin.
 */
import {Test} from "forge-std/Test.sol";
import {Token} from "./Accounting.t.sol";
import {IERC20, IPool, ISwapRouter02, IUsdsPsmWrapper, RepayWithCollateral} from "../src/RepayWithCollateral.sol";

/// A pool of any reserve: its aToken and its variable debt token, flash loans of any asset it holds.
contract AnyPool {
    mapping(address => address) public aTokenOf;
    mapping(address => address) public vDebtOf;
    uint256 public premium;

    function list(address asset, address aToken, address vDebt) external {
        (aTokenOf[asset], vDebtOf[asset]) = (aToken, vDebt);
    }

    function setPremium(uint256 p) external {
        premium = p;
    }

    function getReserveData(address asset) external view returns (IPool.ReserveData memory r) {
        (r.aTokenAddress, r.variableDebtTokenAddress) = (aTokenOf[asset], vDebtOf[asset]);
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        Token(asset).transfer(receiver, amount);
        require(RepayWithCollateral(receiver).executeOperation(asset, amount, premium, msg.sender, params));
        Token(asset).transferFrom(receiver, address(this), amount + premium);
    }

    function repay(address asset, uint256 n, uint256, address user) external returns (uint256) {
        Token v = Token(vDebtOf[asset]);
        uint256 owed = v.balanceOf(user);
        if (n > owed) n = owed;
        Token(asset).transferFrom(msg.sender, address(this), n);
        v.burn(user, n);
        return n;
    }

    function withdraw(address asset, uint256 n, address to) external returns (uint256) {
        Token(aTokenOf[asset]).burn(msg.sender, n);
        Token(asset).transfer(to, n);
        return n;
    }

    function supply(address asset, uint256 n, address to, uint16) external {
        Token(asset).transferFrom(msg.sender, address(this), n);
        Token(aTokenOf[asset]).mint(to, n);
    }
}

/// A router selling the collateral for the gem at one gem unit per collateral unit.
contract OneToOneRouter {
    function exactOutputSingle(ISwapRouter02.ExactOutputSingleParams calldata p) external returns (uint256) {
        require(p.amountOut <= p.amountInMaximum, "max in");
        IERC20(p.tokenIn).transferFrom(msg.sender, address(this), p.amountOut);
        IERC20(p.tokenOut).transfer(p.recipient, p.amountOut);
        return p.amountOut;
    }
}

/// Sky's USDS PSM wrapper as the receiver calls it: `sellGem` pulls the gem and pays USDS less `tin`.
contract MockPsm {
    Token public immutable gemToken;
    Token public immutable usdsToken;
    uint256 public tin; // WAD
    uint256 public pulledShort; // gem units the wrapper leaves unpulled

    constructor(Token g, Token u) {
        (gemToken, usdsToken) = (g, u);
    }

    function setTin(uint256 t) external {
        tin = t;
    }

    function gem() external view returns (address) {
        return address(gemToken);
    }

    function usds() external view returns (address) {
        return address(usdsToken);
    }

    function to18ConversionFactor() external pure returns (uint256) {
        return 1e12;
    }

    function sellGem(address usr, uint256 gemAmt) external returns (uint256 out) {
        uint256 g18 = gemAmt * 1e12;
        out = g18 - g18 * tin / 1e18;
        gemToken.transferFrom(msg.sender, address(this), gemAmt);
        usdsToken.mint(usr, out);
    }
}

contract ConvertedTest is Test {
    Token collateral;
    Token gem;
    Token usds;
    Token aCollateral;
    Token vUsds;
    AnyPool pool;
    OneToOneRouter router;
    MockPsm psm;
    RepayWithCollateral receiver;

    function setUp() public {
        collateral = new Token();
        gem = new Token();
        usds = new Token();
        aCollateral = new Token();
        vUsds = new Token();
        pool = new AnyPool();
        pool.list(address(collateral), address(aCollateral), address(0));
        pool.list(address(usds), address(0), address(vUsds));
        router = new OneToOneRouter();
        psm = new MockPsm(gem, usds);
        receiver = new RepayWithCollateral(
            IPool(address(pool)), ISwapRouter02(address(router)), IUsdsPsmWrapper(address(psm))
        );
        gem.mint(address(pool), 1e30);
        gem.mint(address(router), 1e30);
        collateral.mint(address(pool), 1e30);
    }

    /// A USDS debt of `debt` (18 decimals) and `coll` of collateral, the receiver allowed to pull it.
    function _position(uint256 debt, uint256 coll) internal {
        vUsds.mint(address(this), debt);
        aCollateral.mint(address(this), coll);
        aCollateral.approve(address(receiver), coll);
    }

    function _call(uint256 flash, uint256 maxIn, uint16 lossBp) internal returns (uint256 repaid, uint256 spent) {
        return receiver.repayConvertedWithCollateral(address(collateral), flash, maxIn, 500, lossBp);
    }

    function test_aUsdsDebtRepaidAtParFromAUsdcFlash() public {
        _position(700e18, 1_000e6);
        (uint256 repaid, uint256 spent) = _call(700e6, 1_000e6, 0);
        assertEq(repaid, 700e18, "the debt repaid in USDS");
        assertEq(spent, 700e6, "the collateral bought the loan back");
        assertEq(vUsds.balanceOf(address(this)), 0);
        assertEq(aCollateral.balanceOf(address(this)), 300e6, "the rest supplied back");
        assertEq(usds.balanceOf(address(this)), 0, "nothing left over");
        assertEq(gem.balanceOf(address(receiver)) + usds.balanceOf(address(receiver)), 0, "the receiver holds nothing");
        assertEq(gem.allowance(address(receiver), address(psm)), 0);
    }

    function test_theLiveDebtCapsTheRepayAndTheRestGoesToTheCaller() public {
        // a debt of 699.9999995 USDS: the flash of 700 USDC buys 0.0000005 USDS more than it
        _position(699_999_999_500_000_000_000, 1_000e6);
        (uint256 repaid,) = _call(700e6, 1_000e6, 0);
        assertEq(repaid, 699_999_999_500_000_000_000);
        assertEq(vUsds.balanceOf(address(this)), 0);
        assertEq(usds.balanceOf(address(this)), 500_000_000_000, "the USDS the debt did not take");
        assertEq(usds.balanceOf(address(receiver)), 0);
    }

    function test_aFeeWithinTheBoundRepaysLess() public {
        psm.setTin(0.001e18); // 10 bp
        _position(1_000e18, 1_000e6);
        (uint256 repaid,) = _call(500e6, 1_000e6, 10);
        assertEq(repaid, 499.5e18, "the fee is never repaid debt");
        assertEq(vUsds.balanceOf(address(this)), 500.5e18);
    }

    function test_aFeeAboveTheBoundIsRefused() public {
        psm.setTin(0.0011e18); // 11 bp
        _position(1_000e18, 1_000e6);
        vm.expectRevert(RepayWithCollateral.ConversionShort.selector);
        _call(500e6, 1_000e6, 10);
    }

    function test_parkedBalancesAreNotTheCalls() public {
        gem.mint(address(receiver), 5e6);
        usds.mint(address(receiver), 7e18);
        _position(100e18, 1_000e6);
        (uint256 repaid, uint256 spent) = _call(100e6, 1_000e6, 0);
        assertEq(repaid, 100e18);
        assertEq(spent, 100e6, "the parked gem paid nothing");
        assertEq(gem.balanceOf(address(receiver)), 5e6);
        assertEq(usds.balanceOf(address(receiver)), 7e18, "the parked USDS repaid nothing");
        assertEq(usds.balanceOf(address(this)), 0);
    }

    function test_onlyThroughThePinnedWrapperWithinTheBound() public {
        _position(100e18, 1_000e6);
        vm.expectRevert(RepayWithCollateral.NoRoute.selector);
        receiver.repayConvertedWithCollateral(address(collateral), 100e6, 1_000e6, 500, 10_001);
        // a receiver pinned to no wrapper converts nothing
        RepayWithCollateral plain =
            new RepayWithCollateral(IPool(address(pool)), ISwapRouter02(address(router)), IUsdsPsmWrapper(address(0)));
        vm.expectRevert(RepayWithCollateral.NoRoute.selector);
        plain.repayConvertedWithCollateral(address(collateral), 100e6, 1_000e6, 500, 0);
    }

    function test_nothingToRepay() public {
        aCollateral.mint(address(this), 1_000e6);
        aCollateral.approve(address(receiver), 1_000e6);
        vm.expectRevert(RepayWithCollateral.NothingToRepay.selector);
        _call(100e6, 1_000e6, 0);
        vm.expectRevert(RepayWithCollateral.NothingToRepay.selector);
        _call(0, 1_000e6, 0);
    }

    function testFuzz_convertedAccounting(uint96 debtSeed, uint96 flashSeed, uint16 tinBp, uint32 premiumSeed) public {
        uint256 debt = bound(debtSeed, 1e12, 1e27);
        uint256 flash = bound(flashSeed, 1, debt / 1e12 + 10);
        uint256 tin = bound(tinBp, 0, 50) * 1e14;
        uint256 premium = bound(premiumSeed, 0, flash / 1000);
        psm.setTin(tin);
        pool.setPremium(premium);
        uint256 maxIn = flash + premium + 1000;
        _position(debt, maxIn);
        uint256 bought = flash * 1e12 - flash * 1e12 * tin / 1e18;
        (uint256 repaid, uint256 spent) = _call(flash, maxIn, 50);
        uint256 expected = bought < debt ? bought : debt;
        assertEq(repaid, expected, "the debt repaid: what the flash bought, at most the debt");
        assertEq(spent, flash + premium, "the collateral bought back the loan and its premium");
        assertEq(vUsds.balanceOf(address(this)), debt - expected);
        assertEq(usds.balanceOf(address(this)), bought - expected, "the rest of what it bought");
        assertEq(gem.balanceOf(address(receiver)) + usds.balanceOf(address(receiver)), 0);
        assertEq(aCollateral.balanceOf(address(this)), maxIn - spent);
    }
}
