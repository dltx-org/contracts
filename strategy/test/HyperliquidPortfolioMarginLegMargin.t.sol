// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {PortfolioMarginWorld} from "./fixtures/PortfolioMarginWorld.sol";
import {LogOnlyCoreWriter, MockCoreWriter} from "./mocks/Mocks.sol";
import {PortfolioMarginCoreState, PortfolioMarginDepositWallet, PortfolioMarginPrecompileStub} from "./mocks/PortfolioMarginMocks.sol";
import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperliquidPortfolioMarginLeg} from "../src/HyperliquidPortfolioMarginLeg.sol";
import {HyperliquidPortfolioMarginLegMargin} from "../src/HyperliquidPortfolioMarginLegMargin.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginStore} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {Settings} from "../src/Types.sol";

/// The cheatcode that makes an account cold again.
interface VmCoolM {
    function cool(address target) external;
}

/*
 * The portfolio-margin leg's margin module: the key's USDC into HyperCore's spot (the account's
 * creation), the withdrawal to HyperEVM as a risk action held until HyperCore has had its window and
 * judged landed or dropped there, the local exit's readiness, and the local exit that pays the owner
 * with no DLTX. The account's state is set directly on the mock HyperCore; CoreWriter logs every action.
 */
contract HyperliquidPortfolioMarginLegMarginTest is PortfolioMarginWorld {
    uint256 internal constant BAR = 1_500_000;
    address internal constant PORTFOLIO_MARGIN_STATE = 0x00000000000000000000000000000000c0eC0dE1;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint32 internal constant SPOT_DEX = type(uint32).max;
    uint64 internal constant USDC = 0;

    PortfolioMarginCoreState internal portfolioMargin;
    uint128 internal cloid;
    /// The CoreWriter actions the last `_coldGas` call sent
    uint256 internal rawActions;

    function setUp() public override {
        super.setUp();
        vm.etch(PORTFOLIO_MARGIN_STATE, type(PortfolioMarginCoreState).runtimeCode);
        portfolioMargin = PortfolioMarginCoreState(PORTFOLIO_MARGIN_STATE);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            if (a != 0x80C) vm.etch(address(a), type(PortfolioMarginPrecompileStub).runtimeCode);
        }
        vm.etch(CDW, type(PortfolioMarginDepositWallet).runtimeCode);
        portfolioMargin.setReserve(HYPE, 0, 6_500, SPOT_PX);
        portfolioMargin.setReserve(USDC, 1e17, 0, 1);
        _run();
    }

    function _m() internal view returns (IHyperliquidPortfolioMarginLegMargin) {
        return IHyperliquidPortfolioMarginLegMargin(address(legP));
    }

    // ── money into HyperCore ─────────────────────────────────────────────────────────────────────────

    /// The key's USDC goes to the leg's HyperCore spot through Circle's deposit wallet, which creates the
    /// account: HYPE may follow only then.
    function test_toCoreDepositsToSpotAndCreatesTheAccount() public {
        _usdcP().mint(address(legP), 100e6);
        vm.deal(_key(), 1 ether);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLeg.NoCoreAccount.selector);
        legP.topUpHype{value: 1 ether}(1 ether);
        vm.prank(_key());
        _m().toCore(100e6);
        PortfolioMarginDepositWallet w = PortfolioMarginDepositWallet(CDW);
        assertEq(w.lastAmount(), 100e6);
        assertEq(w.lastDex(), SPOT_DEX, "to spot, never the perp side");
        assertEq(w.lastFrom(), address(legP));
        assertEq(_usdcP().balanceOf(address(legP)), 0);
        vm.prank(_key());
        legP.topUpHype{value: 1 ether}(1 ether);
        assertEq(address(0x2222222222222222222222222222222222222222).balance, 1 ether);
    }

    function test_hypeToCoreRefusedBeforeAccountExists() public {
        vm.deal(_key(), 1 ether);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLeg.NoCoreAccount.selector);
        legP.topUpHype{value: 1 ether}(1 ether);
    }

    /// Only the key moves money in, and never nothing.
    function test_toCoreIsTheKeysAndNotZero() public {
        _usdcP().mint(address(legP), 100e6);
        vm.expectRevert(MemberState.NotExecution.selector);
        _m().toCore(100e6);
        vm.prank(_key());
        vm.expectRevert(MemberState.ZeroAmount.selector);
        _m().toCore(0);
    }

    /// A deposit while the bootstrap's short is out forges no fingerprint: the short then reads as a
    /// position however it was margined, so the leg forgets the bootstrap and sees no portfolio margin.
    function test_aDepositDuringTheBootstrapForgesNoFingerprint() public {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false);
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        _m().toCore(100e6);
        core.setPosition(address(legP), uint16(PERP), -26);
        _order(false, true, 1, true);
        _settle();
        _cash(1_000e8);
        vm.expectRevert(abi.encodeWithSignature("PortfolioMarginNotSeen()"));
        _order(true, true, 100, false);
    }

    // ── the withdrawal ───────────────────────────────────────────────────────────────────────────────

    /// With no exposure (no position, no loan) any USDC up to the supply leaves, with reads missing.
    function test_exposureFreeWithdrawsAnyAmountUpToTheSupply() public {
        _portfolioMarginFlat();
        _cash(1_000e8);
        portfolioMargin.setRefused(address(0x808), true);
        portfolioMargin.setRefused(address(0x806), true);
        vm.prank(_key());
        _m().withdraw(1_000e8);
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 1_000e8);
    }

    /// The ceiling is the USDC supplied, never spot `total − hold`: a hold that reads as a credit raises
    /// nothing.
    function test_withdrawRefusedAboveTheCashSupplied() public {
        _portfolioMarginFlat();
        _cash(500e8);
        core.setSpot(address(legP), USDC, 1_000e8);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegMargin.AboveCash.selector);
        _m().withdraw(500e8 + 1);
        vm.prank(_key());
        vm.expectRevert(MemberState.ZeroAmount.selector);
        _m().withdraw(0);
        vm.prank(_key());
        _m().withdraw(500e8);
    }

    /// Under a loan of USDC or HYPE HyperCore refuses the withdrawal without a trace: the leg refuses it
    /// first, and a USDC read that fails is no read of a zero loan.
    function test_withdrawRefusedUnderALoan() public {
        _portfolioMarginFlat();
        core.setBorrowLend(address(legP), USDC, 1, 1_000e8);
        core.setBorrowLendEmpty(address(legP), HYPE);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegMargin.Borrowed.selector);
        _m().withdraw(1e8);
        _cash(1_000e8);
        core.setBorrowLend(address(legP), HYPE, 1, 0);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegMargin.Borrowed.selector);
        _m().withdraw(1e8);
        core.setBorrowLendEmpty(address(legP), HYPE);
        portfolioMargin.setRefused(address(0x811), true);
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSignature("PrecompileFailed(address)", address(0x811)));
        _m().withdraw(1e8);
    }

    /// Nothing in flight: an order of either half, or a withdrawal not past its window, refuses it.
    function test_withdrawRefusedWithOrderInFlight() public {
        _portfolioMarginOn();
        _hedged(100, 100, 2_000e8);
        _order(true, true, 100, false);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.InFlight.selector);
        _m().withdraw(1e8);
        _settle();
        _order(false, true, 1, true);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.InFlight.selector);
        _m().withdraw(1e8);
        _settle();
        vm.prank(_key());
        _m().withdraw(1e8);
    }

    /// With exposure the account after it must stay in bounds: the ratio at the instant a loan would
    /// begin under the owner's cap, the short within its notional, the legs within the mismatch, every
    /// read answered.
    function test_withdrawWithExposureMustLeaveTheAccountInBounds() public {
        _portfolioMarginOn();
        _hedged(100, 100, 2_000e8);
        vm.prank(_key());
        _m().withdraw(500e8);
        _settle();
        // the ratio at a loan's start, about 12 %, past a 10 % cap
        _setting(Settings.PORTFOLIO_MARGIN_MAX_RATIO, bytes32(uint256(1_000)));
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.RatioCap.selector);
        _m().withdraw(1e8);
        _setting(Settings.PORTFOLIO_MARGIN_MAX_RATIO, bytes32(uint256(8_000)));
        // a short past the owner's notional
        _setting(Settings.PORTFOLIO_MARGIN_MAX_SHORT_NTL, bytes32(uint256(1_000e6)));
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _m().withdraw(1e8);
        _setting(Settings.PORTFOLIO_MARGIN_MAX_SHORT_NTL, bytes32(uint256(500_000e6)));
        // the legs 100 HYPE apart, past 10 % of the short and one largest order
        _hedged(200, 100, 2_000e8);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.Mismatch.selector);
        _m().withdraw(1e8);
        // a read missing
        _hedged(100, 100, 2_000e8);
        portfolioMargin.setRefused(address(0x808), true);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _m().withdraw(1e8);
    }

    /// The withdrawal's debit is held in flight: growth waits, another withdrawal waits, until HyperCore's
    /// clock has run past it.
    function test_aHeldWithdrawalHoldsGrowth() public {
        _portfolioMarginOn();
        _hedged(100, 100, 2_000e8);
        vm.prank(_key());
        _m().withdraw(100e8);
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory f = IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight();
        assertGt(f.debit, 100e6, "the amount and the first fee's allowance");
        vm.expectRevert(HyperliquidPortfolioMarginLegState.InFlight.selector);
        _order(true, true, 100, false);
        // a reduction still goes
        _order(false, true, 1, true);
        _settle();
        _order(true, true, 100, false);
    }

    /// A withdrawal that never shows on HyperEVM is recorded as dropped once its window has passed.
    function test_aDroppedWithdrawalIsRecordedAsDropped() public {
        _portfolioMarginFlat();
        _cash(1_000e8);
        vm.prank(_key());
        _m().withdraw(100e8);
        _settle();
        vm.expectEmit(address(legP));
        emit HyperliquidPortfolioMarginLegState.WithdrawalDropped(100e8);
        vm.prank(_key());
        _m().withdraw(100e8);
    }

    /// One that shows is recorded as landed, the leg's own moves in the window (a deposit back to
    /// HyperCore) not counted against it.
    function test_aLandedWithdrawalIsRecordedAsLanded() public {
        _portfolioMarginFlat();
        _cash(1_000e8);
        vm.prank(_key());
        _m().withdraw(100e8);
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        _m().toCore(60e6);
        _settle();
        vm.roll(block.number + 3);
        vm.recordLogs();
        vm.prank(_key());
        _m().withdraw(100e8);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool landed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == HyperliquidPortfolioMarginLegState.WithdrawalLanded.selector) landed = true;
            assertTrue(logs[i].topics[0] != HyperliquidPortfolioMarginLegState.WithdrawalDropped.selector, "not dropped");
        }
        assertTrue(landed);
    }

    // ── the local exit ───────────────────────────────────────────────────────────────────────────────

    /// Ready: flat, every move settled, and back in the standard mode. A leg in portfolio margin, flat,
    /// is not ready until it has switched back.
    function test_exitReadyFalseBeforeExitStandard() public {
        assertTrue(_m().exitReady(), "a new account, flat, in the standard mode");
        _portfolioMarginOn();
        core.setPosition(address(legP), uint16(PERP), 0);
        core.setBorrowLendEmpty(address(legP), USDC);
        core.setBorrowLendEmpty(address(legP), HYPE);
        _settle();
        assertTrue(IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight().l1At == 0);
        assertFalse(_m().exitReady(), "in portfolio margin");
    }

    /// A move between HyperEVM and HyperCore is outstanding for 3 HyperEVM blocks and 50 of HyperCore's.
    function test_exitReadyWaitsOutAMove() public {
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        _m().toCore(100e6);
        assertFalse(_m().exitReady());
        vm.roll(block.number + 3);
        assertFalse(_m().exitReady());
        core.setL1Block(core.l1Block() + 50);
        assertTrue(_m().exitReady());
    }

    /// The owner's HyperEVM USDC and HYPE, and by `sendAsset` to the owner's own HyperCore account its
    /// spot USDC and all its spot HYPE, a dust under one lot included.
    function test_localExitSendsSubLotHype() public {
        _stopped();
        _usdcP().mint(address(legP), 7e6);
        vm.deal(address(legP), 1 ether);
        core.setSpot(address(legP), USDC, 50e8);
        core.setSpot(address(legP), HYPE, 400_000);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        vm.expectEmit(address(legP));
        emit HyperliquidPortfolioMarginLegMargin.LocalExitSent(HYPE, 400_000);
        vm.prank(address(0xBEEF));
        _m().localExit();
        assertEq(_usdcP().balanceOf(OWNER), 7e6);
        assertEq(OWNER.balance, 1 ether);
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 2);
        _assertSent(n, USDC, 50e8);
        _assertSent(n + 1, HYPE, 400_000);
    }

    /// A send HyperCore dropped is sent again after the window, spot USDC then keeping the first fee's
    /// allowance back; a hold read above the total holds nothing back; DEX 0's margin goes to spot.
    function test_localExitSendsAgainAfterTheWindow() public {
        _stopped();
        core.setSpot(address(legP), USDC, 50e8);
        core.setHold(address(legP), USDC, 60e8);
        core.setWithdrawable(address(legP), 5e6);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        _m().localExit();
        assertEq(
            MockCoreWriter(CORE_WRITER).action(n).data,
            abi.encodePacked(uint8(1), uint24(7), abi.encode(uint64(5e6), false))
        );
        _assertSent(n + 1, USDC, 50e8);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _m().localExit();
        vm.roll(block.number + 3);
        core.setL1Block(core.l1Block() + 50);
        core.setWithdrawable(address(legP), 0);
        n = MockCoreWriter(CORE_WRITER).count();
        _m().localExit();
        _assertSent(n, USDC, 50e8 - 105_000_000);
    }

    function test_localExitRefusedWhileTheGroupIsNotStopped() public {
        _stopped();
        reg.setStopped(GROUP, false);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        _m().localExit();
    }

    /// Not revoked, or not ready (in portfolio margin), refused.
    function test_localExitRefusedUnlessRevokedAndReady() public {
        reg.setStopped(GROUP, true);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _m().localExit();
        reg.setStopped(GROUP, false);
        _portfolioMarginOn();
        core.setPosition(address(legP), uint16(PERP), 0);
        _stopped();
        vm.expectRevert(MemberState.NotAllowed.selector);
        _m().localExit();
    }

    // ── fix round 1 ──────────────────────────────────────────────────────────────────────────────────

    /// While the account reads as standard, the cash is spot USDC: a borrow-lend read that fails is no
    /// loan, the ceiling is spot's `total - hold` (nothing when the hold reads above the total), and only
    /// an account with no position withdraws.
    function test_aStandardAccountWithdrawsSpotUsdc() public {
        core.setSpot(address(legP), USDC, 500e8);
        core.setHold(address(legP), USDC, 100e8);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegMargin.AboveCash.selector);
        _m().withdraw(400e8 + 1);
        core.setPosition(address(legP), uint16(PERP), -26);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegState.OutOfDomain.selector);
        _m().withdraw(1e8);
        core.setPosition(address(legP), uint16(PERP), 0);
        core.setHold(address(legP), USDC, 600e8);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLegMargin.AboveCash.selector);
        _m().withdraw(1e8);
        core.setHold(address(legP), USDC, 100e8);
        vm.prank(_key());
        _m().withdraw(400e8);
        _assertSendHome(MockCoreWriter(CORE_WRITER).count() - 1, 400e8);
    }

    /// Money in waits for HyperCore's clock, so no move is recorded untimed.
    function test_toCoreRefusedWithTheClockUnread() public {
        _usdcP().mint(address(legP), 100e6);
        portfolioMargin.setRefused(address(0x809), true);
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSignature("PrecompileFailed(address)", address(0x809)));
        _m().toCore(100e6);
        portfolioMargin.setRefused(address(0x809), false);
        vm.prank(_key());
        _m().toCore(100e6);
    }

    /// With HyperCore's clock unread after the gate, the local exit sends nothing and records nothing; it
    /// goes once the clock reads.
    function test_localExitRefusedWithTheClockUnread() public {
        _stopped();
        core.setSpot(address(legP), USDC, 50e8);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        portfolioMargin.setRefused(address(0x809), true);
        vm.expectRevert();
        _m().localExit();
        assertEq(MockCoreWriter(CORE_WRITER).count(), n);
        portfolioMargin.setRefused(address(0x809), false);
        assertTrue(_m().exitReady());
        _m().localExit();
        _assertSent(n, USDC, 50e8);
    }

    /// The three stablecoins a Hyperliquid leg sends its owner leave too: none given is stranded.
    function test_localExitSendsThePinnedStablecoins() public {
        _stopped();
        core.setSpot(address(legP), 235, 10e8);
        core.setSpot(address(legP), 268, 3e8);
        core.setSpot(address(legP), 360, 5e8);
        core.setHold(address(legP), 360, 1e8);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        _m().localExit();
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 3);
        _assertSent(n, 235, 10e8);
        _assertSent(n + 1, 268, 3e8);
        _assertSent(n + 2, 360, 4e8);
    }

    // ── gas ──────────────────────────────────────────────────────────────────────────────────────────

    function test_gasToCoreFromCold() public {
        _usdcP().mint(address(legP), 100e6);
        assertLe(_coldGas(_key(), abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.toCore, (100e6)), true), BAR);
    }

    /// A withdrawal with exposure, every read at its cap; and with every read refused (it fails).
    function test_gasWithdrawFromColdAtCapAndRefused() public {
        _portfolioMarginOn();
        _hedged(100, 100, 2_000e8);
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(_key(), abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.withdraw, (100e8)), true), BAR);
        portfolioMargin.setAtCap(false);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            portfolioMargin.setRefused(address(a), true);
        }
        assertLe(_coldGas(_key(), abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.withdraw, (100e8)), false), BAR);
    }

    /// The local exit with every read answering at its cap (a move and an order on record, so every
    /// clock is read), from cold: its gate's `exitReady`, read by the leg's call to itself with the fixed
    /// 150,000 gas, still answers true, so the exit sends.
    function test_gasLocalExitFromColdAtCap() public {
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        _m().toCore(100e6);
        _order(false, false, 26, false);
        _settle();
        core.setBorrowLendEmpty(address(legP), USDC);
        core.setBorrowLendEmpty(address(legP), HYPE);
        _stopped();
        _usdcP().mint(address(legP), 7e6);
        vm.deal(address(legP), 1 ether);
        core.setSpot(address(legP), USDC, 50e8);
        core.setSpot(address(legP), HYPE, 400_000);
        core.setWithdrawable(address(legP), 5e6);
        core.setSpot(address(legP), 235, 10e8);
        core.setSpot(address(legP), 268, 3e8);
        core.setSpot(address(legP), 360, 5e8);
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.localExit, ()), true), BAR);
        assertEq(rawActions, 6, "margin to spot, five tokens sent");
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    function _order(bool spot, bool isBuy, uint64 steps, bool reduceOnly) internal {
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegRoute(address(legP)).order(spot, isBuy, steps * 1e6, reduceOnly, ++cloid);
    }

    function _setting(uint8 key, bytes32 value) internal {
        vm.prank(OWNER);
        LegOwner(address(legP)).setSetting(key, value);
    }

    /// The bootstrap's short sent and shown, read by the next order, the flight settled.
    function _portfolioMarginOn() internal {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false);
        core.setPosition(address(legP), uint16(PERP), -26);
        _order(false, true, 1, true);
        _settle();
    }

    function _settle() internal {
        core.setL1Block(core.l1Block() + 260);
    }

    /// The leg in portfolio margin (seen), no position, the flight settled.
    function _portfolioMarginFlat() internal {
        _portfolioMarginOn();
        core.setPosition(address(legP), uint16(PERP), 0);
    }

    /// USDC supplied (8 decimals), no loan, no HYPE state beyond an empty one.
    function _cash(uint64 cash8) internal {
        core.setBorrowLend(address(legP), USDC, 0, cash8);
        core.setBorrowLendEmpty(address(legP), HYPE);
    }

    /// `hype` HYPE supplied, a short of `short_` HYPE, `cash8` USDC supplied, no loan.
    function _hedged(uint64 hype, uint64 short_, uint64 cash8) internal {
        core.setBorrowLend(address(legP), HYPE, 0, hype * 1e8);
        core.setPosition(address(legP), uint16(PERP), -int64(short_ * 100));
        core.setBorrowLend(address(legP), USDC, 0, cash8);
        core.setMargin(0, address(legP), 0, 0, 0);
    }

    /// The leg stopped by its escape hatch, the registry's group stopped, flat in the standard mode.
    function _stopped() internal {
        reg.setStopped(GROUP, true);
        legP.stopStopped();
        core.setMargin(0, address(legP), 0, 0, 0);
        vm.roll(block.number + 3);
    }

    function _assertSendHome(uint256 i, uint64 amount) internal view {
        (address to,, uint32 s, uint32 d, uint64 t, uint64 a) = MockCoreWriter(CORE_WRITER).sendAssetAt(i);
        assertEq(to, USDC_SYSTEM);
        assertEq(s, SPOT_DEX);
        assertEq(d, SPOT_DEX);
        assertEq(t, USDC);
        assertEq(a, amount);
    }

    function _assertSent(uint256 i, uint64 token, uint64 amount) internal view {
        (address to, address sub, uint32 s, uint32 d, uint64 t, uint64 a) = MockCoreWriter(CORE_WRITER).sendAssetAt(i);
        assertEq(to, OWNER, "to the owner");
        assertEq(sub, address(0));
        assertEq(s, SPOT_DEX, "from spot");
        assertEq(d, SPOT_DEX, "to the owner's spot");
        assertEq(t, token, "the token");
        assertEq(a, amount, "the amount");
    }

    /// Every account `data` touches made cold again.
    function _coolAll(bytes memory data) internal {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        (bool went,) = address(legP).call(data);
        went;
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account != address(vm) && acc[i].account != address(this)) {
                VmCoolM(address(vm)).cool(acc[i].account);
            }
        }
    }

    /// `from`'s call `data` as one transaction from cold. Its gas with the intrinsic cost; `ok` whether it
    /// must succeed.
    function _coldGas(address from, bytes memory data, bool ok) internal returns (uint256) {
        _coolAll(data);
        // CoreWriter at the real one's cost: it only logs (the test's writer stores every action)
        vm.etch(CORE_WRITER, type(LogOnlyCoreWriter).runtimeCode);
        vm.recordLogs();
        vm.prank(from);
        (bool went,) = address(legP).call{gas: 5_000_000}(data);
        assertEq(went, ok);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        rawActions = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == CORE_WRITER) ++rawActions;
        }
        uint256 intrinsic = 21_000;
        for (uint256 i; i < data.length; ++i) {
            intrinsic += data[i] == 0 ? 4 : 16;
        }
        uint256 used = vm.lastCallGas().gasTotalUsed + intrinsic;
        emit log_named_uint("gas", used);
        return used;
    }
}
