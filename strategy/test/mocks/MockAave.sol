// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveReserveData} from "../../src/interfaces/Protocols.sol";

/// A pool whose price the receiver's swap moves.
interface IMovablePool {
    function setSqrtPrice(uint160 p) external;
}

/// A token the AAVE world and the pools mint and burn (MockToken, MockERC20).
interface IWorldToken {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function balanceOf(address a) external view returns (uint256);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/*
 * AAVE V3 and Uniswap V3 as the AAVE leg reads and calls them, in one contract: the pool (its reserves,
 * supply, borrow, repay, withdraw, repay with aTokens, e-mode, collateral switches, account data), its
 * addresses provider and price oracle (`getAssetPrice`, `getSourceOfAsset`), the repay-with-collateral
 * receiver (`POOL`, `ROUTER`, `repayWithCollateral`), the router (`factory`) and the Uniswap V3 factory
 * (`getPool`). Positions are the reserves' aToken and debt token balances, minted and burnt here; the
 * health factor is settable (2 by default); what the pool pays out it mints.
 */
contract MockAaveWorld {
    mapping(address => AaveReserveData) internal _reserves;
    mapping(address => uint256) public price;
    mapping(address => address) public source;
    mapping(bytes32 => address) internal _pools;
    mapping(address => uint256) public config; // a user's collateral bitmap
    mapping(address => uint8) public eMode;
    mapping(address => uint8) public unitDecimals; // a reserve's token decimals, for the account data
    address[] internal _listed;
    uint256 public health = 2e18;
    /// What the receiver takes above the debt's value at AAVE's price, bp (negative: a discount).
    int256 public receiverPremiumBp;
    bool public repayRefused;
    /// The health factor the receiver's repay leaves; zero leaves it as it was.
    uint256 public healthAfterRepay;

    // AAVE's reserve configuration: LTV 73 %, active, plus virtual accounting (bit 252)
    uint256 public constant GOOD_CONFIG = 7300 | (1 << 56) | (1 << 252);

    mapping(uint16 => address) public getReserveAddressById;

    function setReserve(address asset, address aToken, address vDebt, uint256 configuration, uint16 id) external {
        AaveReserveData storage r = _reserves[asset];
        if (r.aTokenAddress == address(0)) _listed.push(asset);
        getReserveAddressById[id] = asset;
        r.aTokenAddress = aToken;
        r.variableDebtTokenAddress = vDebt;
        r.configuration = configuration;
        r.id = id;
    }

    function setConfiguration(address asset, uint256 configuration) external {
        _reserves[asset].configuration = configuration;
    }

    function setPrice(address asset, uint256 p, address src) external {
        price[asset] = p;
        source[asset] = src;
    }

    function setUnit(address asset, uint8 d) external {
        unitDecimals[asset] = d;
    }

    function setPool(address a, address b, uint24 fee, address pool) external {
        _pools[keccak256(abi.encode(a, b, fee))] = pool;
        _pools[keccak256(abi.encode(b, a, fee))] = pool;
    }

    function setHealth(uint256 h) external {
        health = h;
    }

    function setReceiverPremiumBp(int256 bp) external {
        receiverPremiumBp = bp;
    }

    function setHealthAfterRepay(uint256 h) external {
        healthAfterRepay = h;
    }

    function setRepayRefused(bool r) external {
        repayRefused = r;
    }

    /// What a reserve holds for withdrawals: unset, more than anything here; set, `amount + 1` stored.
    mapping(address => uint256) internal _liquidity;

    function setLiquidity(address asset, uint256 amount) external {
        _liquidity[asset] = amount + 1;
    }

    /// A pool before virtual accounting: `getVirtualUnderlyingBalance` reverts.
    bool public noVirtual;

    function setNoVirtual(bool v) external {
        noVirtual = v;
    }

    function getVirtualUnderlyingBalance(address asset) public view returns (uint128) {
        require(!noVirtual, "no virtual accounting");
        uint256 l = _liquidity[asset];
        return l == 0 ? type(uint128).max : uint128(l - 1);
    }

    /// The health factor a withdrawal leaves, and a collateral switched off; zero leaves it as it was.
    uint256 public healthAfterWithdraw;
    uint256 public healthAfterCollateralOff;

    function setHealthAfterWithdraw(uint256 h) external {
        healthAfterWithdraw = h;
    }

    function setHealthAfterCollateralOff(uint256 h) external {
        healthAfterCollateralOff = h;
    }

    /// A pool the receiver's repay moves to `sqrtPrice` (its swap's own price impact); zero for none.
    address public movedPool;
    uint160 public movedTo;

    function setReceiverMoves(address pool, uint160 sqrtPrice) external {
        (movedPool, movedTo) = (pool, sqrtPrice);
    }

    /// The account's liquidation threshold, bp, as `getUserAccountData` reports it (0 by default).
    uint256 public liquidationThreshold;

    function setLiquidationThreshold(uint256 bp) external {
        liquidationThreshold = bp;
    }

    /// A debt of `amount` of `asset` for `user`, as interest or a borrow would leave it.
    function setDebt(address user, address asset, uint256 amount) external {
        IWorldToken d = IWorldToken(_reserves[asset].variableDebtTokenAddress);
        uint256 held = d.balanceOf(user);
        if (held > amount) d.burn(user, held - amount);
        else d.mint(user, amount - held);
    }

    /// Collateral `asset` switched on or off for `user`.
    function setCollateralOn(address user, address asset, bool on) external {
        _setCollateral(user, asset, on);
    }

    // the pool
    function ADDRESSES_PROVIDER() external view returns (address) {
        return address(this);
    }

    function getReserveData(address asset) external view returns (AaveReserveData memory) {
        return _reserves[asset];
    }

    function supply(address asset, uint256 amount, address onBehalfOf, uint16) external {
        require(IWorldToken(asset).transferFrom(msg.sender, address(this), amount), "pull");
        IWorldToken(_reserves[asset].aTokenAddress).mint(onBehalfOf, amount);
        _setCollateral(onBehalfOf, asset, true);
    }

    function borrow(address asset, uint256 amount, uint256 mode, uint16, address onBehalfOf) external {
        require(mode == 2, "mode");
        IWorldToken(_reserves[asset].variableDebtTokenAddress).mint(onBehalfOf, amount);
        IWorldToken(asset).mint(msg.sender, amount);
    }

    function repay(address asset, uint256 amount, uint256 mode, address onBehalfOf) external returns (uint256) {
        require(mode == 2 && !repayRefused, "repay");
        IWorldToken d = IWorldToken(_reserves[asset].variableDebtTokenAddress);
        uint256 debt = d.balanceOf(onBehalfOf);
        if (amount > debt) amount = debt;
        require(IWorldToken(asset).transferFrom(msg.sender, address(this), amount), "pull");
        d.burn(onBehalfOf, amount);
        return amount;
    }

    function withdraw(address asset, uint256 amount, address to) external returns (uint256) {
        IWorldToken a = IWorldToken(_reserves[asset].aTokenAddress);
        uint256 held = a.balanceOf(msg.sender);
        if (amount == type(uint256).max) amount = held;
        require(amount <= held, "withdraw");
        require(amount <= getVirtualUnderlyingBalance(asset), "liquidity");
        a.burn(msg.sender, amount);
        IWorldToken(asset).mint(to, amount);
        if (healthAfterWithdraw != 0) health = healthAfterWithdraw;
        return amount;
    }

    function repayWithATokens(address asset, uint256 amount, uint256) external returns (uint256) {
        IWorldToken a = IWorldToken(_reserves[asset].aTokenAddress);
        IWorldToken d = IWorldToken(_reserves[asset].variableDebtTokenAddress);
        uint256 n = d.balanceOf(msg.sender);
        if (amount > n) amount = n;
        if (amount > a.balanceOf(msg.sender)) amount = a.balanceOf(msg.sender);
        a.burn(msg.sender, amount);
        d.burn(msg.sender, amount);
        return amount;
    }

    function setUserEMode(uint8 category) external {
        eMode[msg.sender] = category;
    }

    function setUserUseReserveAsCollateral(address asset, bool on) external {
        _setCollateral(msg.sender, asset, on);
        if (!on && healthAfterCollateralOff != 0) health = healthAfterCollateralOff;
    }

    function _setCollateral(address user, address asset, bool on) internal {
        uint256 bit = 1 << (uint256(_reserves[asset].id) * 2 + 1);
        config[user] = on ? config[user] | bit : config[user] & ~bit;
    }

    function getUserConfiguration(address user) external view returns (uint256) {
        return config[user];
    }

    /// The account's collateral and debt at the oracle's prices (8 decimals), and its settable health.
    function getUserAccountData(address user)
        external
        view
        returns (uint256 collateral, uint256 debt, uint256, uint256, uint256, uint256)
    {
        for (uint256 i; i < _listed.length; ++i) {
            address asset = _listed[i];
            if (unitDecimals[asset] == 0) continue;
            AaveReserveData storage r = _reserves[asset];
            uint256 unit = 10 ** uint256(unitDecimals[asset]);
            collateral += IWorldToken(r.aTokenAddress).balanceOf(user) * price[asset] / unit;
            if (r.variableDebtTokenAddress != address(0)) {
                debt += IWorldToken(r.variableDebtTokenAddress).balanceOf(user) * price[asset] / unit;
            }
        }
        return (collateral, debt, 0, liquidationThreshold, 0, health);
    }

    // the addresses provider and the oracle
    function getPriceOracle() external view returns (address) {
        return address(this);
    }

    function getAssetPrice(address asset) external view returns (uint256) {
        return price[asset];
    }

    function getSourceOfAsset(address asset) external view returns (address) {
        return source[asset];
    }

    // the receiver, its router, the Uniswap factory
    function POOL() external view returns (address) {
        return address(this);
    }

    function ROUTER() external view returns (address) {
        return address(this);
    }

    /// The PSM wrapper the receiver pins (zero: none).
    address public PSM;

    function setPsm(address psm) external {
        PSM = psm;
    }

    function factory() external view returns (address) {
        return address(this);
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        return _pools[keccak256(abi.encode(a, b, fee))];
    }

    /// The fee tier the receiver's latest repay was asked to route through.
    uint24 public lastPoolFee;

    /// The receiver's atomic repay: the caller's debt repaid, its value at AAVE's price plus the premium
    /// taken from the caller's aToken, at most `maxCollateralIn`.
    function repayWithCollateral(
        address collateralAsset,
        address debtAsset,
        uint256 amount,
        uint256 maxCollateralIn,
        uint24 poolFee
    ) external returns (uint256, uint256) {
        lastPoolFee = poolFee;
        uint256 spend = amount * price[debtAsset] * 10 ** uint256(unitDecimals[collateralAsset])
            / (price[collateralAsset] * 10 ** uint256(unitDecimals[debtAsset]));
        spend = uint256(int256(spend) + int256(spend) * receiverPremiumBp / 10_000);
        require(spend <= maxCollateralIn, "max in");
        IWorldToken a = IWorldToken(_reserves[collateralAsset].aTokenAddress);
        require(a.transferFrom(msg.sender, address(this), spend), "pull");
        IWorldToken(_reserves[debtAsset].variableDebtTokenAddress).burn(msg.sender, amount);
        if (healthAfterRepay != 0) health = healthAfterRepay;
        if (movedPool != address(0)) IMovablePool(movedPool).setSqrtPrice(movedTo);
        return (amount, spend);
    }

    /// The bound the receiver's latest converted repay was given, bp.
    uint16 public lastMaxLossBp;

    /// The receiver's converted repay: `flashAmount` of the pinned wrapper's gem sold to it (refused above
    /// `maxLossBp`, as the receiver's par check refuses it), the caller's USDS debt repaid with what that
    /// bought, the rest of it paid to the caller; the flash's value at AAVE's price plus the premium taken
    /// from the caller's aToken, at most `maxCollateralIn`.
    function repayConvertedWithCollateral(
        address collateralAsset,
        uint256 flashAmount,
        uint256 maxCollateralIn,
        uint24 poolFee,
        uint16 maxLossBp
    ) external returns (uint256 repaid, uint256 spend) {
        require(PSM != address(0), "route");
        (lastPoolFee, lastMaxLossBp) = (poolFee, maxLossBp);
        MockPsm w = MockPsm(PSM);
        (address gem, address usds) = (w.gem(), w.usds());
        uint256 g18 = flashAmount * 1e12;
        uint256 bought = g18 - g18 * w.tin() / 1e18;
        require(bought * 10_000 >= g18 * (10_000 - maxLossBp), "conversion short");
        spend = flashAmount * price[gem] * 10 ** uint256(unitDecimals[collateralAsset])
            / (price[collateralAsset] * 10 ** uint256(unitDecimals[gem]));
        spend = uint256(int256(spend) + int256(spend) * receiverPremiumBp / 10_000);
        require(spend <= maxCollateralIn, "max in");
        IWorldToken a = IWorldToken(_reserves[collateralAsset].aTokenAddress);
        require(a.transferFrom(msg.sender, address(this), spend), "pull");
        IWorldToken d = IWorldToken(_reserves[usds].variableDebtTokenAddress);
        uint256 debt = d.balanceOf(msg.sender);
        repaid = bought < debt ? bought : debt;
        d.burn(msg.sender, repaid);
        if (bought > repaid) IWorldToken(usds).mint(msg.sender, bought - repaid);
        if (healthAfterRepay != 0) health = healthAfterRepay;
        if (movedPool != address(0)) IMovablePool(movedPool).setSqrtPrice(movedTo);
    }
}

/*
 * Sky's USDS PSM wrapper as the leg and the receiver call it: `sellGem` pulls the gem and mints USDS less
 * the fee in, `buyGem` pulls USDS plus the fee out and mints the gem; a halted fee (`type(uint256).max`)
 * overflows as the wrapper's own arithmetic does. `shortBp` pays that much less than the fee says (a
 * wrapper only the leg's balances catch); `factor` is its conversion factor.
 */
contract MockPsm {
    address public gem;
    address public usds;
    uint256 public tin;
    uint256 public tout;
    uint256 public shortBp;
    uint256 public factor = 1e12;
    uint256 public calls;

    constructor(address g, address u) {
        (gem, usds) = (g, u);
    }

    function setFees(uint256 feeIn, uint256 feeOut) external {
        (tin, tout) = (feeIn, feeOut);
    }

    function setShortBp(uint256 bp) external {
        shortBp = bp;
    }

    function setFactor(uint256 f) external {
        factor = f;
    }

    function to18ConversionFactor() external view returns (uint256) {
        return factor;
    }

    function sellGem(address usr, uint256 gemAmt) external returns (uint256 out) {
        ++calls;
        uint256 g18 = gemAmt * 1e12;
        out = g18 - g18 * tin / 1e18;
        require(IWorldToken(gem).transferFrom(msg.sender, address(this), gemAmt), "pull gem");
        IWorldToken(usds).mint(usr, out - out * shortBp / 10_000);
    }

    function buyGem(address usr, uint256 gemAmt) external returns (uint256 usdsIn) {
        ++calls;
        uint256 g18 = gemAmt * 1e12;
        usdsIn = g18 + g18 * tout / 1e18;
        require(IWorldToken(usds).transferFrom(msg.sender, address(this), usdsIn), "pull usds");
        IWorldToken(gem).mint(usr, gemAmt - gemAmt * shortBp / 10_000);
    }
}

/// AAVE's RewardsController and Merkl's distributor: each claim mints its reward to the caller (AAVE) or
/// to the users named (Merkl).
contract MockRewards {
    address public token;
    uint256 public perClaim;

    function set(address t, uint256 amount) external {
        (token, perClaim) = (t, amount);
    }

    function claimAllRewardsToSelf(address[] calldata)
        external
        returns (address[] memory rewards, uint256[] memory amounts)
    {
        IWorldToken(token).mint(msg.sender, perClaim);
        rewards = new address[](1);
        amounts = new uint256[](1);
        (rewards[0], amounts[0]) = (token, perClaim);
    }

    function claim(address[] calldata users, address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata)
        external
    {
        for (uint256 i; i < users.length; ++i) {
            IWorldToken(tokens[i]).mint(users[i], amounts[i]);
        }
    }
}

interface ISwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// A Uniswap V3 pool at a fixed price that fills in full, with Uniswap's price-limit checks by direction;
/// what it pays out it mints.
contract MockSwapPool {
    uint160 internal constant MIN_SQRT = 4295128739;
    uint160 internal constant MAX_SQRT = 1461446703485210103287273052203988822378723970342;
    address public token0;
    address public token1;
    uint24 public fee;
    uint160 public sqrtPriceX96;
    uint256 public outPer0; // token1 out per token0 in, 1e18
    uint256 public outPer1; // token0 out per token1 in, 1e18
    bool public lastZeroForOne;
    uint160 public lastLimit;
    /// No liquidity between the price and any limit: a swap fills nothing, its callback owed (0, 0), as a
    /// real pool answers then.
    bool public zeroFill;
    /// A call this pool makes during its swap, before its own callback (zero: none).
    address public hook;
    bytes public hookData;

    constructor(address a, address b, uint24 fee_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        fee = fee_;
    }

    function set(uint160 p, uint256 r0, uint256 r1) external {
        (sqrtPriceX96, outPer0, outPer1) = (p, r0, r1);
    }

    function setZeroFill(bool on) external {
        zeroFill = on;
    }

    function setHook(address target, bytes calldata data) external {
        (hook, hookData) = (target, data);
    }

    /// The swap callback asked of `leg` from this pool, outside any swap of its own.
    function poke(address leg, int256 a0, int256 a1) external {
        ISwapCallback(leg).uniswapV3SwapCallback(a0, a1, "");
    }

    /// The price alone, as a swap through the pool leaves it.
    function setSqrtPrice(uint160 p) external {
        sqrtPriceX96 = p;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, 0, 0, 0, 0, 0, true);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 limit, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        require(
            zeroForOne ? limit < sqrtPriceX96 && limit > MIN_SQRT : limit > sqrtPriceX96 && limit < MAX_SQRT, "SPL"
        );
        (lastZeroForOne, lastLimit) = (zeroForOne, limit);
        if (zeroFill) {
            ISwapCallback(msg.sender).uniswapV3SwapCallback(0, 0, data);
            return (0, 0);
        }
        uint256 amountIn = uint256(amountSpecified);
        uint256 out = amountIn * (zeroForOne ? outPer0 : outPer1) / 1e18;
        (address tin, address tout) = zeroForOne ? (token0, token1) : (token1, token0);
        IWorldToken(tout).mint(recipient, out);
        (a0, a1) = zeroForOne ? (int256(amountIn), -int256(out)) : (-int256(out), int256(amountIn));
        uint256 before = IWorldToken(tin).balanceOf(address(this));
        if (hook != address(0)) {
            (bool ok, bytes memory reason) = hook.call(hookData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(reason, 0x20), mload(reason))
                }
            }
        }
        ISwapCallback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        require(IWorldToken(tin).balanceOf(address(this)) >= before + amountIn, "IIA");
    }
}
