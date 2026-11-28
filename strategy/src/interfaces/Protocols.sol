// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The protocol interfaces the strategy calls, inlined: only the functions used.
 */

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// An AAVE aToken's or debt token's balance before its index: what the pool accounts in.
interface IScaledBalance {
    function scaledBalanceOf(address user) external view returns (uint256);
}

// ── the AAVE V3 family ─────────────────────────────────────────────────────────────────────────────

/// `IPool.getReserveData`'s return (V3's `ReserveDataLegacy` layout).
struct AaveReserveData {
    uint256 configuration;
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

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function repayWithATokens(address asset, uint256 amount, uint256 interestRateMode) external returns (uint256);
    function setUserEMode(uint8 categoryId) external;
    function setUserUseReserveAsCollateral(address asset, bool useAsCollateral) external;
    /// The user's bitmap: bit 2·id borrowing, bit 2·id + 1 collateral, for the reserve of id `id`.
    function getUserConfiguration(address user) external view returns (uint256);
    function getReserveData(address asset) external view returns (AaveReserveData memory);
    /// What the reserve holds for withdrawals and borrows (AAVE 3.1+), the asset's units.
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);
    /// `amount` of `asset` lent to `receiver`, whose `executeOperation` is called before the pool pulls back
    /// the amount and its premium.
    function flashLoanSimple(address receiver, address asset, uint256 amount, bytes calldata params, uint16 code)
        external;
    /// The flash loan's premium, bp of the amount.
    function FLASHLOAN_PREMIUM_TOTAL() external view returns (uint128);
    /// The reserve's liquidity index as of this block, ray.
    function getReserveNormalizedIncome(address asset) external view returns (uint256);
    /// The reserve's variable borrow index as of this block, ray.
    function getReserveNormalizedVariableDebt(address asset) external view returns (uint256);
    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );
}

/// AAVE's price oracle: the price its health factor uses, in the base currency (USD, 8 decimals).
interface IAaveOracle {
    function getAssetPrice(address asset) external view returns (uint256);
}

/// AAVE's RewardsController: claims to `msg.sender`.
interface IRewardsController {
    function claimAllRewardsToSelf(address[] calldata assets)
        external
        returns (address[] memory rewardsList, uint256[] memory claimedAmounts);
}

// ── Merkl ─────────────────────────────────────────────────────────────────────────────────────────

/// Merkl's distributor: pays each user `amount − claimed[user][token]` (cumulative amounts), to the
/// user or the recipient only the user can set.
interface IMerklDistributor {
    function claim(
        address[] calldata users,
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes32[][] calldata proofs
    ) external;
}

// ── Uniswap V3 pool (no router: the strategy swaps on a pool of the owner's set directly) ──────────────

interface IUniswapV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
    /// The pool's price now (the exit's sales are held to a band around AAVE's oracle).
    function slot0()
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
}

// ── The repay-with-collateral receiver ────────────────────────────────────────────────────────────────

interface IRepayWithCollateral {
    /// `amount` of the caller's debt in `debtAsset` repaid with a flash loan of that amount, bought back
    /// with at most `maxCollateralIn` of the caller's aTokens, pulled on its allowance.
    function repayWithCollateral(
        address collateralAsset,
        address debtAsset,
        uint256 amount,
        uint256 maxCollateralIn,
        uint24 poolFee
    ) external returns (uint256 debtRepaid, uint256 collateralSpent);

    /// The same for a debt in USDS: `flashAmount` of the wrapper's gem (USDC) flash-loaned and sold to the
    /// receiver's pinned wrapper, held to par less `maxLossBp`.
    function repayConvertedWithCollateral(
        address collateralAsset,
        uint256 flashAmount,
        uint256 maxCollateralIn,
        uint24 poolFee,
        uint16 maxLossBp
    ) external returns (uint256 debtRepaid, uint256 collateralSpent);
}

// ── Sky's USDS PSM wrapper ────────────────────────────────────────────────────────────────────────────

/// USDS ↔ USDC through Sky's PSM: `sellGem` takes `gemAmt` USDC from the caller and pays `usr` its par in
/// USDS less the fee in (`tin`); `buyGem` pays `usr` `gemAmt` USDC for its par in USDS plus the fee out
/// (`tout`), taken from the caller. A fee is in 1e18 units of the amount; `HALTED` (type(uint256).max)
/// stops that direction. `to18ConversionFactor` scales the gem's units to USDS's 18 decimals.
interface IUsdsPsmWrapper {
    function gem() external view returns (address);
    function usds() external view returns (address);
    function tin() external view returns (uint256);
    function tout() external view returns (uint256);
    function to18ConversionFactor() external view returns (uint256);
    function sellGem(address usr, uint256 gemAmt) external returns (uint256 usdsOutWad);
    function buyGem(address usr, uint256 gemAmt) external returns (uint256 usdsInWad);
}

// ── Circle CCTP V2 ───────────────────────────────────────────────────────────────────────────────────

/// TokenMessengerV2 also has `getMinFeeAmount(uint256)`, called by selector so that a messenger
/// without it reads as a zero minimum (`MemberState._minFee`).
interface ITokenMessengerV2 {
    function depositForBurn(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold
    ) external;
}

interface IMessageTransmitterV2 {
    function localDomain() external view returns (uint32);
    function sendMessage(
        uint32 destinationDomain,
        bytes32 recipient,
        bytes32 destinationCaller,
        uint32 minFinalityThreshold,
        bytes calldata messageBody
    ) external;
    /// Relays an attested message: mints a burn to its `mintRecipient`, or calls a message's handler.
    /// When the message names a `destinationCaller`, only that address may relay it.
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool);
}

// ── HyperCore (HyperEVM) ─────────────────────────────────────────────────────────────────────────────

interface ICoreWriter {
    function sendRawAction(bytes calldata data) external;
}

/// Circle's CoreDepositWallet: `deposit(amount, 0)` credits the CALLER's HyperCore perp margin.
interface ICoreDepositWallet {
    function deposit(uint256 amount, uint32 destinationDex) external;
}
