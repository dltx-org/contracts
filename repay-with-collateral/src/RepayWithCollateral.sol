// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/*
 * Atomic repay-with-collateral for an Aave V3 lending position, called by the position's own
 * account: a strategy's AAVE V3 leg, which approves its aTokens to this contract and passes the debt it
 * read in the same transaction.
 *
 * One transaction: flash-loan the debt asset, repay that much of the caller's variable debt, pull the
 * caller's aTokens on its allowance, withdraw exactly those, buy back exactly the loan plus premium on Uniswap V3 with a hard input bound, re-supply what the swap did not spend (or
 * hand it back when the pool refuses a supply), and return the loan. Either all of it happens or
 * none of it does, so the position is never between states and no health-factor floor is needed for
 * a shrink. Repaying FIRST is what lets the aToken pull pass the pool's own health check afterwards.
 *
 * It moves only what the call itself brought: every figure is a DELTA against the balances the
 * receiver held when the call began. The aTokens withdrawn are exactly the ones this call pulled from its
 * caller; the debt asset counted towards the loan is the flash loan, not a donation; the collateral
 * swapped, supplied back or returned is exactly what that withdrawal produced. A balance the call did
 * not create — sent here by mistake or to grief — is never touched: it stays on this contract, where
 * it changes nothing for any later call. It is not handed to the caller (a gift to the caller would
 * break the caller's own accounting) and not swept anywhere (an ownerless contract has no
 * destination that would not be a new privileged address); whoever sends tokens here gives them up.
 *
 * A DEBT IN USDS (`repayConvertedWithCollateral`) takes the same steps around a conversion: it flash-loans
 * the pinned PSM wrapper's gem (USDC), sells all of it to the wrapper for USDS, repays the caller's USDS
 * debt with what that bought (at most the live debt), and buys the USDC loan back with the collateral; the
 * USDS the debt did not take goes to the caller. The conversion is held to par by balances: the USDS
 * bought at least the gem sold, scaled to 18 decimals, less the caller's bound, else nothing happens. The
 * conversion goes only through the wrapper pinned here (none where the constructor pinned zero).
 *
 * Immutable, ownerless: no admin, no upgrade; the only power it has is over the position of the account
 * that calls it. SparkLend is an Aave V3.0.x fork with the same pool interface, so one deployment per
 * (pool, router, wrapper) covers both venues.
 */

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// The five pool functions used, on the ABI both AAVE V3 (3.0 through 3.4: `getReserveData` keeps the
/// fifteen-field legacy tuple) and SparkLend (3.0.x) expose.
interface IPool {
    struct ReserveConfigurationMap {
        uint256 data;
    }

    struct ReserveData {
        ReserveConfigurationMap configuration;
        uint128 liquidityIndex;
        uint128 currentLiquidityRate;
        uint128 variableBorrowIndex;
        uint128 currentVariableBorrowRate;
        uint128 currentStableBorrowRate;
        uint40 lastUpdateTimestamp;
        uint16 id;
        address aTokenAddress;
        address stableDebtTokenAddress;
        address variableDebtTokenAddress;
        address interestRateStrategyAddress;
        uint128 accruedToTreasury;
        uint128 unbacked;
        uint128 isolationModeTotalDebt;
    }

    function flashLoanSimple(
        address receiverAddress,
        address asset,
        uint256 amount,
        bytes calldata params,
        uint16 referralCode
    ) external;

    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);

    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

    function getReserveData(address asset) external view returns (ReserveData memory);
}

/// Sky's USDS PSM wrapper: `sellGem` takes `gemAmt` of its gem from the caller and pays USDS to `usr`.
interface IUsdsPsmWrapper {
    function gem() external view returns (address);
    function usds() external view returns (address);
    function to18ConversionFactor() external view returns (uint256);
    function sellGem(address usr, uint256 gemAmt) external returns (uint256 usdsOutWad);
}

interface IFlashLoanSimpleReceiver {
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool);
}

/// Uniswap V3 SwapRouter02 — no deadline in the params, unlike the original SwapRouter.
interface ISwapRouter02 {
    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params) external payable returns (uint256 amountIn);
}

contract RepayWithCollateral is IFlashLoanSimpleReceiver {
    IPool public immutable POOL;
    ISwapRouter02 public immutable ROUTER;
    /// The one converter a debt in USDS may go through: Sky's PSM wrapper (zero: no converted debt here).
    IUsdsPsmWrapper public immutable PSM;

    /// Aave's variable interest-rate mode — the only mode used here.
    uint256 public constant VARIABLE_RATE_MODE = 2;

    /// What the callback needs, captured in `repayWithCollateral` from msg.sender and this contract's
    /// own balances — never read from anything a third party could supply.
    struct Call {
        address user;
        address collateralAsset;
        uint256 maxCollateralIn;
        uint24 poolFee;
        /// The flash loan's asset this contract held before the loan: not the call's, never counted.
        uint256 parkedDebt;
        /// The converter a debt in USDS goes through (zero: the debt is the flash loan's asset).
        address converter;
        /// The most the conversion may lose against par, bp.
        uint16 maxLossBp;
    }

    /// The callback's figures, kept in one memory struct so the callback's frame stays shallow.
    struct Result {
        uint256 repaid;
        uint256 withdrawn;
        uint256 spent;
        uint256 resupplied;
        uint256 returned;
        address debtAsset;
    }

    /// What actually happened — the only reliable source for what a caller records (a receipt
    /// carries logs, not return values).
    event RepaidWithCollateral(
        address indexed user,
        address indexed collateralAsset,
        address indexed debtAsset,
        uint256 flashAmount,
        uint256 premium,
        uint256 debtRepaid,
        uint256 collateralPulled,
        uint256 collateralSpent,
        uint256 collateralResupplied,
        uint256 collateralReturned
    );

    /// A debt in USDS converted: `gemSold` of the gem for `debtBought` USDS, `debtReturned` of it to the user.
    event DebtConverted(address indexed user, uint256 gemSold, uint256 debtBought, uint256 debtReturned);

    error Reentrancy();
    error NotPool();
    error NotInitiator();
    error NothingToRepay();
    error NoRoute();
    error ConversionShort();
    error ShortRepay();

    // Transient: a reentrancy lock around the outer call, and the callback's results for the
    // outer call to return. Nothing persists past the transaction.
    uint256 private transient _locked;
    uint256 private transient _debtRepaid;
    uint256 private transient _collateralSpent;

    constructor(IPool pool, ISwapRouter02 router, IUsdsPsmWrapper psm) {
        POOL = pool;
        ROUTER = router;
        PSM = psm;
    }

    /// Repays `amount` of msg.sender's variable debt in `debtAsset` with msg.sender's own
    /// `collateralAsset` collateral, atomically.
    /// @param amount the debt repaid, and what is flash-loaned: the pool repays no more than the live
    ///        debt, and the loan it does not take lowers the buy-back.
    /// @param maxCollateralIn the most aTokens pulled (msg.sender's allowance to this contract covers
    ///        it), and the swap's `amountInMaximum`.
    /// @param poolFee the Uniswap V3 fee tier of the collateral/debt pool.
    function repayWithCollateral(
        address collateralAsset,
        address debtAsset,
        uint256 amount,
        uint256 maxCollateralIn,
        uint24 poolFee
    ) external returns (uint256 debtRepaid, uint256 collateralSpent) {
        _lock();
        if (amount == 0) revert NothingToRepay();
        Call memory c;
        (c.user, c.collateralAsset, c.maxCollateralIn, c.poolFee) =
        (msg.sender, collateralAsset, maxCollateralIn, poolFee);
        return _flash(debtAsset, amount, c);
    }

    /// Repays msg.sender's variable debt in the PSM wrapper's USDS with msg.sender's own `collateralAsset`
    /// collateral, atomically: `flashAmount` of the wrapper's gem (USDC) flash-loaned and sold to the
    /// wrapper for USDS, the live debt repaid up to what that bought, the loan bought back with the
    /// collateral, the USDS the debt did not take to msg.sender.
    /// Refused (`NoRoute`) where this contract pinned no wrapper.
    /// @param maxLossBp the most the conversion may lose against par, bp (at most 10,000): the USDS bought
    ///        at least the gem sold × the wrapper's conversion factor × (1 − maxLossBp), else `ConversionShort`.
    /// The other parameters are `repayWithCollateral`'s, `flashAmount` in the gem's units.
    function repayConvertedWithCollateral(
        address collateralAsset,
        uint256 flashAmount,
        uint256 maxCollateralIn,
        uint24 poolFee,
        uint16 maxLossBp
    ) external returns (uint256 debtRepaid, uint256 collateralSpent) {
        _lock();
        if (flashAmount == 0) revert NothingToRepay();
        if (address(PSM) == address(0) || maxLossBp > 10_000) revert NoRoute();
        Call memory c;
        (c.user, c.collateralAsset, c.maxCollateralIn, c.poolFee) =
        (msg.sender, collateralAsset, maxCollateralIn, poolFee);
        (c.converter, c.maxLossBp) = (address(PSM), maxLossBp);
        return _flash(PSM.gem(), flashAmount, c);
    }

    function _lock() internal {
        if (_locked == 1) revert Reentrancy();
        _locked = 1;
    }

    /// The flash loan of `amount` of `asset` for the call `c`, then the callback's results.
    function _flash(address asset, uint256 amount, Call memory c)
        internal
        returns (uint256 debtRepaid, uint256 collateralSpent)
    {
        c.parkedDebt = IERC20(asset).balanceOf(address(this));
        POOL.flashLoanSimple(address(this), asset, amount, abi.encode(c), 0);

        // Nothing of this call is left behind: the pool has pulled the loan and the swap's leftovers
        // went back to the user inside the callback. Whatever this contract still holds was here
        // before the call and stays — never handed to the caller, never a revert.
        debtRepaid = _debtRepaid;
        collateralSpent = _collateralSpent;
        _locked = 0;
    }

    /// The pool's flash-loan callback — the pool's alone, for a loan this contract started.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert NotPool();
        if (initiator != address(this)) revert NotInitiator();
        Call memory c = abi.decode(params, (Call));
        Result memory r;

        if (c.converter == address(0)) (r.debtAsset, r.repaid) = (asset, _repay(asset, amount, c.user));
        else (r.debtAsset, r.repaid) = _repayConverted(asset, amount, c);
        r.withdrawn = _pullAndWithdraw(c);
        r.spent = _buyBack(asset, amount + premium, c.parkedDebt, c.collateralAsset, c.poolFee, r.withdrawn);
        (r.resupplied, r.returned) = _settleLeftover(c.collateralAsset, c.user, r.withdrawn - r.spent);
        _returnLoan(asset, amount + premium, c.parkedDebt, c.user);

        _debtRepaid = r.repaid;
        _collateralSpent = r.spent;
        emit RepaidWithCollateral(
            c.user,
            c.collateralAsset,
            r.debtAsset,
            amount,
            premium,
            r.repaid,
            c.maxCollateralIn,
            r.spent,
            r.resupplied,
            r.returned
        );
        return true;
    }

    /// 5. Let the pool take the loan back, from this call's own balance alone (`ShortRepay` else: what was
    ///    parked here before the call never pays it); anything of this call's over it (rounding) is the user's.
    function _returnLoan(address asset, uint256 owed, uint256 parkedDebt, address user) internal {
        uint256 own = IERC20(asset).balanceOf(address(this)) - parkedDebt;
        if (own < owed) revert ShortRepay();
        IERC20(asset).approve(address(POOL), owed);
        if (own > owed) IERC20(asset).transfer(user, own - owed);
    }

    /// 1. Repay the whole loan against the user's debt: the pool takes at most the live debt.
    function _repay(address asset, uint256 amount, address user) internal returns (uint256 repaid) {
        IERC20(asset).approve(address(POOL), amount);
        repaid = POOL.repay(asset, amount, VARIABLE_RATE_MODE, user);
    }

    /// 1, for a debt in USDS. Sell the whole loan to the wrapper, the USDS bought held to par by balances;
    ///    repay the live debt up to what it bought; the rest of what it bought is the user's.
    function _repayConverted(address gem, uint256 amount, Call memory c)
        internal
        returns (address usds, uint256 repaid)
    {
        usds = PSM.usds();
        uint256 parked = IERC20(usds).balanceOf(address(this));
        uint256 gemBefore = IERC20(gem).balanceOf(address(this));
        IERC20(gem).approve(address(PSM), amount);
        PSM.sellGem(address(this), amount);
        IERC20(gem).approve(address(PSM), 0);
        uint256 bought = IERC20(usds).balanceOf(address(this)) - parked;
        uint256 sold = gemBefore - IERC20(gem).balanceOf(address(this));
        if (bought * 10_000 < sold * PSM.to18ConversionFactor() * (10_000 - c.maxLossBp)) revert ConversionShort();
        uint256 live = IERC20(POOL.getReserveData(usds).variableDebtTokenAddress).balanceOf(c.user);
        uint256 toRepay = live < bought ? live : bought;
        if (toRepay == 0) revert NothingToRepay();
        IERC20(usds).approve(address(POOL), toRepay);
        repaid = POOL.repay(usds, toRepay, VARIABLE_RATE_MODE, c.user);
        uint256 left = bought - repaid;
        if (left > 0) IERC20(usds).transfer(c.user, left);
        emit DebtConverted(c.user, sold, bought, left);
    }

    /// 2. Pull the user's aTokens on its allowance and withdraw exactly those. The pull runs the pool's
    ///    health check on the user, which the repay just improved.
    function _pullAndWithdraw(Call memory c) internal returns (uint256 withdrawn) {
        address aToken = POOL.getReserveData(c.collateralAsset).aTokenAddress;
        uint256 parked = IERC20(aToken).balanceOf(address(this));
        IERC20(aToken).transferFrom(c.user, address(this), c.maxCollateralIn);
        // What the pull ADDED, measured, not `maxCollateralIn`: a rebasing transfer can land a wei
        // short, and `withdraw` reverts on a wei more than the balance. With nothing parked it is the
        // whole balance, the same withdrawal as `max`; with aTokens parked here they stay, so a parked
        // balance is never withdrawn (it may exceed the reserve's free liquidity) nor given away.
        uint256 pulled = IERC20(aToken).balanceOf(address(this)) - parked;
        withdrawn = POOL.withdraw(c.collateralAsset, pulled, address(this));
    }

    /// 3. Buy back exactly what the pool will take, less the flash loan the repay left unspent. A
    ///    balance of the debt asset parked here before the call is not the call's and pays nothing.
    function _buyBack(
        address asset,
        uint256 owed,
        uint256 parkedDebt,
        address collateralAsset,
        uint24 poolFee,
        uint256 withdrawn
    ) internal returns (uint256 spent) {
        uint256 held = IERC20(asset).balanceOf(address(this)) - parkedDebt;
        uint256 needed = owed > held ? owed - held : 0;
        if (needed == 0) return 0;
        IERC20(collateralAsset).approve(address(ROUTER), withdrawn);
        spent = ROUTER.exactOutputSingle(
            ISwapRouter02.ExactOutputSingleParams({
                tokenIn: collateralAsset,
                tokenOut: asset,
                fee: poolFee,
                recipient: address(this),
                amountOut: needed,
                amountInMaximum: withdrawn,
                sqrtPriceLimitX96: 0
            })
        );
        IERC20(collateralAsset).approve(address(ROUTER), 0);
    }

    /// 4. The unspent collateral goes back into the position — or to the user when the pool
    ///    refuses a supply (a frozen reserve, a supply cap): a rescue never fails on its leftovers.
    ///    `leftover` is this call's own (withdrawn − spent); raw collateral parked here stays.
    function _settleLeftover(address collateralAsset, address user, uint256 leftover)
        internal
        returns (uint256 resupplied, uint256 returned)
    {
        if (leftover == 0) return (0, 0);
        IERC20(collateralAsset).approve(address(POOL), leftover);
        try POOL.supply(collateralAsset, leftover, user, 0) {
            resupplied = leftover;
        } catch {
            IERC20(collateralAsset).approve(address(POOL), 0);
            IERC20(collateralAsset).transfer(user, leftover);
            returned = leftover;
        }
    }
}
