// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {PortfolioMarginRatio} from "../src/lib/PortfolioMarginRatio.sol";

/*
 * The portfolio-margin ratio held to its shared fixture: every reading and argument of
 * `test/fixtures/portfolio-margin-ratio.json` through the library, its answers required equal to the
 * file's. The off-chain port of the library reads the same file and is held to the same answers, so
 * the two compute one rule.
 */
contract PortfolioMarginRatioFixtureTest is Test {
    string internal json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/portfolio-margin-ratio.json"));
    }

    function test_constantsMatchTheFixture() public view {
        assertEq(PortfolioMarginRatio.CONV_BAND_BP, _u(".constants.CONV_BAND_BP"), "CONV_BAND_BP");
        assertEq(PortfolioMarginRatio.OFFSET, _u(".constants.OFFSET"), "OFFSET");
        assertEq(uint256(PortfolioMarginRatio.MAX_SUPPLY_HYPE), _u(".constants.MAX_SUPPLY_HYPE"), "MAX_SUPPLY_HYPE");
    }

    function test_readingsMatchTheFixture() public view {
        uint256 n;
        for (; vm.keyExistsJson(json, _at("readings", n)); ++n) {
            string memory p = string.concat(_at("readings", n), ".");
            PortfolioMarginRatio.Reading memory r = _reading(string.concat(p, "reading."));
            string memory i = vm.toString(n);
            assertEq(uint256(PortfolioMarginRatio.caseOf(r, false)), _u(string.concat(p, "case")), string.concat("case ", i));
            assertEq(
                uint256(PortfolioMarginRatio.caseOf(r, true)),
                _u(string.concat(p, "caseMayBorrow")),
                string.concat("case may borrow ", i)
            );
            assertEq(PortfolioMarginRatio.ratioBp(r), _u(string.concat(p, "ratioBp")), string.concat("ratioBp ", i));
            assertEq(PortfolioMarginRatio.cashT(r), _i(string.concat(p, "cashT")), string.concat("cashT ", i));
            assertEq(PortfolioMarginRatio.pcUpper(r), _u(string.concat(p, "pcUpper")), string.concat("pcUpper ", i));
        }
        assertGt(n, 0, "readings");
    }

    function test_buybackSafeMatchesTheFixture() public view {
        uint256 n;
        for (; vm.keyExistsJson(json, _at("buybackSafe", n)); ++n) {
            string memory p = string.concat(_at("buybackSafe", n), ".");
            bool safe = PortfolioMarginRatio.buybackSafe(
                _u(string.concat(p, "rBp")), _u(string.concat(p, "costBp")), uint8(_u(string.concat(p, "maxLeverage")))
            );
            assertEq(safe, vm.parseJsonBool(json, string.concat(p, "safe")), string.concat("buybackSafe ", vm.toString(n)));
        }
        assertGt(n, 0, "buybackSafe");
    }

    function test_spotSaleSafeMatchesTheFixture() public view {
        uint256 n;
        for (; vm.keyExistsJson(json, _at("spotSaleSafe", n)); ++n) {
            string memory p = string.concat(_at("spotSaleSafe", n), ".");
            bool safe = PortfolioMarginRatio.spotSaleSafe(
                _u(string.concat(p, "rBp")),
                _u(string.concat(p, "limitPx")),
                _u(string.concat(p, "feeBp")),
                uint64(_u(string.concat(p, "ltvX1e4"))),
                _u(string.concat(p, "pcUpper"))
            );
            assertEq(safe, vm.parseJsonBool(json, string.concat(p, "safe")), string.concat("spotSaleSafe ", vm.toString(n)));
        }
        assertGt(n, 0, "spotSaleSafe");
    }

    // ── the file ─────────────────────────────────────────────────────────────────────────────────────

    function _at(string memory list, uint256 i) internal pure returns (string memory) {
        return string.concat(".", list, "[", vm.toString(i), "]");
    }

    function _u(string memory p) internal view returns (uint256) {
        return vm.parseJsonUint(json, p);
    }

    function _i(string memory p) internal view returns (int256) {
        return vm.parseJsonInt(json, p);
    }

    function _reading(string memory p) internal view returns (PortfolioMarginRatio.Reading memory r) {
        r.supplyHype = uint64(_u(string.concat(p, "supplyHype")));
        r.borrowHype = uint64(_u(string.concat(p, "borrowHype")));
        r.borrowUsdc = uint64(_u(string.concat(p, "borrowUsdc")));
        r.supplyUsdc = uint64(_u(string.concat(p, "supplyUsdc")));
        r.accountValue = int64(_i(string.concat(p, "accountValue")));
        r.szi = int64(_i(string.concat(p, "szi")));
        r.mark = uint64(_u(string.concat(p, "mark")));
        r.oracle = uint64(_u(string.concat(p, "oracle")));
        r.spotPx = uint64(_u(string.concat(p, "spotPx")));
        r.ltvX1e4 = uint64(_u(string.concat(p, "ltvX1e4")));
        r.maxLeverage = uint8(_u(string.concat(p, "maxLeverage")));
        r.perpSzDecimals = uint8(_u(string.concat(p, "perpSzDecimals")));
    }
}
