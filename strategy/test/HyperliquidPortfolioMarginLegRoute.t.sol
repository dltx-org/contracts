// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {PortfolioMarginWorld} from "./fixtures/PortfolioMarginWorld.sol";
import {MockCoreWriter} from "./mocks/Mocks.sol";
import {PortfolioMarginCoreState, PortfolioMarginPrecompileStub} from "./mocks/PortfolioMarginMocks.sol";
import {IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {ControlStore, MemberState} from "../src/MemberState.sol";
import {HyperliquidPortfolioMarginLegRoute} from "../src/HyperliquidPortfolioMarginLegRoute.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {PortfolioMarginRatio} from "../src/lib/PortfolioMarginRatio.sol";

/*
 * The portfolio-margin leg's route: the execution key's orders on HYPE spot and the HYPE perp, each
 * checked on the account after it with every order in flight at its worst outcome; the switch to
 * portfolio margin and the fingerprint that proves it on; the owner's settings. The account's state is
 * set directly on the mock HyperCore; CoreWriter logs every order. HYPE at $40 unless a test moves it.
 */
/// The cheatcode that makes an account cold again.
interface VmCool {
    function cool(address target) external;
}

contract HyperliquidPortfolioMarginLegRouteTest is PortfolioMarginWorld {
    /// Half of HyperEVM's small block: every call's bar
    uint256 internal constant BAR = 1_500_000;

    address internal constant PORTFOLIO_MARGIN_STATE = 0x00000000000000000000000000000000c0eC0dE1;
    address internal constant RESERVE = 0x0000000000000000000000000000000000000812;
    uint64 internal constant USDC = 0;

    PortfolioMarginCoreState internal portfolioMargin;
    uint128 internal cloid;

    /// The account as the test books it: HYPE supplied and the short (whole HYPE), the USDC loan and the
    /// USDC supplied (8 decimals), the perp's account value (6 decimals).
    struct Book {
        uint64 hype;
        uint64 short_;
        uint64 loan8;
        uint64 cash8;
        int64 av;
    }

    function setUp() public override {
        super.setUp();
        vm.etch(PORTFOLIO_MARGIN_STATE, type(PortfolioMarginCoreState).runtimeCode);
        portfolioMargin = PortfolioMarginCoreState(PORTFOLIO_MARGIN_STATE);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            if (a != 0x80C) vm.etch(address(a), type(PortfolioMarginPrecompileStub).runtimeCode);
        }
        portfolioMargin.setReserve(HYPE, 0, 6_500, SPOT_PX);
        portfolioMargin.setReserve(USDC, 1e17, 0, 1);
        _run();
    }

    // ── the bootstrap and the fingerprint ────────────────────────────────────────────────────────────

    /// Before the leg has seen portfolio margin on, growth is refused but for the bootstrap's least
    /// short; that short sent while the perp account read no value, then a position read, is the
    /// fingerprint: growth goes, and the account no longer reads as standard.
    function test_growthBeforePortfolioMarginSeenIsRefusedExceptTheBootstrapShort() public {
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(true, true, 1_000, false);
        // a short above the least order
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(false, false, 100, false);
        // under $10
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.BelowMinimum.selector);
        _order(false, false, 25, false);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        _order(false, false, 26, false);
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 1);
        (uint32 asset, bool isBuy,, uint64 sz, bool reduceOnly, uint8 tif,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, PERP);
        assertFalse(isBuy);
        assertEq(sz, 26e6);
        assertFalse(reduceOnly);
        assertEq(tif, 3);
        assertEq(IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight().perpSteps, 26);
        assertTrue(_exited());
        // the short shows: the fingerprint
        core.setPosition(address(legP), uint16(PERP), -26);
        _settle();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        _order(true, true, 1_000, false);
        assertFalse(_exited());
    }

    /// A short sent while the perp account holds USDC would fill in the standard mode too: refused, and
    /// a position read later proves nothing.
    function test_aShortWithPerpSideUsdcIsNoFingerprint() public {
        core.setMargin(0, address(legP), 100e6, 0, 0);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(false, false, 26, false);
        core.setMargin(0, address(legP), 0, 0, 0);
        core.setPosition(address(legP), uint16(PERP), -26);
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(true, true, 1_000, false);
        assertTrue(_exited());
    }

    /// The bootstrap's tries are bounded in a run: a switch sent again, by anyone, gives none back; the
    /// owner's next run does.
    function test_theBootstrapsTriesAreBoundedInARun() public {
        for (uint256 i; i < 3; ++i) {
            _order(false, false, 26, false);
            _settle();
        }
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(false, false, 26, false);
        vm.prank(STRANGER);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.PortfolioMarginNotSeen.selector);
        _order(false, false, 26, false);
        // the next run the leg records (the control namespace's first field)
        bytes32 slot = ControlStore.SLOT;
        vm.store(address(legP), slot, bytes32(uint256(vm.load(address(legP), slot)) + 1));
        (uint64 runEpoch,,,,,,) = legP.control();
        assertEq(runEpoch, 3);
        _order(false, false, 26, false);
    }

    /// The bootstrap's short is held to the owner's short notional at the higher of the mark and the
    /// oracle, as growth is: 0.26 HYPE at $40 is $10.40, refused under a $10.39 notional, sent at $10.40.
    function test_theBootstrapShortIsWithinTheShortNotional() public {
        _setting(36, bytes32(uint256(10_390_000)));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(false, false, 26, false);
        _setting(36, bytes32(uint256(10_400_000)));
        _order(false, false, 26, false);
        assertEq(IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight().perpSteps, 26);
    }

    // ── the ratio and the domain ─────────────────────────────────────────────────────────────────────

    /// Two buys in flight, then HYPE 10 % lower: the third buy is judged with both at their old limits
    /// and refused; with nothing in flight the same buy passes.
    function test_inFlightWorstOutcomeBlocksGrowthAfterPriceMove() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_000, PX, SPOT_PX);
        _book(b);
        _order(true, true, 4_000, false);
        _order(true, true, 4_000, false);
        _price(360_000, 36_000_000);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.RatioCap.selector);
        _order(true, true, 4_000, false);
        _settle();
        _order(true, true, 4_000, false);
    }

    /// Just past the cap any growth is refused; under it, a small purchase goes.
    function test_growthPastTheRatioCapIsRefused() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 8_001, PX, SPOT_PX);
        _book(b);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.RatioCap.selector);
        _order(true, true, 100, false);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.RatioCap.selector);
        _order(false, false, 100, false);
        b.loan8 = _loanFor(b, 7_900, PX, SPOT_PX);
        _book(b);
        _order(true, true, 100, false);
    }

    /// A loan with the cash at or above zero is outside the form's domain: growth refused.
    function test_aLoanWithCashAtOrAboveZeroIsOutOfDomain() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 5_000e8, 0, 6_000e6));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(true, true, 100, false);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(false, false, 100, false);
    }

    /// Without a loan and with no outcome that borrows, the account is loan-free: admitted, a third
    /// token's state never read. A buy that may borrow is judged on its worst outcome: there a loan with
    /// the cash above zero, out of the domain.
    function test_aLoanFreeBuyIsAdmittedAThirdTokenNeverRead() public {
        _portfolioMarginOn();
        core.setBorrowLendRefused(address(legP), 268);
        _book(Book(100, 100, 0, 5_000e8, 0));
        _order(true, true, 1_000, false);
        _settle();
        _book(Book(100, 100, 0, 100e8, 1_000e6));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(true, true, 1_000, false);
    }

    /// A short past the owner's short notional is outside the domain.
    function test_aShortPastItsNotionalIsOutOfDomain() public {
        _portfolioMarginOn();
        _setting(36, bytes32(uint256(40_000e6)));
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_000, PX, SPOT_PX);
        _book(b);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(false, false, 100, false);
        _order(true, true, 100, false);
    }

    /// A loan the USDC reserve cannot lend is a capped state: growth refused.
    function test_aLoanPastTheReservesBalanceIsOutOfDomain() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_000, PX, SPOT_PX);
        _book(b);
        portfolioMargin.setReserve(USDC, 100e8, 0, 1);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(true, true, 1_000, false);
        portfolioMargin.setReserve(USDC, 1_000e8, 0, 1);
        _order(true, true, 1_000, false);
    }

    /// A short on little cash, loan-free now, would take a loan at its first adverse move at a ratio near
    /// 2: judged at the instant a loan begins, refused.
    function test_aNakedShortOnLittleCashIsRefused() public {
        _portfolioMarginOn();
        _book(Book(0, 0, 0, 100e8, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.RatioCap.selector);
        _order(false, false, 100, false);
    }

    /// The open's first rounds on cash: spot first, then its hedge, then spot again.
    function test_theOpensFirstRoundsPass() public {
        _portfolioMarginOn();
        _book(Book(0, 0, 0, 10_000e8, 0));
        _order(true, true, 8_000, false);
        _settle();
        _book(Book(80, 0, 0, 6_790e8, 0));
        _order(false, false, 8_000, false);
        _settle();
        _book(Book(80, 80, 0, 6_790e8, 0));
        _order(true, true, 8_000, false);
    }

    // ── the mismatch ─────────────────────────────────────────────────────────────────────────────────

    /// With no short, a first purchase passes within the allowance of one largest order.
    function test_aFirstBuyAtShortZeroPassesWithinTheAllowance() public {
        _portfolioMarginOn();
        _book(Book(0, 0, 0, 1_000e8, 0));
        _order(true, true, 500, false);
    }

    /// Growth that leaves the legs further apart than the bound is refused.
    function test_growthPastTheMismatchBoundIsRefused() public {
        _portfolioMarginOn();
        _book(Book(1_179, 1_000, 15_000e8, 0, 0));
        _order(true, true, 100, false);
        _settle();
        _book(Book(1_180, 1_000, 15_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.Mismatch.selector);
        _order(true, true, 100, false);
    }

    /// HYPE on spot is the account's long as much as the supplied: the purchase the bound admits with
    /// 1,179 HYPE supplied is refused with one more HYPE on spot.
    function test_theMismatchCountsTheHypeOnSpot() public {
        _portfolioMarginOn();
        _book(Book(1_179, 1_000, 15_000e8, 0, 0));
        core.setSpot(address(legP), HYPE, 1e8);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.Mismatch.selector);
        _order(true, true, 100, false);
        core.setSpot(address(legP), HYPE, 0);
        _order(true, true, 100, false);
    }

    /// At the bound's edge, buying back the smaller leg would part them further: refused; selling the
    /// larger passes.
    function test_atTheBoundsEdgeTheSmallerLegsBuybackIsRefused() public {
        _portfolioMarginOn();
        _book(Book(1_180, 1_000, 15_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.Mismatch.selector);
        _order(false, true, 100, true);
        _order(true, false, 100, false);
    }

    // ── the protective reductions ────────────────────────────────────────────────────────────────────

    /// A buyback at a cost of `c` (the reduce band and the fee, 500 + 5 bp) lowers the ratio `r` when
    /// `c <= (2 - r) m`, `m` 5 % at 10x: at r 0.99 it passes, at r 0.9901 it is refused.
    function test_aBuybackPassesItsRuleUpToItsEdge() public {
        _portfolioMarginOn();
        _setting(30, bytes32(uint256(500)));
        _setting(31, bytes32(uint256(500)));
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        uint64 over = _loanFor(b, 9_901, PX, SPOT_PX);
        b.loan8 = over;
        _book(b);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotProtective.selector);
        _order(false, true, 100, true);
        b.loan8 = over - 1;
        _book(b);
        _order(false, true, 100, true);
    }

    /// The index at $100, spot read at $70: a sale is never priced under the index's lower bound (the
    /// oracle less the conversion band, then the reduce band), loan-free or not.
    function test_aSpotSaleIsNeverPricedUnderTheIndex() public {
        _portfolioMarginOn();
        _price(1_000_000, 70_000_000);
        _book(Book(1_000, 1_000, 0, 1_000e8, 0));
        _order(true, false, 100, false);
        (,, uint64 px,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(px, HyperCore.boundedPx(99_500_000 * 100, 15, false, 6));
        _settle();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_000, 1_000_000, 70_000_000);
        _book(b);
        _order(true, false, 100, false);
        (,, px,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(px, HyperCore.boundedPx(99_500_000 * 100, 15, false, 6));
    }

    /// A spot sale lowers the ratio only when `p (1 - f) >= r LT Pc`: at r 1.25 it would raise it,
    /// refused; at r 1.15 it passes.
    function test_aSpotSaleThatWouldRaiseTheRatioIsRefused() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 12_500, PX, SPOT_PX);
        _book(b);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotProtective.selector);
        _order(true, false, 100, false);
        b.loan8 = _loanFor(b, 11_500, PX, SPOT_PX);
        _book(b);
        _order(true, false, 100, false);
    }

    /// A spot sale is never larger than the HYPE supplied: past it, HYPE would be borrowed.
    function test_aSpotSalePastTheHypeSuppliedIsRefused() public {
        _portfolioMarginOn();
        _book(Book(50, 50, 1_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.OrderTooLarge.selector);
        _order(true, false, 5_001, false);
    }

    /// The reserve unread: growth refused; a buyback passes, priced at its own compiled band (245 bp,
    /// with the fee 2.5 %) whatever the owner's wider reduce band, at the owner's band when narrower; a
    /// spot sale refused.
    function test_growthRefusedReductionAllowedWhenReservesUnread() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_000, PX, SPOT_PX);
        _book(b);
        portfolioMargin.setRefused(RESERVE, true);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(true, true, 100, false);
        _order(false, true, 100, true);
        (,, uint64 px,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(px, HyperCore.boundedPx(uint256(PX) * 1e4, 15, true, 4));
        _setting(30, bytes32(uint256(500)));
        _setting(31, bytes32(uint256(500)));
        _order(false, true, 100, true);
        (,, px,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(px, HyperCore.boundedPx(uint256(PX) * 1e4, 245, true, 4));
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(true, false, 100, false);
    }

    /// With the ratio unknown, the buybacks not yet confirmed are at most one largest order together.
    function test_blindBuybacksStopAtOneRoundUnconfirmed() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        portfolioMargin.setRefused(RESERVE, true);
        _order(false, true, MAX_ORDER_SZ, true);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.OrderTooLarge.selector);
        _order(false, true, 1, true);
        _settle();
        _order(false, true, 1, true);
    }

    /// A rally that carries the short's notional past the owner's short-notional setting leaves the
    /// domain: every reduction is then blind, so the key's buybacks stop at the mismatch rule once they
    /// have shrunk the short below the spot by more than the bound; only the owner's Stop and the
    /// unwind reduce after that.
    function test_aRallyPastMaxShortNtlWhileRunning() public {
        _portfolioMarginOn();
        _setting(36, bytes32(uint256(40_000e6)));
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        _price(PX + 10_000, SPOT_PX + 1_000_000);
        // no growth: out of the domain
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(false, false, 100, false);
        uint64 short_ = 1_000;
        uint256 rounds;
        for (; rounds < 20; ++rounds) {
            // one round: the largest order, then it is filled and the clock passes
            vm.prank(_key());
            try IHyperliquidPortfolioMarginLegRoute(address(legP)).order(false, true, uint64(MAX_ORDER_SZ) * 1e6, true, ++cloid) {}
            catch (bytes memory err) {
                assertEq(bytes4(err), HyperliquidPortfolioMarginLegState.Mismatch.selector, "refused by the mismatch rule");
                break;
            }
            short_ -= uint64(MAX_ORDER_SZ / 100);
            _book(Book(1_000, short_, 20_000e8, 0, 0));
            _settle();
        }
        assertGt(rounds, 0, "blind buybacks went");
        assertLt(rounds, 20, "then the key's buybacks stop");
        assertLt(short_, 1_000);
        // the owner's Stop: the unwind still reduces
        reg.setStopped(GROUP, true);
        legP.stopStopped();
        vm.roll(block.number + 3);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        IHyperliquidPortfolioMarginLegUnwind(address(legP)).unwindStep();
        assertGt(MockCoreWriter(CORE_WRITER).count(), n, "the unwind sent a reduction");
    }

    /// With the ratio unknown but the position and HYPE's supply read, the mismatch rule still holds:
    /// at the bound's edge a buyback of the smaller leg is refused; with HYPE's read missing it is waived.
    function test_aBlindBuybackKeepsTheMismatchRule() public {
        _portfolioMarginOn();
        _book(Book(1_180, 1_000, 15_000e8, 0, 0));
        portfolioMargin.setRefused(RESERVE, true);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.Mismatch.selector);
        _order(false, true, 100, true);
        core.setBorrowLendRefused(address(legP), HYPE);
        _order(false, true, 100, true);
    }

    /// An outcome that can't be represented refuses the reduction, never reads as nothing.
    function test_anUnrepresentableOutcomeRefusesAReduction() public {
        _portfolioMarginOn();
        core.setBorrowLend(address(legP), HYPE, 0, type(uint64).max);
        core.setPosition(address(legP), uint16(PERP), -9e18);
        core.setBorrowLend(address(legP), USDC, 20_000e8, 0);
        _order(false, true, 100, true);
        _settle();
        // a spot purchase of 1 HYPE at $40 in flight: filled, HYPE's supply leaves its field
        bytes32 base = bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 5);
        vm.store(address(legP), base, bytes32(uint256(100) | uint256(SPOT_PX) << 128));
        vm.store(address(legP), bytes32(uint256(base) + 1), bytes32(uint256(core.l1Block()) << 128));
        assertEq(IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight().spotSteps, 100);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotProtective.selector);
        _order(false, true, 100, true);
    }

    /// The position unread: the buyback still goes, reduce-only.
    function test_aBuybackGoesWithThePositionUnread() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        portfolioMargin.setRefused(address(0x800), true);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _order(false, false, 100, false);
        _order(false, true, 100, true);
    }

    // ── sizes, the minimum, the budget, the sides ────────────────────────────────────────────────────

    function test_anOrderOverTheLargestIsRefused() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.OrderTooLarge.selector);
        _order(true, true, MAX_ORDER_SZ + 1, false);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.OrderTooLarge.selector);
        _order(false, false, MAX_ORDER_SZ + 1, false);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.OrderTooLarge.selector);
        _order(false, true, MAX_ORDER_SZ + 1, true);
        _order(false, true, MAX_ORDER_SZ, true);
    }

    function test_anOrderUnderTenDollarsIsRefused() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.BelowMinimum.selector);
        _order(true, true, 24, false);
        _order(true, true, 25, false);
    }

    /// The daily growth budget, one short notional cap a day over spot and short growth together.
    function test_theDailyGrowthBudgetIsSpent() public {
        _portfolioMarginOn();
        _setting(36, bytes32(uint256(12_000e6)));
        _book(Book(100, 100, 0, 20_000e8, 0));
        _order(true, true, 8_000, false);
        _settle();
        _book(Book(180, 100, 0, 20_000e8, 0));
        _order(false, false, 8_000, false);
        _settle();
        _book(Book(180, 180, 0, 20_000e8, 0));
        _order(true, true, 8_000, false);
        _settle();
        _book(Book(260, 180, 0, 20_000e8, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.GrowthBudget.selector);
        _order(false, false, 8_000, false);
        vm.warp(block.timestamp + 12 hours);
        _order(false, false, 8_000, false);
    }

    /// A perp buy that is not reduce-only, a perp sale that is, and a reduce-only spot order are no
    /// order of this leg.
    function test_ordersOfNoSideOfTheLegAreRefused() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotGrowth.selector);
        _order(false, true, 100, false);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotGrowth.selector);
        _order(false, false, 100, true);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.NotGrowth.selector);
        _order(true, true, 100, true);
    }

    /// Growth waits out a gap between the mark and the oracle.
    function test_growthWaitsOutAMarkOracleGap() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        core.setMark(PERP, 401_000);
        vm.expectRevert(HyperliquidPortfolioMarginLegRoute.BandGap.selector);
        _order(true, true, 100, false);
        _order(false, true, 100, true);
    }

    /// The key only.
    function test_onlyTheExecutionKeyOrders() public {
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).order(false, false, 26e6, false, 1);
    }

    /// Every order joins what is in flight at its worst limit.
    function test_ordersJoinWhatIsInFlight() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        _order(true, true, 100, false);
        _order(false, false, 100, false);
        _order(false, true, 100, true);
        _order(true, false, 100, false);
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory f = IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight();
        assertEq(f.spotSteps, 100);
        assertEq(f.perpSteps, 100);
        assertEq(f.cutSpot, 100);
        assertEq(f.cutPerp, 100);
        (,, uint64 px,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(f.cutSpotPx, px / 100);
        assertGt(f.spotPx, SPOT_PX);
        assertLt(f.perpPx, PX);
        assertGt(f.cutPerpPx, PX);
        _settle();
        f = IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight();
        assertEq(f.spotSteps + f.perpSteps + f.cutSpot + f.cutPerp + f.cutSpotPx + f.cutPerpPx, 0);
    }

    // ── the switch ───────────────────────────────────────────────────────────────────────────────────

    /// Anyone sends the switch while the leg runs; it leaves the account read as standard; paced; after
    /// a stop, refused.
    function test_enablePortfolioMarginIsAnyonesWhileRunningOnly() public {
        vm.prank(STRANGER);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        assertEq(core.abstraction(address(legP)), 3);
        assertTrue(_exited());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.TooEarly.selector);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        vm.roll(block.number + 20);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _ownerStopSigned(address(legP), Domains.HYPEREVM);
        vm.roll(block.number + 20);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    function test_settingsWidenOnlyWithinTheirCeilings() public {
        vm.prank(OWNER);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.BadParams.selector);
        LegOwner(address(legP)).setSetting(35, bytes32(uint256(9_000)));
        _setting(35, bytes32(uint256(8_500)));
        assertEq(legP.limits().maxRatioBp, 8_500);
        vm.prank(OWNER);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.BadParams.selector);
        LegOwner(address(legP)).setSetting(36, bytes32(uint256(NTL_CEIL) + 1));
        _setting(36, bytes32(uint256(NTL_CEIL)));
        assertEq(legP.limits().maxShortNtl, NTL_CEIL);
        vm.prank(OWNER);
        vm.expectRevert(HyperliquidPortfolioMarginLegState.BadParams.selector);
        LegOwner(address(legP)).setSetting(31, bytes32(uint256(100)));
        _setting(37, bytes32(uint256(500)));
        assertEq(legP.limits().maxMismatchBp, 500);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.Unsupported.selector);
        LegOwner(address(legP)).setSetting(38, bytes32(uint256(1)));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).applySetting(35, bytes32(uint256(7_000)));
    }

    // ── gas ──────────────────────────────────────────────────────────────────────────────────────────

    /// Growth with all four halves in flight (32 outcomes, each in the form), every read answered at its
    /// whole cap, from cold: under the bar.
    function test_growthFitsTheBarWithEveryReadAtItsCap() public {
        _portfolioMarginOn();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 6_000, PX, SPOT_PX);
        _book(b);
        _order(true, true, 100, false);
        _order(false, false, 100, false);
        _order(true, false, 100, false);
        _order(false, true, 100, true);
        portfolioMargin.setAtCap(true);
        uint256 used = _coldGas(abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, true, 100e6, false, 99)), true);
        assertLe(used, BAR);
    }

    /// Loan-free growth with all four halves in flight (each outcome's form at a loan's start evaluated),
    /// every read at its cap, from cold: under the bar.
    function test_loanFreeGrowthFitsTheBarWithEveryReadAtItsCap() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 0, 1_000_000e8, 0));
        _order(true, true, 100, false);
        _order(false, false, 100, false);
        _order(true, false, 100, false);
        _order(false, true, 100, true);
        portfolioMargin.setAtCap(true);
        uint256 used = _coldGas(abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, true, 100e6, false, 99)), true);
        assertLe(used, BAR);
    }

    /// Every read refused, from cold: a buyback goes under the bar, growth is refused under it.
    function test_ordersFitTheBarWithEveryReadRefused() public {
        _portfolioMarginOn();
        _book(Book(1_000, 1_000, 20_000e8, 0, 0));
        _order(true, true, 100, false);
        _order(false, true, 100, true);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            if (a != 0x806 && a != 0x807 && a != 0x80C) portfolioMargin.setRefused(address(a), true);
        }
        assertLe(_coldGas(abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (false, true, 100e6, true, 98)), true), BAR);
        assertLe(_coldGas(abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, true, 100e6, false, 97)), false), BAR);
    }

    /// The key's call `data` as one transaction from cold: every account it touches cooled first. Its
    /// gas with the intrinsic cost; `ok` whether it must succeed.
    function _coldGas(bytes memory data, bool ok) internal returns (uint256) {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        vm.prank(_key());
        (bool went,) = address(legP).call(data);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);
        assertEq(went, ok);
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account != address(vm) && acc[i].account != address(this)) {
                VmCool(address(vm)).cool(acc[i].account);
            }
        }
        vm.prank(_key());
        (went,) = address(legP).call{gas: 5_000_000}(data);
        assertEq(went, ok);
        uint256 intrinsic = 21_000;
        for (uint256 i; i < data.length; ++i) {
            intrinsic += data[i] == 0 ? 4 : 16;
        }
        uint256 used = vm.lastCallGas().gasTotalUsed + intrinsic;
        emit log_named_uint("gas", used);
        return used;
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The key's order of `steps` hundredths of HYPE.
    function _order(bool spot, bool isBuy, uint64 steps, bool reduceOnly) internal {
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegRoute(address(legP)).order(spot, isBuy, steps * 1e6, reduceOnly, ++cloid);
    }

    /// The owner's setting.
    function _setting(uint8 key, bytes32 value) internal {
        vm.prank(OWNER);
        LegOwner(address(legP)).setSetting(key, value);
    }

    /// The bootstrap's short sent and shown, read by the next order, the flight settled: the leg has seen
    /// portfolio margin on.
    function _portfolioMarginOn() internal {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false);
        core.setPosition(address(legP), uint16(PERP), -26);
        // the next order reads the fingerprint: a buyback of one step
        _order(false, true, 1, true);
        _settle();
    }

    /// HyperCore's clock past what is in flight.
    function _settle() internal {
        core.setL1Block(core.l1Block() + 260);
    }

    /// The perp's mark and oracle, and the spot price.
    function _price(uint64 perpPx, uint64 spotPx) internal {
        core.setMark(PERP, perpPx);
        core.setOracle(PERP, perpPx, 2);
        core.setSpotPx(PAIR, spotPx);
    }

    function _book(Book memory b) internal {
        core.setBorrowLend(address(legP), HYPE, 0, b.hype * 1e8);
        core.setPosition(address(legP), uint16(PERP), -int64(b.short_ * 100));
        core.setBorrowLend(address(legP), USDC, b.loan8, b.cash8);
        core.setMargin(0, address(legP), b.av, 0, 0);
    }

    /// The least USDC loan (8 decimals) at which the account's ratio reaches `bp`, read as the leg reads
    /// it with nothing in flight.
    function _loanFor(Book memory b, uint256 bp, uint64 perpPx, uint64 spotPx) internal pure returns (uint64) {
        PortfolioMarginRatio.Reading memory r;
        r.supplyHype = b.hype * 1e8;
        r.supplyUsdc = b.cash8;
        r.accountValue = b.av;
        r.szi = -int64(b.short_ * 100);
        (r.mark, r.oracle, r.spotPx) = (perpPx, perpPx, spotPx);
        (r.ltvX1e4, r.maxLeverage, r.perpSzDecimals) = (6_500, 10, 2);
        uint64 lo = 1;
        uint64 hi = 1e16;
        while (lo < hi) {
            uint64 mid = lo + (hi - lo) / 2;
            r.borrowUsdc = mid;
            if (PortfolioMarginRatio.ratioBp(r) >= bp) hi = mid;
            else lo = mid + 1;
        }
        return lo;
    }

    /// `exited`, the namespace's last full slot's first byte.
    function _exited() internal view returns (bool) {
        return uint256(vm.load(address(legP), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 10))) & 0xff == 1;
    }
}
