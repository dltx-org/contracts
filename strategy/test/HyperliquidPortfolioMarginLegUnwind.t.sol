// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {PortfolioMarginUnwindWorld} from "./fixtures/PortfolioMarginUnwindWorld.sol";
import {MockCoreWriter} from "./mocks/Mocks.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {HyperliquidPortfolioMarginLegUnwind} from "../src/HyperliquidPortfolioMarginLegUnwind.sol";
import {Assets, Holding, Profiles} from "../src/Types.sol";

/*
 * The portfolio-margin leg's unwind module: the permissionless unwind (one action a step, the larger leg
 * first, never a growth order, then the cash out, the switch back and home), the switch back to the
 * standard mode, the holdings the hub values, the status, the report. The account's state is set
 * directly on the mock HyperCore; CoreWriter logs every action, and the test plays each order's fill.
 */
/// forge-config: default.evm_version = "cancun"
contract HyperliquidPortfolioMarginLegUnwindTest is PortfolioMarginUnwindWorld {
    // ── the unwind's gate and its one action a step ──────────────────────────────────────────────────

    function test_unwindRefusedWhileRunning() public {
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().unwindStep();
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().sendHome();
    }

    /// A fixed-seed search of 200 accounts, each fill of each order zero, partial or full: every step
    /// sends at most one order, a reduction (a spot sale, or a reduce-only buyback), of the larger leg,
    /// at most one largest order; the short goes to zero, and the spot down to what no sale can take.
    /// The 200 cases in four tests, each within a test's gas.
    function test_unwindPicksTheLargerLegToFlat0() public {
        _search(0, 50);
    }

    function test_unwindPicksTheLargerLegToFlat1() public {
        _search(50, 100);
    }

    function test_unwindPicksTheLargerLegToFlat2() public {
        _search(100, 150);
    }

    function test_unwindPicksTheLargerLegToFlat3() public {
        _search(150, 200);
    }

    /// Cases `from` to `to` (excluded) of the search, each its own seed.
    function _search(uint256 from, uint256 to) internal {
        _portfolioMarginOn();
        _stopped();
        for (uint256 c = from; c < to; ++c) {
            uint256 snap = vm.snapshotState();
            uint256 seed = uint256(keccak256(abi.encode(uint256(0x5eed), c)));
            Sim memory m;
            m.hype8 = uint64(seed % 40_000) * 1e6 + uint64((seed >> 20) % 1e6); // up to 400 HYPE, a dust
            m.short_ = uint64((seed >> 40) % 40_000);
            if ((seed >> 60) % 7 == 0) m.short_ = 0;
            if ((seed >> 64) % 7 == 0) m.hype8 = uint64((seed >> 68) % 3e6);
            // a loan up to 40 % of the spot's value
            m.net8 = -int256(uint256(m.hype8) * 40 * ((seed >> 80) % 40) / 100);
            _play(m);
            uint256 steps;
            while (true) {
                (bool any, bool sell, uint64 n) = _expected(m);
                uint256 before = MockCoreWriter(CORE_WRITER).count();
                _step();
                if (!any) {
                    // nothing left to reduce: no order, at most the cash out once the loan is repaid
                    if (MockCoreWriter(CORE_WRITER).count() != before) {
                        assertEq(m.short_, 0, "the cash out or the switch back only when flat");
                        bytes memory d = MockCoreWriter(CORE_WRITER).action(before).data;
                        if (uint24(bytes3(_slice(d, 1, 3))) == 16) assertLe(m.net8, 1e8, "the switch after the cash");
                        else _assertSendHome(before, uint64(uint256(m.net8)) / 100 * 100);
                    }
                    break;
                }
                assertEq(MockCoreWriter(CORE_WRITER).count(), before + 1, "one action a step");
                (uint32 asset, bool isBuy,, uint64 sz, bool ro,,) = MockCoreWriter(CORE_WRITER).lastOrder();
                if (sell) {
                    assertEq(asset, 10_000 + PAIR, "the spot pair");
                    assertFalse(isBuy, "a sale, never a purchase");
                    assertFalse(ro);
                    assertEq(sz, n * 1e6);
                } else {
                    assertEq(asset, PERP, "the perp");
                    assertTrue(isBuy && ro, "a reduce-only buyback, never a short sale");
                    assertEq(sz, n * 1e6);
                }
                assertLe(n, MAX_ORDER_SZ, "at most one largest order");
                // the fill: none, part or whole
                uint256 r = uint256(keccak256(abi.encode(seed, steps)));
                uint64 k = r % 3 == 0 ? 0 : r % 3 == 1 && n > 1 ? uint64(1 + (r >> 8) % (n - 1)) : n;
                if (sell) {
                    m.hype8 -= k * 1e6;
                    m.net8 += int256(uint256(k)) * 40e6;
                } else {
                    m.short_ -= k;
                    m.net8 -= int256(uint256(k)) * 40e6;
                }
                _play(m);
                _settle();
                vm.roll(block.number + 1);
                assertLt(++steps, 400, "the unwind ends");
            }
            assertEq(m.short_, 0, "the short closed");
            (,, bool meets) = _saleOf(m.hype8);
            assertFalse(meets, "the spot down to what no sale can take");
            vm.revertToState(snap);
        }
    }

    /// The short's last buyback is whole and reduce-only, under Hyperliquid's $10 (12 hundredths, $4.80).
    function test_lastBuybackIsWhole() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(5e6, 12, 1_000e8));
        _step();
        (uint32 asset, bool isBuy,, uint64 sz, bool ro,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, PERP);
        assertTrue(isBuy && ro);
        assertEq(sz, 12e6, "the whole short, under the minimum");
    }

    /// What is in flight is counted out: a short of 100 HYPE is bought back 80 then 20, then nothing until
    /// HyperCore's clock runs past them.
    function test_aStepCountsWhatIsInFlight() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(0, 10_000, 5_000e8));
        _step();
        (,,, uint64 sz,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(sz, 8_000e6);
        _step();
        (,,, sz,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(sz, 2_000e6);
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before, "both in flight: nothing more");
        _settle();
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before + 1, "past the window, the short read again");
    }

    /// Never a growth order: with HYPE borrowed nothing is sold (a sale would deepen it), only the short
    /// bought back; with no short left, nothing at all.
    function test_neverAGrowthOrderUnderAHypeLoan() public {
        _portfolioMarginOn();
        _stopped();
        core.setBorrowLend(address(legP), HYPE, 50e8, 0);
        core.setPosition(address(legP), uint16(PERP), -1_000);
        core.setBorrowLend(address(legP), USDC, 0, 1_000e8);
        _step();
        (uint32 asset, bool isBuy,,, bool ro,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, PERP);
        assertTrue(isBuy && ro);
        core.setPosition(address(legP), uint16(PERP), 0);
        _settle();
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before, "no purchase, no sale, no withdrawal");
    }

    /// The band: the owner's reduce band at the first order, widened by itself every six hours from it, to
    /// at most 10 %.
    function test_theBandWidensFromTheFirstOrder() public {
        _portfolioMarginOn();
        _stopped();
        vm.warp(block.timestamp + 2 days); // nobody drove it: no widening
        _play(Sim(0, 30_000, 5_000e8));
        assertEq(_bandOfNextStep(), BAND);
        _settle();
        vm.warp(block.timestamp + 6 hours);
        assertEq(_bandOfNextStep(), 2 * BAND);
        _settle();
        vm.warp(block.timestamp + 30 days);
        assertEq(_bandOfNextStep(), 1_000);
    }

    /// A perp that can't be priced is not bought back; the spot is still sold. A refused perp account
    /// summary stops no reduction.
    function test_unwindReducesWhatItCanPrice() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(100e8, 10_000, 0));
        portfolioMargin.setRefused(address(0x80F), true);
        portfolioMargin.setRefused(address(0x806), true);
        _step();
        (uint32 asset, bool isBuy,,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, 10_000 + PAIR, "the short unpriced: the spot sold");
        assertFalse(isBuy);
        portfolioMargin.setRefused(address(0x806), false);
        _settle();
        _step();
        (asset, isBuy,,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, PERP, "the summary refused: the larger short still bought back");
        assertTrue(isBuy);
    }

    // ── the end: cash out and home ───────────────────────────────────────────────────────────────────

    /// In portfolio margin to the end: the last sale, then the USDC supplied to HyperEVM, recorded as the
    /// key's withdrawal is; the USDC's borrow-lend read still answering (state with zeros) once it left;
    /// the USDC home; settled, `Unwound`. Then the switch back.
    function test_unwindToFlatInPortfolioMargin() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(30e8, 0, 0));
        _step();
        (uint32 asset,,, uint64 sz,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, 10_000 + PAIR);
        assertEq(sz, 2_999e6, "the HYPE above the reserve, in whole steps");
        _play(Sim(RESERVE, 0, 1_198e8));
        _settle();
        vm.recordLogs();
        _step();
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 1_198e8);
        assertTrue(_logged(HyperliquidPortfolioMarginLegState.WithdrawalSent.selector), "recorded as a withdrawal");
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory f = IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight();
        assertGt(f.debit, 1_198e6, "its debit, the fee's allowance with it, held in flight");
        assertFalse(_u().status().settled);
        // it landed: the cash left, the read answers zeros
        core.setBorrowLendEmpty(address(legP), USDC);
        _usdcP().mint(address(legP), 1_198e6);
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        _step();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_has(logs, HyperliquidPortfolioMarginLegState.WithdrawalLanded.selector));
        assertTrue(_has(logs, HyperliquidPortfolioMarginLegUnwind.StandardSent.selector), "the switch back, the step's one action");
        assertFalse(_has(logs, MemberState.Unwound.selector), "not settled in portfolio margin");
        assertEq(core.abstraction(address(legP)), 1);
        assertEq(_usdcP().balanceOf(address(legP)), 1_198e6, "home waits for a step with no action");
        // the switch applied: the HYPE on spot, the reserve empty; settled only past the switch's window
        _switchApplied(RESERVE);
        _step();
        assertTrue(_u().status().unwinding, "the switch's window not yet past");
        _settle();
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector), "settled at the step home, back in the standard mode");
        assertEq(_usdcP().balanceOf(address(legP)), 0, "home");
        LegStatus memory st = _u().status();
        assertTrue(st.settled);
        assertFalse(st.unwinding);
        assertTrue(st.quarantined == false, "no HYPE above the reserve");
        assertTrue(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "the local exit reachable");
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().exitStandard();
    }

    /// A stop after the switch to portfolio margin was sent but before its fingerprint: the leg still
    /// reads as standard while the account is in portfolio margin (its cash supplied, spot reading 0). The
    /// unwind closes the bootstrap's short, sends the cash it finds supplied (the two places
    /// together), and only then the switch back.
    function test_aStopBeforeTheFingerprintSendsTheCashThenSwitches() public {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false); // the bootstrap's short, its fill not yet read
        core.setPosition(address(legP), uint16(PERP), -26);
        core.setBorrowLend(address(legP), USDC, 0, 500e8);
        core.setBorrowLend(address(legP), HYPE, 0, 0);
        _stopped();
        assertTrue(_exited(), "read as standard");
        _settle();
        _step();
        (uint32 asset, bool isBuy,, uint64 sz, bool ro,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertTrue(asset == PERP && isBuy && ro && sz == 26e6, "the short closed whole");
        core.setPosition(address(legP), uint16(PERP), 0);
        _settle();
        assertFalse(_u().status().settled, "a switch due: not settled");
        _step();
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 500e8);
        assertEq(core.abstraction(address(legP)), 3, "no switch while the cash is supplied");
        // it landed: the reserve empty, the USDC on HyperEVM
        core.setBorrowLendEmpty(address(legP), USDC);
        _usdcP().mint(address(legP), 500e6);
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        _step();
        assertTrue(_logged(HyperliquidPortfolioMarginLegUnwind.StandardSent.selector), "then the switch back");
        assertEq(core.abstraction(address(legP)), 1);
    }

    /// A switch back HyperCore drops leaves the HYPE supplied: past its window the switch is due again,
    /// by `exitStandard` and by the unwind, paced; the leg is unsettled meanwhile, and settles once the
    /// switch applies.
    function test_aDroppedSwitchBackIsSentAgain() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(20e6, 0, 0)); // a HYPE dust no sale takes
        _settle();
        _step();
        assertEq(_lastActionId(), 16, "the switch back");
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        vm.roll(block.number + 20);
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before, "within its window: not again");
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().exitStandard();
        assertFalse(_u().status().settled, "within its window");
        // dropped: past the window the reserve still shows the HYPE supplied
        _settle();
        assertFalse(_u().status().settled, "HYPE supplied after a switch back");
        vm.recordLogs();
        _u().exitStandard();
        assertTrue(_logged(HyperliquidPortfolioMarginLegUnwind.StandardSent.selector), "sent again by anyone");
        _settle();
        vm.expectRevert(HyperliquidPortfolioMarginLegState.TooEarly.selector);
        _u().exitStandard();
        vm.roll(block.number + 20);
        _step();
        assertEq(_lastActionId(), 16, "and by the unwind");
        // it applied
        _switchApplied(20e6);
        _settle();
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector));
        LegStatus memory st = _u().status();
        assertTrue(st.settled && st.quarantined, "the dust quarantined on spot");
    }

    /// A switch back HyperCore dropped is not taken as applied: past its window, with the HYPE still
    /// supplied, the local exit is not ready, and the holdings never count a failed borrow-lend read as
    /// nothing (they revert); once the balances read on spot, it is ready.
    function test_aDroppedSwitchBackIsNoExitReady() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(20e6, 0, 0)); // a HYPE dust no sale takes
        _settle();
        _step();
        assertEq(_lastActionId(), 16, "the switch back");
        _settle();
        vm.roll(block.number + 3);
        assertFalse(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "the HYPE still supplied");
        portfolioMargin.setRefused(address(0x811), true);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x811)));
        _u().holdings();
        assertFalse(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "the reserve unread");
        portfolioMargin.setRefused(address(0x811), false);
        _switchApplied(20e6);
        assertTrue(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "the balances on spot");
    }

    /// Once a switch back was sent, a borrow-lend read that fails shows nothing: the leg is not settled on
    /// it (the account may still be in portfolio margin), and settles once both reads answer.
    function test_aFailedReadAfterTheSwitchIsNotSettled() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(RESERVE, 0, 0));
        _settle();
        _step();
        assertEq(_lastActionId(), 16, "the switch back");
        _switchApplied(RESERVE);
        _settle();
        portfolioMargin.setRefused(address(0x811), true);
        assertFalse(_u().status().settled, "a read failing: not settled");
        vm.recordLogs();
        _step();
        assertFalse(_logged(MemberState.Unwound.selector));
        portfolioMargin.setRefused(address(0x811), false);
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector), "both reads answer nothing supplied");
    }

    /// A switch to portfolio margin HyperCore refused (an account under its minimum): the account never
    /// held borrow-lend state, so its reads fail throughout, before and after the switch back. The owner's
    /// Stop at the hub: the leg sends its switch back, settles once its window is past, ends its unwind,
    /// and its report settles the hub, whose unwind and run end.
    function test_aRefusedSwitchToPortfolioMarginStillSettles() public {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        relayAll();
        on(Domains.HYPEREVM);
        core.setMargin(0, address(legP), 0, 0, 0);
        vm.roll(block.number + 3);
        assertTrue(_u().status().unwinding, "the leg unwinds");
        _step();
        assertEq(_lastActionId(), 16, "the switch back");
        assertFalse(_u().status().settled, "within the switch back's window");
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector), "the leg's unwind ends");
        assertTrue(_u().status().settled);
        _u().report();
        relayAll();
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        IHubUnwind(address(hubP)).unwindStep();
        (,, bool runActive,, bool unwinding,,) = hubP.control();
        assertFalse(unwinding, "the hub settled");
        assertFalse(runActive, "the run ended");
        on(Domains.HYPEREVM);
    }

    /// The local exit waits for the switch back: not ready while a switch to portfolio margin is pending
    /// (a stop before the fingerprint), nor within the switch back's window; ready after it.
    function test_exitReadyWaitsForTheSwitchBack() public {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        core.setBorrowLendEmpty(address(legP), USDC);
        core.setBorrowLendEmpty(address(legP), HYPE);
        _stopped();
        assertTrue(_exited());
        assertFalse(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "a switch to portfolio margin pending");
        _step();
        assertEq(_lastActionId(), 16);
        assertFalse(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "within the switch back's window");
        _settle();
        assertTrue(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady());
    }

    /// In portfolio margin with HYPE's borrow-lend read failing, the spot held is unknown: no sale, and
    /// the buybacks unconfirmed stay within one largest order; the larger-leg rule resumes once it answers.
    function test_aFailedHypeReadBoundsTheBuybacks() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(400e8, 30_000, 0));
        portfolioMargin.setRefused(address(0x811), true);
        _step();
        (uint32 asset,,, uint64 sz,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, PERP);
        assertEq(sz, 8_000e6, "one largest order");
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before, "one largest order unconfirmed: nothing more");
        // the read answers: the spot (400 HYPE) is the larger leg against the short left (300 - 80)
        portfolioMargin.setRefused(address(0x811), false);
        _step();
        (asset,,,,,,) = MockCoreWriter(CORE_WRITER).lastOrder();
        assertEq(asset, 10_000 + PAIR, "the larger leg again");
    }

    /// Back in the standard mode, the borrow-lend reads refused (no state there): DEX 0's margin to spot,
    /// then spot's `total - hold` to HyperEVM, then home, settled.
    function test_unwindToFlatInTheStandardModeWithBorrowLendRefused() public {
        _stopped();
        core.setBorrowLendRefused(address(legP), USDC);
        core.setBorrowLendRefused(address(legP), HYPE);
        core.setSpot(address(legP), USDC, 500e8);
        core.setHold(address(legP), USDC, 20e8);
        core.setWithdrawable(address(legP), 5e6);
        _step();
        bytes memory d = MockCoreWriter(CORE_WRITER).action(MockCoreWriter(CORE_WRITER).count() - 1).data;
        assertEq(uint24(bytes3(_slice(d, 1, 3))), 7, "the margin to spot first");
        core.setWithdrawable(address(legP), 0);
        _step();
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 480e8);
        core.setSpot(address(legP), USDC, 20e8);
        core.setHold(address(legP), USDC, 20e8);
        _usdcP().mint(address(legP), 480e6);
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector));
        assertTrue(_u().status().settled);
    }

    /// A withdrawal HyperCore drops (the first transfer's fee) is judged dropped, and the next keeps the
    /// fee's allowance back.
    function test_aDroppedUnwindWithdrawalKeepsTheFeeBack() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(0, 0, 500e8));
        _step();
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 500e8);
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        _step();
        assertTrue(_logged(HyperliquidPortfolioMarginLegState.WithdrawalDropped.selector));
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 500e8 - 105_000_000);
    }

    /// The move home needs no HyperCore read.
    function test_sendHomeWithEveryReadRefused() public {
        _stopped();
        _refuseAll(true);
        _usdcP().mint(address(legP), 50e6);
        _u().sendHome();
        assertEq(_usdcP().balanceOf(address(legP)), 0);
        _usdcP().mint(address(legP), 50e6);
        _u().unwindStep();
        assertEq(_usdcP().balanceOf(address(legP)), 0, "a step with nothing to send moves it home");
    }

    /// Once the leg exited locally, the unwind moves none of its money.
    function test_noMoneyMovedAfterTheLocalExit() public {
        _stopped();
        core.setSpot(address(legP), USDC, 50e8);
        IHyperliquidPortfolioMarginLegMargin(address(legP)).localExit();
        core.setSpot(address(legP), USDC, 50e8);
        _settle();
        vm.roll(block.number + 3);
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        _step();
        assertEq(MockCoreWriter(CORE_WRITER).count(), before);
    }

    // ── the switch back ──────────────────────────────────────────────────────────────────────────────

    /// Refused while running and while not flat; then it forgets the fingerprint and the bootstrap, reads
    /// the account as standard, and sends mode 1; paced.
    function test_exitStandardOnlyStoppedAndFlat() public {
        _portfolioMarginOn();
        _play(Sim(10e8, 0, 100e8));
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().exitStandard();
        _play(Sim(10e8, 10, 100e8));
        _stopped();
        vm.expectRevert(HyperliquidPortfolioMarginLegUnwind.NotFlat.selector);
        _u().exitStandard();
        _play(Sim(10e8, 0, 100e8));
        _step(); // a sale in flight
        vm.expectRevert(HyperliquidPortfolioMarginLegUnwind.NotFlat.selector);
        _u().exitStandard();
        _settle();
        assertTrue(_portfolioMarginSeen());
        vm.recordLogs();
        _u().exitStandard();
        assertTrue(_logged(HyperliquidPortfolioMarginLegUnwind.StandardSent.selector));
        assertEq(core.abstraction(address(legP)), 1, "mode 1 sent");
        assertFalse(_portfolioMarginSeen(), "the fingerprint forgotten");
        assertTrue(_exited(), "read as standard");
        uint256 w = uint256(vm.load(address(legP), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 4)));
        assertEq(w >> 72, 0, "the bootstrap's short forgotten");
        assertEq((uint256(vm.load(address(legP), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 10))) >> 8) & 0xff, 0, "its tries");
        // sent once: no switch due any more, however long after
        (,,,,, uint64 ops) = _u().holdings();
        vm.roll(block.number + 100);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u().exitStandard();
        (,,,,, uint64 opsAfter) = _u().holdings();
        assertEq(opsAfter, ops, "no count");
    }

    /// A run after the switch back grows only after the switch to portfolio margin and a new fingerprint.
    function test_runAfterExitStandardNeedsFreshFingerprint() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(0, 0, 0));
        core.setBorrowLendEmpty(address(legP), USDC);
        _settle();
        _step(); // the switch back
        assertTrue(_exited());
        _settle();
        _step(); // settled: the unwind ends
        assertFalse(_u().status().unwinding);
        reg.setStopped(GROUP, false);
        _allowByCall(address(legP));
        core.setAbstraction(address(legP), 3); // even with the account in portfolio margin
        _play(Sim(0, 0, 10_000e8));
        vm.expectRevert(abi.encodeWithSignature("PortfolioMarginNotSeen()"));
        _order(true, true, 100, false);
        vm.roll(block.number + 20);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false);
        core.setPosition(address(legP), uint16(PERP), -26);
        _order(false, true, 1, true); // reads the new fingerprint
        assertTrue(_portfolioMarginSeen());
        _settle();
        _order(true, true, 8_000, false);
    }

    // ── the holdings ─────────────────────────────────────────────────────────────────────────────────

    /// A leveraged account as run by hand (2.1x): the three holdings at the mark come to `C x P + T`, exactly.
    function test_holdingsSumToEquityOnALeveragedAccount() public {
        _portfolioMarginOn();
        core.setBorrowLend(address(legP), USDC, 5_798_936_821_601, 0);
        core.setBorrowLend(address(legP), HYPE, 0, 149_993_461_674);
        core.setPosition(address(legP), uint16(PERP), -150_000);
        core.setMargin(0, address(legP), 9_318_150_000, 0, 0);
        core.setMark(PERP, 626_138);
        (Holding[] memory h,,,,,) = _u().holdings();
        assertEq(h.length, 3);
        bytes32 hype = Profiles.assetOf("HYPE");
        assertEq(h[0].asset, Assets.USD);
        assertEq(h[1].asset, hype);
        assertEq(h[2].asset, hype);
        assertEq(h[1].quantity, 1_499.93461674e18, "C");
        assertEq(h[2].quantity, -1_500e18, "the short");
        int256 t18 = 9_318.15e18 - 57_989.36821601e18;
        // at P = 62.6138: USD + C x P + szi x P = C x P + T, so USD + szi x P = T, exactly
        assertEq(h[0].quantity + h[2].quantity * 626_138 / 1e4, t18);
        _usdcP().mint(address(legP), 7e6);
        (h,,,,,) = _u().holdings();
        assertEq(h[0].quantity + h[2].quantity * 626_138 / 1e4, t18 + 7e18, "HyperEVM USDC");
    }

    /// A read that shows part of a token on spot and part supplied (as HyperCore holds it across the
    /// switch back) counts the two together; once all of it is on spot, spot alone.
    function test_holdingsCountSpotAfterTheSwitchOnce() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(10e8, 0, 300e8));
        _u().exitStandard();
        core.setBorrowLend(address(legP), HYPE, 0, 4e8);
        core.setBorrowLend(address(legP), USDC, 0, 100e8);
        core.setSpot(address(legP), HYPE, 6e8);
        core.setSpot(address(legP), USDC, 200e8);
        (Holding[] memory h,,,,,) = _u().holdings();
        assertEq(h[0].quantity, 300e18, "the cash: spot plus supplied");
        assertEq(h[1].quantity, 10e18, "the HYPE: spot plus supplied");
        core.setBorrowLendEmpty(address(legP), HYPE);
        core.setBorrowLendEmpty(address(legP), USDC);
        core.setSpot(address(legP), HYPE, 10e8);
        core.setSpot(address(legP), USDC, 300e8);
        (h,,,,,) = _u().holdings();
        assertEq(h[0].quantity, 300e18, "the cash on spot");
        assertEq(h[1].quantity, 10e18, "the HYPE on spot");
        core.setBorrowLendRefused(address(legP), USDC);
        core.setBorrowLendRefused(address(legP), HYPE);
        (h,,,,,) = _u().holdings();
        assertEq(h[0].quantity, 300e18, "on spot alone");
        assertEq(h[1].quantity, 10e18);
    }

    /// In portfolio margin the HYPE fee reserve stays on spot while the rest is supplied: the holdings count
    /// the two together.
    function test_holdingsCountSpotPlusSupplied() public {
        _portfolioMarginOn();
        _play(Sim(32_976_900, 0, 0));
        core.setSpot(address(legP), HYPE, 1_050_000);
        (Holding[] memory h,,,,,) = _u().holdings();
        assertEq(h[1].quantity, 0.340269e18, "0.0105 on spot plus 0.329769 supplied");
    }

    /// Spot counts its `total` in the holdings (what an order holds is still the account's), while the
    /// cash out takes `total - hold`, what can move now.
    function test_holdingsCountTheHeldSpot() public {
        _stopped();
        core.setSpot(address(legP), USDC, 500e8);
        core.setHold(address(legP), USDC, 20e8);
        (Holding[] memory h,,,,,) = _u().holdings();
        assertEq(h[0].quantity, 500e18, "the total");
        _step();
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 480e8);
    }

    /// A refused read reverts the holdings: the perp account's summary; a borrow-lend read in portfolio
    /// margin; the mark with a position.
    function test_holdingsRevertOnARefusedRead() public {
        _portfolioMarginOn();
        _play(Sim(10e8, 1_000, 300e8));
        portfolioMargin.setRefused(address(0x80F), true);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x80F)));
        _u().holdings();
        portfolioMargin.setRefused(address(0x80F), false);
        portfolioMargin.setRefused(address(0x806), true);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x806)));
        _u().holdings();
        portfolioMargin.setRefused(address(0x806), false);
        core.setBorrowLendRefused(address(legP), USDC);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, address(0x811)));
        _u().holdings();
    }

    // ── the readings and the report ──────────────────────────────────────────────────────────────────

    function test_statusAndReport() public {
        _portfolioMarginOn();
        _play(Sim(10e8, 1_000, 300e8));
        LegStatus memory st = _u().status();
        assertFalse(st.settled);
        assertFalse(st.revoked);
        assertEq(_u().owed(), 0);
        vm.expectRevert(MemberState.NotExecution.selector);
        _u().report();
        vm.prank(_key());
        vm.recordLogs();
        _u().report();
        assertTrue(_logged(MemberState.ReportSent.selector));
        _stopped();
        _u().report(); // anyone once stopped
        assertTrue(_u().status().unwinding);
    }

    /// HYPE above the reserve that no sale can take ($10) leaves the leg settled, quarantined.
    function test_hypeDustIsQuarantined() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(20e6, 0, 0)); // 0.2 HYPE, $8
        core.setBorrowLendEmpty(address(legP), USDC);
        _settle();
        assertFalse(_u().status().settled, "in portfolio margin");
        _u().exitStandard();
        _switchApplied(20e6);
        _settle();
        LegStatus memory st = _u().status();
        assertTrue(st.settled);
        assertTrue(st.quarantined);
    }
}
