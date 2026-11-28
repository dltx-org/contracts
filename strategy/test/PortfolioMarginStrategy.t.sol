// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {PortfolioMarginUnwindWorld} from "./fixtures/PortfolioMarginUnwindWorld.sol";
import {MockCoreWriter, MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {PortfolioMarginDepositWallet} from "./mocks/PortfolioMarginMocks.sol";
import {IHubFee, IHubOwner, IHubUnwind, IHubValue} from "../src/interfaces/IHub.sol";
import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {MemberState} from "../src/MemberState.sol";
import {PortfolioMarginRatio} from "../src/lib/PortfolioMarginRatio.sol";
import {Assets, Holding, MemberTypes, Profiles} from "../src/Types.sol";

/*
 * One whole strategy, the hub on Arbitrum and the portfolio-margin leg on HyperEVM, from its creation to
 * the owner's money home and the local exit, on the world's mock HyperCore (its account set by the test
 * as each order would fill it, in portfolio margin): the creation and the money sent to the leg and into
 * HyperCore; the bootstrap and its fingerprint; a growth round on cash and one at a loan; the leg's
 * report, valued by the hub at the one HYPE pin from three holdings, the USD one below zero; a fee
 * charge; a Withdraw part (reductions, the withdrawal, the forward, the payout); the owner's Stop and the
 * unwind to flat, one action a step; the switch back to the standard mode; the hub's settlement and the
 * owner's money home; the local exit of what is left on HyperCore.
 */
/// forge-config: default.evm_version = "cancun"
contract PortfolioMarginStrategyTest is PortfolioMarginUnwindWorld {
    /// HYPE at $40, the hub's pin, 8 decimals
    int256 internal constant PIN = 40e8;

    uint64 internal feedRound;
    mapping(uint256 => bool) internal minted;
    /// The account as the test books it.
    Book internal bk;

    /// The account as the test books it: HYPE supplied and the short (whole HYPE), the USDC loan and the
    /// USDC supplied (8 decimals), the perp's account value (6 decimals).
    struct Book {
        uint64 hype;
        uint64 short_;
        uint64 loan8;
        uint64 cash8;
        int64 av;
    }

    function _hub() internal view returns (IHubFee) {
        return IHubFee(address(hubP));
    }

    function test_aWholeStrategy() public {
        reg.setFeeAddress(FEES);
        _created();
        _withBalance();
        _bootstrapped();
        _roundOnCash();
        _roundAtALoan();
        _valuedWithALoan();
        _withdrawnToTheHub();
        _feeCharged();
        _paidOut();
        _stoppedAndUnwound();
        _settledAtTheHub();
        _exitedLocally();
    }

    // ── the steps ────────────────────────────────────────────────────────────────────────────────────

    /// The builder made the hub and the leg; the owner's run reached both; the owner's capital is booked.
    function _created() internal {
        assertEq(legP.MEMBER_TYPE(), MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, "the portfolio-margin leg");
        on(Domains.ARBITRUM);
        (int256 mark, uint256 booked, uint256 owed) = hubP.books();
        assertEq(mark, 1_000e6, "the owner's $1,000 is the mark");
        assertEq(booked, 1_000e6);
        assertEq(owed, 0);
        (uint64 hubRun,,) = hubP.runState();
        on(Domains.HYPEREVM);
        (uint64 legRun,,,,,,) = legP.control();
        assertEq(legRun, hubRun, "the run reached the leg");
        assertEq(IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight().debit, 0);
    }

    /// The hub's key sends the capital to the leg (a Circle burn and mint); the leg's key puts it into
    /// HyperCore's spot through Circle's deposit wallet, which creates the account.
    function _withBalance() internal {
        on(Domains.ARBITRUM);
        vm.prank(_key());
        hubP.send(0, 1_000e6, false, 0);
        _messages();
        _mintAt(address(legP));
        on(Domains.HYPEREVM);
        assertEq(_usdcP().balanceOf(address(legP)), 1_000e6, "the mint reached the leg");
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegMargin(address(legP)).toCore(1_000e6);
        assertEq(PortfolioMarginDepositWallet(CDW).lastAmount(), 1_000e6);
        assertEq(PortfolioMarginDepositWallet(CDW).lastDex(), SPOT_DEX, "to spot");
        assertEq(_usdcP().balanceOf(address(legP)), 0);
    }

    /// Portfolio margin switched on, the bootstrap's short sent while the perp account read no value, the
    /// position that followed read by the next order: the leg has seen portfolio margin on.
    function _bootstrapped() internal {
        assertFalse(_portfolioMarginSeen());
        _portfolioMarginOn();
        assertTrue(_portfolioMarginSeen(), "the fingerprint");
        // the cash arrived on HyperCore as the USDC supplied
        _set(Book(0, 0, 0, 1_000e8, 0));
    }

    /// A round on the cash alone: 20 HYPE bought on spot, filled; then, with that collateral, 20 sold short
    /// (a short is admitted at the instant a loan would begin, which needs the spot beside it), filled.
    function _roundOnCash() internal {
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        _order(true, true, 2_000, false);
        _settle();
        _set(Book(20, 0, 0, 200e8, 0));
        _order(false, false, 2_000, false);
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 2, "two orders");
        _settle();
        _set(Book(20, 20, 0, 200e8, 0));
    }

    /// A round at a loan: 185 HYPE held against a short of 100, the account at 76 % of the ratio, the loan
    /// beyond the short's notional; one more growth order passes and is filled.
    function _roundAtALoan() internal {
        Book memory b = Book(185, 100, 0, 0, 0);
        b.loan8 = _loanFor(b, 7_600, PX, SPOT_PX);
        _set(b);
        _settle();
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        _order(true, true, 100, false);
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 1);
        _settle();
        vm.roll(block.number + 3);
        assertGt(b.loan8, uint64(100 * 40 * 1e8), "the loan is past the short's notional");
    }

    /// A day on, the hub values the leg's three holdings at the one HYPE pin, the USD one below zero.
    function _valuedWithALoan() internal {
        (int256 v, Holding[] memory h) = _valuation();
        assertEq(h.length, 3, "three holdings");
        assertEq(h[0].asset, Assets.USD);
        assertEq(h[1].asset, Profiles.assetOf("HYPE"));
        assertEq(h[2].asset, Profiles.assetOf("HYPE"));
        assertLt(h[0].quantity, 0, "the loan makes the USD holding negative");
        assertGt(h[1].quantity, 0, "the HYPE held");
        assertLt(h[2].quantity, 0, "the short");
        // every holding at the one pin, summed, in the hub's USDC
        assertEq(v, (h[0].quantity + h[1].quantity * 40 + h[2].quantity * 40) / 1e12, "the hub's value of the leg");
        assertGt(v, 1_000e6, "a profit over the capital");
    }

    /// A day on, the key's charge on the value: the profit, capped for the day, takes the fee set aside, from
    /// the cash the forward brought the hub.
    function _feeCharged() internal {
        _valuation();
        on(Domains.ARBITRUM);
        (int256 markBefore,, uint256 owedBefore) = hubP.books();
        uint80[] memory rounds = _rounds(hypeUsd.latest());
        vm.prank(_key());
        _hub().crystallize(rounds);
        (int256 markAfter,, uint256 owedAfter) = hubP.books();
        uint256 paid = MockERC20(USDC_ARBITRUM).balanceOf(FEES);
        // the fee is 20 % of the profit the charge counts, which the cap holds to 0.5 % of the mark a day over
        // the time since the last charge (a day and some minutes of the test's clock: 10_010_415 of profit);
        // the figure is measured on the mocks and moves only with that clock
        assertEq(owedAfter + paid, owedBefore + 2_002_083, "the capped profit's fee, set aside or paid");
        assertGt(owedAfter + paid, owedBefore, "a fee is charged");
        assertGt(markAfter, markBefore, "the mark follows the profit charged");
    }

    /// The owner asks for $200 out. The key sells HYPE to repay the loan (two sales, filled); the account
    /// is then loan-free, and the key withdraws the $200 from HyperCore; it lands on HyperEVM; the key
    /// forwards it to the hub; the hub holds it (the fee is charged on it, then it is paid).
    function _withdrawnToTheHub() internal {
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        IHubOwner(address(hubP)).requestWithdraw(200e6);
        on(Domains.HYPEREVM);
        // the reductions: 80 then 40 HYPE sold at $40, the proceeds repaying the loan, the rest cash
        _sell(8_000);
        _sell(4_000);
        assertEq(bk.loan8, 0, "the loan repaid");
        assertGe(bk.cash8, 200e8, "cash for the withdrawal");
        // the withdrawal
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegMargin(address(legP)).withdraw(200e8);
        _assertSendHome(n, 200e8);
        bk.cash8 -= 200e8;
        _set(bk);
        // it landed: the USDC is on HyperEVM; the key forwards it to the hub
        _usdcP().mint(address(legP), 200e6);
        _settle();
        vm.roll(block.number + 3);
        vm.prank(_key());
        legP.send(0, 200e6, false, 0);
        assertEq(_usdcP().balanceOf(address(legP)), 0, "the forward");
        _messages();
        _mintAt(address(hubP));
        on(Domains.ARBITRUM);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(address(hubP)), 200e6, "the hub holds the $200");
    }

    /// The fee set aside goes to DLTX's address; the rest of the $200 is paid to the owner.
    function _paidOut() internal {
        on(Domains.ARBITRUM);
        _hub().claimFee();
        assertGt(MockERC20(USDC_ARBITRUM).balanceOf(FEES), 0, "the fee is paid");
        uint256 free = hubP.free();
        assertGt(free, 190e6);
        vm.prank(_key());
        _hub().payout(free);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(OWNER), free, "the owner is paid");
        on(Domains.HYPEREVM);
    }

    /// The owner's Stop: the leg unwinds, each step one reduction of the larger leg, filled in full, until
    /// both are down to what no order can take; then the cash out, the switch back to the standard mode,
    /// and the last step that ends the unwind and sends the USDC home.
    function _stoppedAndUnwound() internal {
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        _messages();
        on(Domains.HYPEREVM);
        core.setMargin(0, address(legP), 0, 0, 0);
        vm.roll(block.number + 3);
        assertTrue(_u().status().unwinding, "the leg unwinds");
        Sim memory m = Sim(bk.hype * 1e8, bk.short_ * 100, int256(uint256(bk.cash8)));
        uint256 steps;
        while (true) {
            (bool any, bool sell, uint64 k) = _expected(m);
            if (!any) break;
            uint256 n = MockCoreWriter(CORE_WRITER).count();
            _step();
            assertEq(MockCoreWriter(CORE_WRITER).count(), n + 1, "one action a step");
            (uint32 asset, bool isBuy,,, bool ro,,) = MockCoreWriter(CORE_WRITER).lastOrder();
            if (sell) {
                assertEq(asset, 10_000 + PAIR, "a spot sale");
                assertFalse(isBuy);
                m.hype8 -= k * 1e6;
                m.net8 += int256(uint256(k)) * 40e6;
            } else {
                assertEq(asset, PERP, "a perp buyback");
                assertTrue(isBuy && ro, "reduce-only");
                // a buyback at the price the short was sold at realises nothing
                m.short_ -= k;
            }
            _play(m);
            _settle();
            vm.roll(block.number + 1);
            assertLt(++steps, 40, "the unwind goes to flat");
        }
        assertEq(m.short_, 0, "the short closed");
        // the cash out
        uint256 before = MockCoreWriter(CORE_WRITER).count();
        _step();
        _assertSendHome(before, uint64(uint256(m.net8)) / 100 * 100);
        // it landed
        core.setBorrowLendEmpty(address(legP), USDC);
        uint256 cash6 = uint256(m.net8) / 100;
        _usdcP().mint(address(legP), cash6);
        _settle();
        _settle();
        vm.roll(block.number + 40);
        _step();
        assertEq(core.abstraction(address(legP)), 1, "the switch back to the standard mode");
        assertTrue(_exited());
        // the switch applied: the HYPE on spot, the reserve empty; the unwind ends past the switch's window
        _switchApplied(m.hype8);
        _settle();
        _settle();
        vm.roll(block.number + 40);
        vm.recordLogs();
        _step();
        assertTrue(_logged(MemberState.Unwound.selector), "the leg's unwind ends");
        assertEq(_usdcP().balanceOf(address(legP)), 0, "the USDC sent home");
        assertTrue(_u().status().settled);
        assertTrue(IHyperliquidPortfolioMarginLegMargin(address(legP)).exitReady(), "the local exit reachable");
    }

    /// The leg reports itself settled; the money reaches the hub; the hub's unwind pays the owner and ends.
    function _settledAtTheHub() internal {
        _u().report();
        _messages();
        _mintAt(address(hubP));
        on(Domains.ARBITRUM);
        uint256 owner = MockERC20(USDC_ARBITRUM).balanceOf(OWNER);
        vm.prank(STRANGER);
        IHubUnwind(address(hubP)).unwindStep();
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(OWNER) - owner, 2_443_303_241, "the rest goes to the owner");
        assertTrue(hubP.settled(), "the strategy is settled");
        (,, bool runActive,, bool unwinding,,) = hubP.control();
        assertFalse(runActive);
        assertFalse(unwinding, "the unwind ended");
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(address(hubP)), 0, "the hub keeps nothing but the fee");
        on(Domains.HYPEREVM);
    }

    /// DLTX gone, what is left on HyperCore (dust no order can sell, a gift of USDC) goes to the owner by
    /// anyone's local exit, on HyperCore and on HyperEVM.
    function _exitedLocally() internal {
        reg.setStopped(GROUP, true);
        _usdcP().mint(address(legP), 7e6);
        core.setSpot(address(legP), USDC, 50e8);
        core.setSpot(address(legP), HYPE, 400_000);
        uint256 n = MockCoreWriter(CORE_WRITER).count();
        uint256 owner = _usdcP().balanceOf(OWNER);
        vm.prank(STRANGER);
        IHyperliquidPortfolioMarginLegMargin(address(legP)).localExit();
        assertEq(_usdcP().balanceOf(OWNER), owner + 7e6, "the gift on HyperEVM goes to the owner");
        assertEq(MockCoreWriter(CORE_WRITER).count(), n + 2, "spot USDC and HYPE sent to the owner on HyperCore");
        (address to,,,, uint64 token, uint64 amount) = MockCoreWriter(CORE_WRITER).sendAssetAt(n);
        assertEq(to, OWNER);
        assertEq(token, USDC);
        assertEq(amount, 50e8);
        (to,,,, token, amount) = MockCoreWriter(CORE_WRITER).sendAssetAt(n + 1);
        assertEq(to, OWNER);
        assertEq(token, HYPE);
        assertEq(amount, 400_000);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// A day on and a fresh pin: the hub's snapshot, then the leg's report 90 s after it, delivered; the
    /// hub's value of the strategy and the leg's holdings it was valued from.
    function _valuation() internal returns (int256 v, Holding[] memory h) {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(block.number + 7_200);
        uint80 id = _pin();
        on(Domains.ARBITRUM);
        vm.prank(_key());
        _hub().snapshot();
        vm.warp(vm.getBlockTimestamp() + 90);
        vm.roll(block.number + 10);
        on(Domains.HYPEREVM);
        vm.prank(_key());
        _u().report();
        (h,,,,,) = _u().holdings();
        _messages();
        on(Domains.ARBITRUM);
        bool ok;
        bytes4 why;
        (ok, v, why,) = IHubValue(address(hubP)).valuation(_rounds(id));
        assertTrue(ok, string(abi.encodePacked(why)));
        on(Domains.HYPEREVM);
    }

    /// The key's sale of `steps` hundredths of HYPE on spot at $40, filled in full: the proceeds repay
    /// the loan first, the rest is cash.
    function _sell(uint64 steps) internal {
        _order(true, false, steps, false);
        uint64 hype8 = steps * 1e6;
        bk.hype -= steps / 100;
        uint64 usd8 = hype8 * 40;
        if (usd8 >= bk.loan8) {
            bk.cash8 += usd8 - bk.loan8;
            bk.loan8 = 0;
        } else {
            bk.loan8 -= usd8;
        }
        _settle();
        _set(bk);
        vm.roll(block.number + 3);
    }

    /// The account as booked, set on the mock HyperCore.
    function _set(Book memory b) internal {
        bk = b;
        core.setBorrowLend(address(legP), HYPE, 0, b.hype * 1e8);
        core.setPosition(address(legP), uint16(PERP), -int64(b.short_ * 100));
        if (b.loan8 == 0 && b.cash8 == 0) core.setBorrowLendEmpty(address(legP), USDC);
        else core.setBorrowLend(address(legP), USDC, b.loan8, b.cash8);
        core.setMargin(0, address(legP), b.av, 0, 0);
    }

    /// Delivers every queued message (never a burn), including those sent while delivering.
    function _messages() internal {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        for (uint256 i; i < t.itemCount(); ++i) {
            MockTransmitter.Item memory it = t.item(i);
            if (!it.isBurn && !it.delivered) relayAt(i);
        }
    }

    /// Completes, at `member`'s chain and by `member`, every burn to it not yet minted: the member counts
    /// what arrives.
    function _mintAt(address member) internal {
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        uint32 back = domain;
        for (uint256 i; i < mm.burnCount(); ++i) {
            MockTokenMessenger.Burn memory b = mm.burn(i);
            if (minted[i] || address(uint160(uint256(b.mintRecipient))) != member) continue;
            minted[i] = true;
            on(b.destinationDomain);
            bytes memory message = _mintMessage(b, i);
            if (member == address(hubP)) IHubUnwind(address(hubP)).receiveMint(message, "");
            else IHyperliquidPortfolioMarginLegMargin(member).receiveMint(message, "");
        }
        on(back);
    }

    /// A CCTP V2 burn message for burn `i`: a 148-byte header, then BurnMessageV2.
    function _mintMessage(MockTokenMessenger.Burn memory b, uint256 i) internal pure returns (bytes memory) {
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                b.sourceDomain,
                b.destinationDomain,
                bytes32(1_000_000 + i),
                bytes32(uint256(uint160(MESSENGER))),
                bytes32(uint256(uint160(MESSENGER))),
                b.destinationCaller,
                uint32(1000),
                uint32(1000)
            ),
            abi.encodePacked(
                uint32(1),
                bytes32(uint256(uint160(USDC_ARBITRUM))),
                b.mintRecipient,
                b.amount,
                bytes32(uint256(uint160(b.from))),
                b.feeExecuted,
                b.feeExecuted,
                uint256(0)
            )
        );
    }

    /// A fresh HYPE / USD round at the pin, now.
    function _pin() internal returns (uint80 id) {
        id = hypeUsd.id(1, ++feedRound);
        hypeUsd.push(id, PIN, block.timestamp);
    }

    function _rounds(uint80 id) internal pure returns (uint80[] memory r) {
        r = new uint80[](1);
        r[0] = id;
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
}
