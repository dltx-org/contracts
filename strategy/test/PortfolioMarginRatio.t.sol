// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {PortfolioMarginRatio} from "../src/lib/PortfolioMarginRatio.sol";

/*
 * The portfolio-margin ratio, its domain and the two reduction rules, on a measured account and as a
 * property: on the domain the leg's ratio is never below the venue's measured form (no offset, the price
 * the median of spot, mark and oracle, the maintenance at the mark), up to a ratio of 2.
 */
contract PortfolioMarginRatioTest is Test {
    /// A measured leveraged account: USDC borrowed 57,989.36821601, none supplied, account value 9,318.15,
    /// HYPE supplied 1,499.93461674, short 1,500 HYPE, every price 62.6138, LTV 0.65, 10x. The venue
    /// reported 0.7063942676.
    function measured() internal pure returns (PortfolioMarginRatio.Reading memory r) {
        r.supplyHype = 149_993_461_674;
        r.borrowUsdc = 5_798_936_821_601;
        r.supplyUsdc = 0;
        r.accountValue = 9_318_150_000;
        r.szi = -150_000;
        r.mark = 626_138;
        r.oracle = 626_138;
        r.spotPx = 62_613_800;
        r.ltvX1e4 = 6500;
        r.maxLeverage = 10;
        r.perpSzDecimals = 2;
    }

    function test_ratioOnTheMeasuredAccount() public pure {
        uint256 bp = PortfolioMarginRatio.ratioBp(measured());
        assertGe(bp, 7064, "at or above the venue's 0.70639");
        assertLe(bp, 7110, "within the conversion band and the offset");
    }

    function test_cashOnTheMeasuredAccount() public pure {
        assertEq(PortfolioMarginRatio.cashT(measured()), -48_671_218_217);
    }

    function test_cashRoundsDown() public pure {
        PortfolioMarginRatio.Reading memory r;
        r.supplyUsdc = 1; // 1e-8 USDC
        assertEq(PortfolioMarginRatio.cashT(r), 0);
        r.supplyUsdc = 0;
        r.borrowUsdc = 1;
        assertEq(PortfolioMarginRatio.cashT(r), -1);
        r.accountValue = -3;
        r.borrowUsdc = 0;
        assertEq(PortfolioMarginRatio.cashT(r), -3);
    }

    function test_cases() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.InForm));
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, true)), uint8(PortfolioMarginRatio.Case.InForm));

        r.borrowUsdc = 0;
        r.supplyUsdc = 100e8;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.LoanFree));
        // an order that may borrow takes the loan-free account out of that case
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, true)), uint8(PortfolioMarginRatio.Case.OutOfDomain));

        // a loan with the cash at or above zero is outside the sampled region
        r = measured();
        r.accountValue = 57_989_368_217; // T = +0.00000099, rounded down to 0
        assertEq(PortfolioMarginRatio.cashT(r), 0);
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        r.accountValue = 57_989_368_216;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.InForm));
    }

    function test_outOfDomainReadings() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.maxLeverage = 0;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
        r = measured();
        r.ltvX1e4 = 10_001;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        r = measured();
        r.perpSzDecimals = 7;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        r = measured();
        r.supplyHype = PortfolioMarginRatio.MAX_SUPPLY_HYPE;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        r.supplyHype = PortfolioMarginRatio.MAX_SUPPLY_HYPE - 1;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.InForm));
    }

    /// A HYPE loan (a spot sale past the HYPE supplied) leaves the measured form: out of the domain, with or
    /// without a USDC loan, and never loan-free.
    function test_hypeBorrowIsOutOfDomain() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.borrowHype = 1;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
        r.borrowUsdc = 0;
        r.supplyUsdc = 100e8;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        r.borrowHype = 0;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.LoanFree));
    }

    /// Only a short (or no position) was sampled: a long perp is out of the domain.
    function test_longIsOutOfDomain() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.szi = 1;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.OutOfDomain));
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
        r.szi = 0;
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.InForm));
    }

    /// Outside the form the ratio is the largest value, so a caller that skipped the case refuses growth.
    function test_ratioOutsideTheFormIsTheLargest() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.borrowUsdc = 0;
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
        r = measured();
        r.accountValue = 60_000e6;
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
    }

    /// A loan with nothing left in the denominator: no collateral, no short.
    function test_ratioWithNoDenominator() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.supplyHype = 0;
        r.szi = 0;
        assertEq(PortfolioMarginRatio.ratioBp(r), type(uint256).max);
    }

    function test_buyback() public pure {
        assertTrue(PortfolioMarginRatio.buybackSafe(9500, 525, 10));
        assertFalse(PortfolioMarginRatio.buybackSafe(9500, 526, 10));
        // a ratio of 1.10 and a cost of 5 %: refused
        assertFalse(PortfolioMarginRatio.buybackSafe(11_000, 500, 10));
        assertFalse(PortfolioMarginRatio.buybackSafe(20_000, 0, 10));
        assertFalse(PortfolioMarginRatio.buybackSafe(0, 0, 0));
    }

    /// Index 100, spot 70, fee 7 bp, ratio 0.95, LTV 0.65: a sale lowers the collateral faster than the cash
    /// it brings lowers the numerator.
    function test_spotSaleCounterexample() public pure {
        assertFalse(PortfolioMarginRatio.spotSaleSafe(9500, 70e6, 7, 6500, 100e6));
        // at the index the same sale is safe
        assertTrue(PortfolioMarginRatio.spotSaleSafe(9500, 100e6, 7, 6500, 100e6));
        // the edge: p (1 - f) = r LT Pc exactly
        assertTrue(PortfolioMarginRatio.spotSaleSafe(5000, 4125, 0, 6500, 10_000));
        assertFalse(PortfolioMarginRatio.spotSaleSafe(5000, 4124, 0, 6500, 10_000));
        assertFalse(PortfolioMarginRatio.spotSaleSafe(0, 1, 10_001, 0, 1));
    }

    function test_pcUpper() public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        // 62.6138 x 1.005 = 62.926869, rounded up
        assertEq(PortfolioMarginRatio.pcUpper(r), 62_926_869);
        r.spotPx = 70e6;
        assertEq(PortfolioMarginRatio.pcUpper(r), 70e6);
        r.spotPx = 1;
        r.oracle = 626_139;
        // 62.6139 x 1.005 = 62.9269695 -> 62.926970
        assertEq(PortfolioMarginRatio.pcUpper(r), 62_926_970);
    }

    // ---------------------------------------------------------------------------------------------------
    // The bound as a property

    /// The measured form with no offset: (2 MM - T) / (LT C P + MM), P the median of spot, mark and
    /// oracle, MM at the mark, as an exact fraction in units of 1e-14 USD (both scaled by 2 L 2e4).
    function venue(PortfolioMarginRatio.Reading memory r) internal pure returns (int256 n, uint256 d) {
        uint256 scale = 10 ** r.perpSzDecimals;
        uint256 a = uint256(r.spotPx);
        uint256 b = uint256(r.mark) * scale;
        uint256 c = uint256(r.oracle) * scale;
        uint256 p = median(a, b, c);
        uint256 szi = r.szi < 0 ? uint256(-int256(r.szi)) : uint256(int256(r.szi));
        uint256 ntl = szi * uint256(r.mark) * 1e8;
        int256 t =
            int256(r.accountValue) * 1e8 + int256(uint256(r.supplyUsdc)) * 1e6 - int256(uint256(r.borrowUsdc)) * 1e6;
        uint256 l2 = 2 * uint256(r.maxLeverage);
        n = 2e4 * (2 * int256(ntl) - int256(l2) * t);
        d = l2 * (1e4 + uint256(r.ltvX1e4)) * uint256(r.supplyHype) * p + 2e4 * ntl;
    }

    function median(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        if (a > b) (a, b) = (b, a);
        if (b > c) (b, c) = (c, b);
        if (a > b) (a, b) = (b, a);
        return b;
    }

    function within20(uint256 base, uint256 bp) internal pure returns (uint256) {
        return base * bp / 10_000;
    }

    function testFuzz_neverBelowTheVenue(
        uint64 supplyHype,
        uint64 borrowUsdc,
        uint64 supplyUsdc,
        int64 accountValue,
        int64 szi,
        uint64 base,
        uint16 markBp,
        uint16 oracleBp,
        uint16 spotBp,
        uint16 ltv,
        uint8 maxLeverage,
        uint8 szd
    ) public pure {
        PortfolioMarginRatio.Reading memory r;
        r.perpSzDecimals = uint8(bound(szd, 0, 6));
        r.maxLeverage = uint8(bound(maxLeverage, 1, 50));
        r.ltvX1e4 = uint64(bound(ltv, 0, 10_000));
        // a base price between $0.01 and $1M at 1e-6 USD per HYPE, the three within 20 % of each other
        base = uint64(bound(base, 1e4, 1e12));
        r.spotPx = uint64(within20(base, bound(spotBp, 9_000, 11_000)));
        uint256 scale = 10 ** r.perpSzDecimals;
        r.mark = uint64(within20(base, bound(markBp, 9_000, 11_000)) / scale);
        r.oracle = uint64(within20(base, bound(oracleBp, 9_000, 11_000)) / scale);
        vm.assume(r.mark > 0 && r.oracle > 0);
        r.supplyHype = uint64(bound(supplyHype, 0, PortfolioMarginRatio.MAX_SUPPLY_HYPE - 1));
        r.borrowUsdc = uint64(bound(borrowUsdc, 1, 1e18));
        r.supplyUsdc = uint64(bound(supplyUsdc, 0, 1e18));
        r.accountValue = int64(bound(accountValue, -1e16, 1e16));
        r.szi = int64(bound(szi, -1e12, 0));
        vm.assume(PortfolioMarginRatio.cashT(r) < 0);
        assertEq(uint8(PortfolioMarginRatio.caseOf(r, false)), uint8(PortfolioMarginRatio.Case.InForm));

        uint256 bp = PortfolioMarginRatio.ratioBp(r);
        (int256 n, uint256 d) = venue(r);
        if (d == 0 || n > 2 * int256(d)) {
            // the venue's ratio is above 2: the leg's is too
            assertGe(bp, 20_000, "at or above 2");
        } else {
            // bp / 1e4 >= n / d
            assertGe(bp * d, 1e4 * uint256(n), "never below the venue's ratio");
        }
    }

    /// The leg's ratio follows the venue's within the band and the offset on ordinary states: a cap set on
    /// it does not cost more than the band's share of the ratio.
    function testFuzz_ratioNotFarAbove(uint64 borrow, uint16 spread) public pure {
        PortfolioMarginRatio.Reading memory r = measured();
        r.borrowUsdc = uint64(bound(borrow, 5_000_000e8, 6_000_000e8)) / 100;
        r.oracle = uint64(bound(spread, 626_000, 626_300));
        vm.assume(PortfolioMarginRatio.cashT(r) < 0);
        uint256 bp = PortfolioMarginRatio.ratioBp(r);
        (int256 n, uint256 d) = venue(r);
        // within 60 bp of the ratio, plus the offset's 20 USD over the denominator, plus the rounding up
        uint256 offset = 2e4 * 20 * 20e14;
        assertLe(bp * d, uint256(n) * 1e4 + d * 60 + offset * 1e4 + d);
    }
}
