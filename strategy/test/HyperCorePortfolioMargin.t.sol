// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {CoreState, MockCoreWriter, PrecompileStub} from "./mocks/Mocks.sol";
import {RefusingPrecompileStub, AtCapPrecompileStub} from "./fixtures/GasBar.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {HyperCorePortfolioMargin} from "../src/lib/HyperCorePortfolioMargin.sol";
import {MemberTypes, Settings, HyperliquidPortfolioMarginSection, HyperliquidPortfolioMarginLegParams} from "../src/Types.sol";

/// A library call made from a contract, as the leg makes it.
contract PortfolioMarginCaller {
    function spotPx(uint32 pair) external view returns (bool, uint64) {
        return HyperCorePortfolioMargin.trySpotPx(pair);
    }

    function borrowLend(address user, uint64 token) external view returns (bool, uint64, uint64) {
        return HyperCorePortfolioMargin.tryBorrowLend(user, token);
    }

    function reserve(uint64 token) external view returns (bool, uint64, uint64) {
        return HyperCorePortfolioMargin.tryReserve(token);
    }

    function setAbstraction(uint8 mode) external {
        HyperCorePortfolioMargin.setAbstraction(mode);
    }
}

/// A precompile answering the probe's raw USDC loan words.
contract RawAnswer {
    fallback(bytes calldata) external returns (bytes memory) {
        return abi.encode(uint256(635025798477), uint256(635025806152), uint256(0), uint256(0));
    }
}

/// A precompile answering fewer words than the layout has.
contract ShortAnswer {
    fallback(bytes calldata) external returns (bytes memory) {
        return abi.encode(uint256(1), uint256(2));
    }
}

contract EmptyAnswer {
    fallback(bytes calldata) external returns (bytes memory) {
        return "";
    }
}

contract HyperCorePortfolioMarginTest is Test {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    address internal constant USER = address(0xA11CE);
    uint64 internal constant USDC = 0;
    uint64 internal constant HYPE = 150;

    CoreState internal core;
    PortfolioMarginCaller internal c;

    function setUp() public {
        vm.etch(HyperCore.CORE_WRITER, type(MockCoreWriter).runtimeCode);
        vm.etch(STATE, type(CoreState).runtimeCode);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            vm.etch(address(a), type(PrecompileStub).runtimeCode);
        }
        core = CoreState(STATE);
        c = new PortfolioMarginCaller();
    }

    function test_theTypesCarryTheirValues() public pure {
        assertEq(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 6);
        assertEq(Settings.PORTFOLIO_MARGIN_ORDER_BOUND, 30);
        assertEq(Settings.PORTFOLIO_MARGIN_REDUCE_BOUND, 31);
        assertEq(Settings.PORTFOLIO_MARGIN_GROW_BOUND, 32);
        assertEq(Settings.PORTFOLIO_MARGIN_FAST_FEE_CAP, 33);
        assertEq(Settings.PORTFOLIO_MARGIN_FEE_BUDGET, 34);
        assertEq(Settings.PORTFOLIO_MARGIN_MAX_RATIO, 35);
        assertEq(Settings.PORTFOLIO_MARGIN_MAX_SHORT_NTL, 36);
        assertEq(Settings.PORTFOLIO_MARGIN_MAX_MISMATCH, 37);
        assertEq(HyperCorePortfolioMargin.PORTFOLIO_MARGIN, 3);
        assertEq(HyperCorePortfolioMargin.STANDARD, 1);
        HyperliquidPortfolioMarginLegParams memory p;
        assertEq(abi.encode(p).length, 8 * 32);
        HyperliquidPortfolioMarginSection memory s;
        assertEq(abi.encode(s).length, 8 * 32);
    }

    function test_borrowLendReadsTheProbesUsdcLoan() public {
        vm.etch(HyperCorePortfolioMargin.PX_BORROW_LEND_USER, type(RawAnswer).runtimeCode);
        (bool ok, uint64 borrow, uint64 supply) = c.borrowLend(USER, USDC);
        assertTrue(ok);
        assertEq(borrow, 635025806152);
        assertEq(supply, 0);
    }

    function test_borrowLendReadsHypeSupplyFromTheMock() public {
        core.setBorrowLend(USER, HYPE, 0, 24182111409);
        (bool ok, uint64 borrow, uint64 supply) = c.borrowLend(USER, HYPE);
        assertTrue(ok);
        assertEq(borrow, 0);
        assertEq(supply, 24182111409);
    }

    function test_borrowLendOfARefusedTokenIsNotOkAndNeverReverts() public {
        core.setBorrowLendRefused(USER, 7);
        (bool ok, uint64 borrow, uint64 supply) = c.borrowLend(USER, 7);
        assertFalse(ok);
        assertEq(borrow, 0);
        assertEq(supply, 0);
    }

    function test_reserveReadsTheLtvAndTheOracle() public {
        core.setReserve(HYPE, 6500, 61990000);
        core.setReserve(USDC, 0, 1);
        (bool ok, uint64 ltv, uint64 px) = c.reserve(HYPE);
        assertTrue(ok);
        assertEq(ltv, 6500);
        assertEq(px, 61990000);
        (ok, ltv, px) = c.reserve(USDC);
        assertTrue(ok);
        assertEq(px, 1);
    }

    function test_spotPxReadsThePair() public {
        core.setSpotPx(107, 61991000);
        (bool ok, uint64 px) = c.spotPx(107);
        assertTrue(ok);
        assertEq(px, 61991000);
    }

    function test_everyReaderUnderARefusingPrecompileIsNotOk() public {
        core.setBorrowLend(USER, HYPE, 1, 2);
        core.setReserve(HYPE, 6500, 61990000);
        core.setSpotPx(107, 61991000);
        bytes memory stub = type(RefusingPrecompileStub).runtimeCode;
        vm.etch(HyperCorePortfolioMargin.PX_SPOT_PX, stub);
        vm.etch(HyperCorePortfolioMargin.PX_BORROW_LEND_USER, stub);
        vm.etch(HyperCorePortfolioMargin.PX_BORROW_LEND_RESERVE, stub);
        (bool ok, uint64 a) = c.spotPx(107);
        assertFalse(ok);
        assertEq(a, 0);
        uint64 b;
        (ok, a, b) = c.borrowLend(USER, HYPE);
        assertFalse(ok);
        assertEq(a + b, 0);
        (ok, a, b) = c.reserve(HYPE);
        assertFalse(ok);
        assertEq(a + b, 0);
    }

    function test_aShortAnswerIsNotOk() public {
        vm.etch(HyperCorePortfolioMargin.PX_BORROW_LEND_USER, type(ShortAnswer).runtimeCode);
        vm.etch(HyperCorePortfolioMargin.PX_BORROW_LEND_RESERVE, type(ShortAnswer).runtimeCode);
        vm.etch(HyperCorePortfolioMargin.PX_SPOT_PX, type(EmptyAnswer).runtimeCode);
        (bool ok,,) = c.borrowLend(USER, HYPE);
        assertFalse(ok);
        (ok,,) = c.reserve(HYPE);
        assertFalse(ok);
        (ok,) = c.spotPx(107);
        assertFalse(ok);
    }

    function test_setAbstractionIsRecordedForTheCaller() public {
        assertEq(core.abstraction(address(c)), 0);
        c.setAbstraction(HyperCorePortfolioMargin.PORTFOLIO_MARGIN);
        assertEq(core.abstraction(address(c)), 3);
        assertEq(MockCoreWriter(HyperCore.CORE_WRITER).count(), 1);
        c.setAbstraction(HyperCorePortfolioMargin.STANDARD);
        assertEq(core.abstraction(address(c)), 1);
    }

    function test_atCapStubStillAnswers() public {
        core.setSpotPx(107, 5);
        vm.etch(HyperCorePortfolioMargin.PX_SPOT_PX, type(AtCapPrecompileStub).runtimeCode);
        (bool ok, uint64 px) = c.spotPx(107);
        assertTrue(ok);
        assertEq(px, 5);
    }
}
