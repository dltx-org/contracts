// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20, IRepayWithCollateral, IUniswapV3Pool} from "./interfaces/Protocols.sol";
import {AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";

/*
 * The AAVE V3 leg's SALES: a swap on one of the owner's pools, held to its band around AAVE's price; the
 * debt repaid with collateral through the receiver within the same bound; the band's price limits and
 * the bound on the collateral a repayment may spend. Inherited by the leg and its modules beside
 * `AaveV3LegDebt`; its state is `AaveStore`.
 */
abstract contract AaveV3LegSwaps is AaveV3LegState {
    /// The most aToken that may pay `debt` USDC: the debt at the REFERENCE plus the bound (at a discount,
    /// AAVE's price would cap the receiver below what buys the flash loan back).
    function _collateralBound(uint256 debt) internal view returns (uint256) {
        (, uint256 pr, uint256 pu) = _prices();
        return debt * pu * _unit() * (10_000 + AaveStore.get().oracleBoundBp) / (pr * 1e6 * 10_000);
    }

    /// Entry `i` of the pool set: its pool and fee tier; `NoPool` past the set.
    function _pool(uint256 i) internal view returns (address, uint24) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (i >= s.poolCount) revert NoPool();
        AaveStore.SwapPool storage e = s.pools[i];
        return (e.pool, e.fee);
    }

    /// A sale on pool `i` of the set, either way: `minOut` raised to the bound against the REFERENCE, the
    /// shortfall against AAVE's prices charged to the 24-hour budget when `charge`.
    function _swap(uint256 i, bool assetToUsdc, uint256 amountIn, uint256 minOut, bool charge)
        internal
        returns (uint256 out)
    {
        (address pool,) = _pool(i);
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert ZeroAmount();
        (uint256 pa, uint256 pr, uint256 pu) = _prices();
        uint256 unit = _unit();
        uint256 bound = AaveStore.get().oracleBoundBp;
        uint256 floor = assetToUsdc
            ? amountIn * pr * 1e6 * (10_000 - bound) / (pu * unit * 10_000)
            : amountIn * pu * unit * (10_000 - bound) / (pr * 1e6 * 10_000);
        if (minOut < floor) minOut = floor;
        uint256 equity = charge ? _equity() : 0;
        bool zeroForOne = assetToUsdc == AaveStore.get().isToken0;
        uint256 paid;
        (paid, out) =
            _poolSwap(pool, zeroForOne, int256(amountIn), amountIn, zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE);
        if (out < minOut) revert SwapShort();
        (uint256 valueIn, uint256 valueOut) =
            assetToUsdc ? (paid * pa / unit, out * pu / 1e6) : (paid * pu / 1e6, out * pa / unit);
        uint256 loss = valueIn > valueOut ? valueIn - valueOut : 0;
        if (charge) _charge(loss, equity);
        emit Swapped(assetToUsdc, paid, out, loss);
    }

    /// A swap on `pool`, `zeroForOne` deciding the direction, to `limit`: exact input for a positive
    /// `amount`, exact output for a negative one (a pool that runs out of liquidity delivers less, which
    /// the caller judges). That pool alone may call back during it, once, for at most `maxIn` of the token
    /// this direction pays. What it took and what it delivered.
    function _poolSwap(address pool, bool zeroForOne, int256 amount, uint256 maxIn, uint160 limit)
        internal
        returns (uint256 paid, uint256 out)
    {
        AaveStore.AaveLayout storage s = AaveStore.get();
        (s.swapActive, s.swapZeroForOne, s.swapMax) = (pool, zeroForOne, maxIn);
        (int256 a0, int256 a1) = IUniswapV3Pool(pool).swap(address(this), zeroForOne, amount, limit, "");
        (s.swapActive, s.swapZeroForOne, s.swapMax) = (address(0), false, 0);
        (int256 p, int256 g) = zeroForOne ? (a0, a1) : (a1, a0);
        paid = uint256(p);
        out = uint256(-g);
    }

    /// The atomic repay through the receiver at the fee tier of pool `i` of the set (the receiver's router
    /// reaches that very pool: the set holds only its factory's pools): `debt` USDC flash-loaned (on the
    /// `PSM` route converted to USDS by the receiver's pinned wrapper, held to par less `debtCapBp`);
    /// `maxCollateral` within the bound of the debt at the reference; what moved measured afterwards, the
    /// debt repaid read in USDC's units at par (rounded down), its shortfall against the REFERENCE within
    /// the bound and (when `charge`) its shortfall against AAVE's price charged to the budget; the health
    /// factor never lower.
    function _repayWithCollateral(uint256 i, uint256 debt, uint256 maxCollateral, bool charge) internal {
        (, uint24 fee) = _pool(i);
        bool converts = _converts();
        // a USDS debt: never more USDC flash-loaned than the debt at par, so the receiver returns at most dust
        if (converts) {
            uint256 owing = _debt();
            if (debt > owing) debt = owing;
        }
        if (debt == 0) revert ZeroAmount();
        if (maxCollateral > _collateralBound(debt)) revert AboveBound();
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 hfBefore = _health();
        uint256 equity = charge ? _equity() : 0;
        uint256[4] memory before = _snapshot();

        // the receiver's sale of its flash loan to the wrapper: refused here first on a closed route
        if (converts) _psmFee(true);
        IERC20(s.aAsset).approve(RECEIVER, maxCollateral);
        if (converts) {
            IRepayWithCollateral(RECEIVER).repayConvertedWithCollateral(s.asset, debt, maxCollateral, fee, s.debtCapBp);
        } else {
            IRepayWithCollateral(RECEIVER).repayWithCollateral(s.asset, USDC, debt, maxCollateral, fee);
        }
        IERC20(s.aAsset).approve(RECEIVER, 0);

        uint256[4] memory afterwards = _snapshot();
        // the collateral that left, aToken and idle asset together, never below zero: what anyone parks on
        // the receiver comes back here as a gift, read as nothing out
        uint256 collateralOut = before[0] + before[2] > afterwards[0] + afterwards[2]
            ? before[0] + before[2] - afterwards[0] - afterwards[2]
            : 0;
        uint256 debtIn = (before[1] - afterwards[1]) / (converts ? PSM_SCALE : 1) + (afterwards[3] - before[3]);
        (uint256 pa, uint256 pr, uint256 pu) = _prices();
        uint256 unit = _unit();
        uint256 valueIn = debtIn * pu / 1e6;
        uint256 refOut = collateralOut * pr / unit;
        if (refOut > valueIn && (refOut - valueIn) * 10_000 > refOut * s.oracleBoundBp) revert AboveBound();
        uint256 valueOut = collateralOut * pa / unit;
        uint256 loss = valueOut > valueIn ? valueOut - valueIn : 0;
        if (charge) _charge(loss, equity);
        if (_health() < hfBefore) revert HealthFell();
        emit RepaidWithCollateral(before[1] - afterwards[1], collateralOut, loss);
    }

    /*
     * The pool's price limit, as Uniswap's `sqrtPriceX96`, for a sale of a token worth `pIn` (8
     * decimals) at `pUsdc`, less `bandBp`; PURE, every input an argument (the reward's sale calls it
     * too). The raw price is P = pIn · 10^6 / (pUsdc · 10^decimals) USDC units per token unit:
     * - the token is token0: the limit is sqrt(P · (1 − band)) · 2^96, rounded UP; the sale is zeroForOne
     *   and is refused while slot0 ≤ limit (after the receiver's swap: slot0 < limit);
     * - the token is token1: the pool's price is 1/P, the limit 2^192 / x with x the token0 form, rounded
     *   DOWN; the sale is oneForZero and is refused while slot0 ≥ limit (after: slot0 > limit).
     * Both by `Math.mulDiv`: the direct token1 formula would reach about 6·10^81 at 18 decimals.
     */
    function _limitAt(uint256 pIn, uint256 pUsdc, uint256 bandBp, uint256 decimals, bool isToken0)
        internal
        pure
        returns (uint160)
    {
        uint256 x = Math.sqrt(
            Math.mulDiv(pIn * (10_000 - bandBp) * 1e6, 1 << 192, pUsdc * 10_000 * 10 ** decimals, Math.Rounding.Ceil),
            Math.Rounding.Ceil
        );
        return uint160(isToken0 ? x : Math.mulDiv(1 << 96, 1 << 96, x));
    }

    /// Whether the pool's price `p` is already beyond the band's `limit` for a sale of a token that is the
    /// pool's token0 (`isToken0`) or token1: at or past it before a sale (`strict` false), past it after
    /// one (`strict` true).
    function _beyond(uint160 p, uint160 limit, bool strict, bool isToken0) internal pure returns (bool) {
        if (isToken0) return strict ? p < limit : p <= limit;
        return strict ? p > limit : p >= limit;
    }

    /// The asset's sales' limit while unwinding, on a pool of fee tier `fee`: the reference less
    /// `min(EXIT_BAND_BP, oracleBoundBp − the pool's fee)`; with the reference and USDC's price it was
    /// computed from.
    function _bandLimit(uint24 fee) internal view returns (uint160 limit, uint256 pr, uint256 pu) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 band = s.oracleBoundBp - fee / 100;
        (, pr, pu) = _prices();
        limit = _limitAt(pr, pu, band < EXIT_BAND_BP ? band : EXIT_BAND_BP, s.decimals, s.isToken0);
    }

    function _sqrtPrice(address pool) internal view returns (uint160 p) {
        (p,,,,,,) = IUniswapV3Pool(pool).slot0();
    }
}
