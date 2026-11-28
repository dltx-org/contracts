// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/*
 * The receiver's accounting on mock tokens, pool and router: no fork, so it runs without the RPC urls.
 * The pool's aToken here moves exactly: Aave's rebasing rounding is the fork suite's to cover.
 */
import {Test} from "forge-std/Test.sol";
import {RepayWithCollateral, IPool, ISwapRouter02, IERC20, IUsdsPsmWrapper} from "../src/RepayWithCollateral.sol";

contract Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address a, uint256 n) external {
        balanceOf[a] += n;
    }

    function burn(address a, uint256 n) external {
        balanceOf[a] -= n;
    }

    function approve(address a, uint256 n) external returns (bool) {
        allowance[msg.sender][a] = n;
        return true;
    }

    function transfer(address a, uint256 n) external returns (bool) {
        balanceOf[msg.sender] -= n;
        balanceOf[a] += n;
        return true;
    }

    function transferFrom(address a, address b, uint256 n) external returns (bool) {
        allowance[a][msg.sender] -= n;
        balanceOf[a] -= n;
        balanceOf[b] += n;
        return true;
    }
}

contract Pool {
    Token public collateral;
    Token public debt;
    Token public aToken;
    Token public vDebt;
    uint256 public premium;
    bool public refuseSupply;

    constructor(Token c, Token d, Token a, Token v) {
        collateral = c;
        debt = d;
        aToken = a;
        vDebt = v;
    }

    function configure(uint256 p, bool s) external {
        premium = p;
        refuseSupply = s;
    }

    function getReserveData(address asset) external view returns (IPool.ReserveData memory r) {
        if (asset == address(collateral)) r.aTokenAddress = address(aToken);
        if (asset == address(debt)) r.variableDebtTokenAddress = address(vDebt);
    }

    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16) external {
        require(asset == address(debt));
        debt.transfer(receiver, amount);
        require(RepayWithCollateral(receiver).executeOperation(asset, amount, premium, msg.sender, params));
        debt.transferFrom(receiver, address(this), amount + premium);
    }

    function repay(address asset, uint256 n, uint256, address user) external returns (uint256) {
        require(asset == address(debt));
        uint256 owed = vDebt.balanceOf(user);
        if (n > owed) n = owed;
        debt.transferFrom(msg.sender, address(this), n);
        vDebt.burn(user, n);
        return n;
    }

    function withdraw(address asset, uint256 n, address to) external returns (uint256) {
        require(asset == address(collateral));
        aToken.burn(msg.sender, n);
        collateral.transfer(to, n);
        return n;
    }

    function supply(address asset, uint256 n, address to, uint16) external {
        require(!refuseSupply);
        require(asset == address(collateral));
        collateral.transferFrom(msg.sender, address(this), n);
        aToken.mint(to, n);
    }
}

contract Router {
    function exactOutputSingle(ISwapRouter02.ExactOutputSingleParams calldata p) external returns (uint256) {
        require(p.amountOut <= p.amountInMaximum);
        IERC20(p.tokenIn).transferFrom(msg.sender, address(this), p.amountOut);
        IERC20(p.tokenOut).transfer(p.recipient, p.amountOut);
        return p.amountOut;
    }
}

/// A router that delivers one unit less than it charges for: what it leaves short, a parked balance must
/// never cover.
contract ShortRouter {
    function exactOutputSingle(ISwapRouter02.ExactOutputSingleParams calldata p) external returns (uint256) {
        IERC20(p.tokenIn).transferFrom(msg.sender, address(this), p.amountOut);
        IERC20(p.tokenOut).transfer(p.recipient, p.amountOut - 1);
        return p.amountOut;
    }
}

contract AccountingTest is Test {
    Token c;
    Token d;
    Token a;
    Token v;
    Pool pool;
    Router router;
    RepayWithCollateral receiver;

    function setUp() public {
        c = new Token();
        d = new Token();
        a = new Token();
        v = new Token();
        pool = new Pool(c, d, a, v);
        router = new Router();
        receiver = new RepayWithCollateral(IPool(address(pool)), ISwapRouter02(address(router)), IUsdsPsmWrapper(address(0)));
        d.mint(address(pool), 1e30);
        d.mint(address(router), 1e30);
        c.mint(address(pool), 1e30);
    }

    function testFuzz_accounting(
        uint128 debtSeed,
        uint128 repaySeed,
        uint128 parkedSeed,
        uint32 feeSeed,
        bool frozen,
        bool above
    ) public {
        uint256 owed = bound(debtSeed, 100, 1e18);
        uint256 repay = bound(repaySeed, 1, owed);
        uint256 parked = bound(parkedSeed, 0, 1e20);
        uint256 premium = bound(feeSeed, 0, 100);
        // an amount above the live debt: the pool repays the live debt, the unused loan lowers the buy-back
        uint256 amount = above ? owed + 100 : repay;
        uint256 actual = above ? owed : repay;
        uint256 maxIn = actual + premium + 1000;
        pool.configure(premium, frozen);
        v.mint(address(this), owed);
        a.mint(address(this), maxIn);
        a.approve(address(receiver), maxIn);
        c.mint(address(receiver), parked);
        d.mint(address(receiver), parked);
        a.mint(address(receiver), parked);
        (uint256 repaid, uint256 spent) = receiver.repayWithCollateral(address(c), address(d), amount, maxIn, 500);
        assertEq(repaid, actual);
        assertEq(spent, actual + premium);
        assertEq(v.balanceOf(address(this)), owed - actual);
        assertEq(c.balanceOf(address(receiver)), parked);
        assertEq(d.balanceOf(address(receiver)), parked);
        assertEq(a.balanceOf(address(receiver)), parked);
        assertEq(a.balanceOf(address(this)) + c.balanceOf(address(this)), maxIn - spent);
        assertEq(c.allowance(address(receiver), address(router)), 0);
        assertEq(d.allowance(address(receiver), address(pool)), 0);
    }

    function test_twoCallsInOneTransaction() public {
        v.mint(address(this), 1000);
        a.mint(address(this), 1200);
        a.approve(address(receiver), 1200);
        receiver.repayWithCollateral(address(c), address(d), 500, 600, 500);
        receiver.repayWithCollateral(address(c), address(d), 500, 600, 500);
        assertEq(v.balanceOf(address(this)), 0);
        assertEq(a.balanceOf(address(this)), 200);
    }

    /// A call that cannot pay its own loan back is refused, though a parked balance would cover it: a
    /// router that delivers short here, and as well the collateral given as the loan's own asset (the
    /// collateral withdrawn reads as the loan bought back and goes back to the caller).
    function test_aParkedBalanceNeverPaysTheLoan() public {
        ShortRouter shortRouter = new ShortRouter();
        RepayWithCollateral r = new RepayWithCollateral(
            IPool(address(pool)), ISwapRouter02(address(shortRouter)), IUsdsPsmWrapper(address(0))
        );
        d.mint(address(shortRouter), 1e18);
        d.mint(address(r), 1000);
        v.mint(address(this), 500);
        a.mint(address(this), 600);
        a.approve(address(r), 600);
        vm.expectRevert(RepayWithCollateral.ShortRepay.selector);
        r.repayWithCollateral(address(c), address(d), 500, 600, 500);
        assertEq(d.balanceOf(address(r)), 1000, "the parked balance stays");
    }

    function test_externalFlashCannotUseStandingApproval() public {
        a.mint(address(this), 1000);
        a.approve(address(receiver), 1000);
        vm.expectRevert(RepayWithCollateral.NotInitiator.selector);
        pool.flashLoanSimple(address(receiver), address(d), 100, bytes(""), 0);
        assertEq(a.balanceOf(address(this)), 1000);
    }
}
