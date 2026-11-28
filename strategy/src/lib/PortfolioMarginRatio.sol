// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * A portfolio-margin account's ratio, computed so that it is never below the venue's, its domain, and the
 * two rules under which a protective reduction lowers it.
 *
 * The form. With `T` the account's signed USDC, `C` its HYPE supplied, `MM` its short's maintenance and
 * `LT = (1 + LTV) / 2`, the venue's ratio is measured as `(2 MM - T) / (LT C P + MM)`, `P` HYPE's price
 * index. The leg computes `r = N / D` with every term moved against the account:
 *   N = 2 MM - T + 20 USDC,
 *   D = LT C P + MM,
 *   MM = |szi| max(mark, oracle) / (2 maxLeverage)   (the first tier's rate, at the higher price),
 *   P  = min(spot, mark k_low, oracle k_low)         (a lower bound of the index; k_low = 1 - the band),
 *   T  = account value + USDC supplied - USDC borrowed,
 *   C  = HYPE's supply value as read.
 * On the domain (`Case.InForm`: a USDC loan, no HYPE borrowed, no long perp position, `T` below zero, the
 * reads in range, the collateral under the per-user supply cap) and with the conversion within the band,
 * the leg's ratio is at or above the smaller of the venue's ratio and 2. Every cap the leg sets is below 1, so a ratio admitted under it is admitted by the
 * venue too. Without a loan of either token and with no order able to borrow (`Case.LoanFree`) the form
 * does not apply and the account carries no portfolio-margin debt: its ratio is 0.
 *
 * Preconditions the caller checks, not visible in a reading: the account's collateral is below the HYPE
 * reserve's caps (read from the reserve), so the venue values it uncapped; no token other than USDC and
 * HYPE is borrowed or borrowable by the leg's orders; the short is within the first maintenance tier.
 *
 * Units. The reads arrive in the venue's units: borrow and supply values at 8 decimals, the perp's
 * account value at 6, a perp price at 10^-(6 - perpSzDecimals) USD per whole token with sizes at
 * 10^-perpSzDecimals tokens (so size x price is at 6 decimals of USD whatever the decimals). HYPE's spot
 * price is taken at 6 decimals of USD: the venue reads a spot price at 10^-(8 - szDecimals), which is 6
 * for HYPE's 2 size decimals; a caller holding a pair of other size decimals normalises it first. The library works in one unit, 10^-14 USD, reached
 * from every read by a multiplication alone: 8-decimal values x 10^6, 6-decimal values x 10^8, and
 * `C x P` (10^-8 HYPE x 10^-6 USD) as it is. Prices compared or returned are at 6 decimals of USD per HYPE.
 * `N` and `D` are both scaled by `2 maxLeverage x 2 x 10^4`, which clears `MM`'s and `LT`'s denominators,
 * so the only roundings are `P`'s conversion (down), `T` returned at 6 decimals (down) and the ratio
 * (up). No term can overflow: every product stays below 2^190 for any reading of 64-bit words.
 */
library PortfolioMarginRatio {
    /// The conversion band: the index's conversion of the perp's prices to USDC is taken within this of 1.
    uint256 internal constant CONV_BAND_BP = 50;
    /// The venue's minimum borrow offset, added to the numerator, at 10^-14 USD.
    uint256 internal constant OFFSET = 20e14;
    /// HYPE's per-user supply cap at 8 decimals: the domain keeps the collateral strictly under it.
    uint64 internal constant MAX_SUPPLY_HYPE = 1_000_000e8;

    uint256 private constant BP = 10_000;
    /// A perp price at 10^-(6 - szDecimals) times 10^szDecimals is at 10^-6: szDecimals at most 6.
    uint8 private constant MAX_PERP_SZ_DECIMALS = 6;

    /// One reading of the account, in the venue's units.
    struct Reading {
        uint64 supplyHype; // HYPE supply value, 8 decimals
        uint64 borrowHype; // HYPE borrow value, 8 decimals: any amount puts the account out of the domain
        uint64 borrowUsdc; // USDC borrow value, 8 decimals
        uint64 supplyUsdc; // USDC supply value, 8 decimals
        int64 accountValue; // the perp's account value, 6 decimals
        int64 szi; // the HYPE perp position, 10^-perpSzDecimals HYPE, negative short: a long is out of the domain
        uint64 mark; // the perp's mark, 10^-(6 - perpSzDecimals) USD
        uint64 oracle; // the perp's oracle, same unit
        uint64 spotPx; // HYPE's spot price, 6 decimals of USD (normalised by the caller)
        uint64 ltvX1e4; // HYPE's loan-to-value, x 10^4
        uint8 maxLeverage; // the perp's maximum leverage: the first tier's maintenance is half its inverse
        uint8 perpSzDecimals;
    }

    /// `LoanFree`: no loan of USDC or HYPE and none can arise, ratio 0. `InForm`: the form bounds the venue's ratio.
    /// `OutOfDomain`: neither; growth is refused.
    enum Case {
        LoanFree,
        InForm,
        OutOfDomain
    }

    /// Which case a reading is in; `mayBorrow` when an order in flight or proposed may borrow at its worst.
    function caseOf(Reading memory r, bool mayBorrow) internal pure returns (Case) {
        if (r.borrowUsdc == 0 && r.borrowHype == 0 && !mayBorrow) return Case.LoanFree;
        return inForm(r) ? Case.InForm : Case.OutOfDomain;
    }

    /// The ratio in basis points, rounded up; the largest value outside `Case.InForm` or with nothing in
    /// the denominator, so a growth check on it refuses.
    function ratioBp(Reading memory r) internal pure returns (uint256) {
        if (!inForm(r)) return type(uint256).max;
        uint256 l2 = 2 * uint256(r.maxLeverage);
        uint256 ntl = notional(r);
        // N x 2 L x 2e4 = 2e4 (2 ntl - 2 L T + 2 L OFFSET), positive here since T < 0
        uint256 n = 2 * BP * (2 * ntl + l2 * uint256(-cash14(r)) + l2 * OFFSET);
        // D x 2 L x 2e4 = 2 L (1e4 + LTV) C P + 2e4 ntl
        uint256 d = l2 * (BP + uint256(r.ltvX1e4)) * uint256(r.supplyHype) * priceLow(r) + 2 * BP * ntl;
        if (d == 0) return type(uint256).max;
        return (n * BP + d - 1) / d;
    }

    /// The account's signed USDC at 6 decimals, rounded down.
    function cashT(Reading memory r) internal pure returns (int256 usd1e6) {
        int256 t = cash14(r);
        usd1e6 = t / 1e8;
        if (t % 1e8 < 0) usd1e6 -= 1;
    }

    /// A short buyback at cost `costBp` (band plus fee) lowers the ratio `rBp` when `c <= (2 - r) m`, `m` the
    /// first tier's maintenance rate `1 / (2 maxLeverage)`: a higher tier only adds to the margin released.
    function buybackSafe(uint256 rBp, uint256 costBp, uint8 maxLeverage) internal pure returns (bool) {
        if (maxLeverage == 0 || rBp >= 2 * BP || costBp > 2 * BP) return false;
        return costBp * 2 * uint256(maxLeverage) <= 2 * BP - rBp;
    }

    /// A spot sale at limit `limitPx` (6 decimals) and fee `feeBp` lowers the ratio `rBp` when
    /// `p (1 - f) >= r LT Pc`, `Pc` an upper bound of the price the venue values the collateral at. An
    /// argument out of range is refused.
    function spotSaleSafe(uint256 rBp, uint256 limitPx, uint256 feeBp, uint64 ltvX1e4, uint256 pcUpper_)
        internal
        pure
        returns (bool)
    {
        if (feeBp > BP || ltvX1e4 > BP || rBp > type(uint64).max) return false;
        if (limitPx > type(uint128).max || pcUpper_ > type(uint128).max) return false;
        // p (1e4 - f) / 1e4 >= rBp / 1e4 x (1e4 + ltv) / 2e4 x Pc, both sides times 1e4 x 2e4
        return limitPx * (BP - feeBp) * 2 * BP >= rBp * (BP + uint256(ltvX1e4)) * pcUpper_;
    }

    /// An upper bound of the collateral's price index, 6 decimals: max(spot, mark k_high, oracle k_high),
    /// rounded up; the largest value for a reading out of range.
    function pcUpper(Reading memory r) internal pure returns (uint256) {
        if (r.perpSzDecimals > MAX_PERP_SZ_DECIMALS) return type(uint256).max;
        uint256 scale = 10 ** uint256(r.perpSzDecimals);
        uint256 hi = r.mark > r.oracle ? r.mark : r.oracle;
        uint256 perp = (hi * scale * (BP + CONV_BAND_BP) + BP - 1) / BP;
        return perp > r.spotPx ? perp : r.spotPx;
    }

    // -----------------------------------------------------------------------------------------------------

    /// The form's domain: a USDC loan, no HYPE loan, no long, the cash below zero, the reads in range, the
    /// collateral under its supply cap.
    function inForm(Reading memory r) private pure returns (bool) {
        return r.borrowUsdc > 0 && r.borrowHype == 0 && r.szi <= 0 && r.maxLeverage > 0 && r.ltvX1e4 <= BP
            && r.perpSzDecimals <= MAX_PERP_SZ_DECIMALS && r.supplyHype < MAX_SUPPLY_HYPE && cash14(r) < 0;
    }

    /// `T` at 10^-14 USD, exact.
    function cash14(Reading memory r) private pure returns (int256) {
        return int256(r.accountValue) * 1e8 + int256(uint256(r.supplyUsdc)) * 1e6 - int256(uint256(r.borrowUsdc)) * 1e6;
    }

    /// The short's notional at the higher of mark and oracle, 10^-14 USD, exact.
    function notional(Reading memory r) private pure returns (uint256) {
        uint256 size = r.szi < 0 ? uint256(-int256(r.szi)) : uint256(int256(r.szi));
        uint256 hi = r.mark > r.oracle ? r.mark : r.oracle;
        return size * hi * 1e8;
    }

    /// `P`: min(spot, mark k_low, oracle k_low), 6 decimals, each conversion rounded down.
    function priceLow(Reading memory r) private pure returns (uint256) {
        uint256 scale = 10 ** uint256(r.perpSzDecimals);
        uint256 lo = r.mark < r.oracle ? r.mark : r.oracle;
        uint256 perp = lo * scale * (BP - CONV_BAND_BP) / BP;
        return perp < r.spotPx ? perp : r.spotPx;
    }
}
