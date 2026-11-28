// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {GasBar} from "./fixtures/GasBar.sol";
import {PortfolioMarginUnwindWorld} from "./fixtures/PortfolioMarginUnwindWorld.sol";
import {MockTransmitter} from "./mocks/Mocks.sol";
import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperliquidPortfolioMarginLegUnwind} from "../src/HyperliquidPortfolioMarginLegUnwind.sol";
import {HyperliquidPortfolioMarginLegState} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {PortfolioMarginRatio} from "../src/lib/PortfolioMarginRatio.sol";

/// The leg's owner module's signed run, as anyone relays the owner's messages.
interface ILegOwnerSignedPortfolioMargin {
    function recordRun(OwnerMessages.Run calldata r, bytes32 configHash, bytes calldata sig) external;
}

/*
 * Every call at the portfolio-margin leg on HyperEVM within the gas bar, as `ExitSmallBlockTest` holds
 * the Hyperliquid leg's: at most half of HyperEVM's small block (1,500,000 gas), each call measured from
 * cold as one transaction on CoreWriter's real code, at its worst case (the account's books read in
 * full, every action in flight counted, every capped read spending its whole allowance, the leg's own
 * reads of itself at their fixed 150,000), then with every capped HyperCore read refused and with every
 * one answered at its cap. The figures are a MOCK's (HyperCore's precompiles are this world's stubs) and
 * go to `snapshots/exit.json`, named `mock_portfolio_margin_`. They are written with the Hyperliquid leg's figures:
 * forge rewrites a group's file whole from the tests that ran, so run this contract with
 * `ExitSmallBlockTest`.
 */
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ExitPortfolioMarginSmallBlockTest is PortfolioMarginUnwindWorld {
    /// The account as a test books it: HYPE supplied and the short (whole HYPE), the USDC loan and the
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
        _realCoreWriter();
        MockTransmitter(TRANSMITTER).setMetered(true);
        _hogRegistry(address(reg));
        _hogLeg(address(portfolioMarginImpl));
    }

    /// A call at the leg by a stranger, measured against the bar.
    function _measure(string memory name, bytes memory data) internal {
        _need("exit", string.concat("mock_portfolio_margin_", name), STRANGER, address(legP), data, 0);
    }

    /// A call at the leg by the execution key, measured against the bar.
    function _asKey(string memory name, bytes memory data) internal {
        _need("exit", string.concat("mock_portfolio_margin_", name), _key(), address(legP), data, 0);
    }

    // ── the key's calls ──────────────────────────────────────────────────────────────────────────────

    /// The money in, the switch to portfolio margin, the bootstrap's short, then the orders on a book with
    /// every half in flight (a loan, and a loan-free one), a reduction, the withdrawal.
    function test_portfolioMarginKeyCallsFitSmallBlocks() public {
        _usdcP().mint(address(legP), 100e6);
        _asKey("to_core", abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.toCore, (100e6)));
        // HyperCore's clock is read plainly (every other read of the call is capped)
        _readsRefusedGoOn("to_core");

        _measure("enable_portfolio_margin", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.enablePortfolioMargin, ()));
        _readsRefusedGoOn("enable_portfolio_margin");

        // the bootstrap's short, sent while the perp account reads no value
        _asKey("order_bootstrap", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (false, false, 26e6, false, ++cloid)));
        // the fingerprint is read before the short is sent: unread, none is sent
        _readsRefusedFailClosed("order_bootstrap", HyperCore.PrecompileFailed.selector);
        core.setPosition(address(legP), uint16(PERP), -26);
        // the next order reads the fingerprint
        _order(false, true, 1, true);
        _settle();

        // growth on a book with a loan and all four halves in flight
        uint256 seen = vm.snapshotState();
        Book memory b = Book(1_000, 1_000, 0, 0, 0);
        b.loan8 = _loanFor(b, 6_000, PX, SPOT_PX);
        _book(b);
        _fourInFlight();
        _asKey("order_growth_loan", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, true, 100e6, false, ++cloid)));
        // growth on a read that fails is refused
        _readsRefusedFailClosed("order_growth_loan", HyperCore.PrecompileFailed.selector);
        vm.revertToState(seen);

        // growth on a loan-free book with all four halves in flight
        _book(Book(1_000, 1_000, 0, 1_000_000e8, 0));
        _fourInFlight();
        _asKey("order_growth_free", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, true, 100e6, false, ++cloid)));
        _readsRefusedFailClosed("order_growth_free", HyperCore.PrecompileFailed.selector);
        vm.revertToState(seen);

        // the protective reductions: a buyback of the short and a sale of the spot, with a loan
        b.loan8 = 20_000e8;
        _book(b);
        _order(true, true, 100, false);
        _order(false, true, 100, true);
        _asKey("order_buyback", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (false, true, 100e6, true, ++cloid)));
        // the order's price band needs the mark and the oracle: with none read, no order is sent
        _readsRefusedFailClosed("order_buyback", HyperCore.PrecompileFailed.selector);
        _asKey("order_sale", abi.encodeCall(IHyperliquidPortfolioMarginLegRoute.order, (true, false, 100e6, false, ++cloid)));
        _readsRefusedFailClosed("order_sale", HyperCore.PrecompileFailed.selector);
        vm.revertToState(seen);

        // the withdrawal with exposure (every ratio read), and an exposure-free one
        _settle();
        _book(Book(100, 100, 0, 2_000e8, 0));
        _asKey("withdraw", abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.withdraw, (100e8)));
        _readsRefusedFailClosed("withdraw", HyperCore.PrecompileFailed.selector);
        vm.revertToState(seen);
        core.setPosition(address(legP), uint16(PERP), 0);
        core.setBorrowLend(address(legP), USDC, 0, 1_000e8);
        core.setBorrowLendEmpty(address(legP), HYPE);
        _asKey("withdraw_free", abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.withdraw, (100e8)));
        _readsRefusedFailClosed("withdraw_free", HyperCore.PrecompileFailed.selector);
    }

    // ── the unwind and the reports ───────────────────────────────────────────────────────────────────

    /// Each branch of a step, the switch back, the home move, the reports.
    function test_portfolioMarginUnwindCallsFitSmallBlocks() public {
        _portfolioMarginOn();
        _stopped();
        uint256 stopped = vm.snapshotState();

        _play(Sim(400e8, 40_000, -4_000e8));
        _measure("unwind_step_buyback", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("unwind_step_buyback");
        assertEq(lastActions, 1, "the buyback");
        vm.revertToState(stopped);

        _play(Sim(400e8, 100, -4_000e8));
        _measure("unwind_step_sale", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("unwind_step_sale");
        assertEq(lastActions, 1, "the sale");
        vm.revertToState(stopped);

        _play(Sim(1e6, 0, 4_000e8));
        _measure("unwind_step_withdrawal", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("unwind_step_withdrawal");
        assertEq(lastActions, 1, "the cash out");
        vm.revertToState(stopped);

        // flat and settled: the switch back, by the step and by its own call
        _play(Sim(1e6, 0, 0));
        _settle();
        uint256 flat = vm.snapshotState();
        _measure("unwind_step_switch", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("unwind_step_switch");
        assertEq(lastActions, 1, "the switch back");
        vm.revertToState(flat);
        _measure("exit_standard", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.exitStandard, ()));
        _readsRefusedFailClosed("exit_standard", HyperliquidPortfolioMarginLegUnwind.NotFlat.selector);
        assertEq(lastActions, 1, "the switch back");

        // the switch applied: the last step brings HyperEVM's USDC home and ends the unwind
        core.setBorrowLendEmpty(address(legP), USDC);
        _switchApplied(1e6);
        _settle();
        _usdcP().mint(address(legP), 1_000e6);
        uint256 switched = vm.snapshotState();
        _measure("unwind_step_home", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("unwind_step_home");
        vm.revertToState(switched);
        _measure("send_home", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.sendHome, ()));
        _readsRefusedGoOn("send_home");
        // a reading with a part read as zero would mislead the hub: none is sent
        _measure("report", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.report, ()));
        _readsRefusedFailClosed("report", HyperCore.PrecompileFailed.selector);
    }

    /// The report by the key while the leg runs, the Circle mint, the escape hatch, the owner's Stop.
    function test_portfolioMarginOtherCallsFitSmallBlocks() public {
        _portfolioMarginOn();
        _play(Sim(10e8, 1_000, 300e8));
        uint256 running = vm.snapshotState();
        _asKey("report_running", abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.report, ()));
        _readsRefusedFailClosed("report_running", HyperCore.PrecompileFailed.selector);
        vm.revertToState(running);

        _measure("receive_mint", abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.receiveMint, (_outsideMint(50e6), "")));
        _readsRefusedGoOn("receive_mint");
        vm.revertToState(running);

        reg.setStopped(GROUP, true);
        _measure("stop_stopped", abi.encodeCall(IHubUnwind.stopStopped, ()));
        _readsRefusedGoOn("stop_stopped");
        vm.revertToState(running);

        _measure("owner_stop", _ownerStopData());
        _readsRefusedGoOn("owner_stop");
    }

    /// The owner's signed Run, whose admission reads the account's flatness through the leg's own
    /// `runAdmissible` at its fixed 150,000, every read at its cap (a reduction of each leg on record, so
    /// HyperCore's clock is read).
    function test_portfolioMarginRunAdmissionFitsTheSelfRead() public {
        _portfolioMarginOn();
        _play(Sim(0, 0, 100e8));
        _order(true, false, 0, false);
        _settle();
        (uint64 recorded,,,,,,) = legP.control();
        _measure("record_run", _recordRunData());
        // a Run is admitted only on a leg read flat: a refused summary is not flat
        _readsRefusedFailClosed("record_run", MemberState.RunNotAdmitted.selector);
        (uint64 after_,,,,,,) = legP.control();
        assertEq(after_, recorded + 1, "the run recorded");
    }

    /// The local exit with DLTX gone, every balance to pay or send, a move and an order on record.
    function test_portfolioMarginLocalExitFitsSmallBlocks() public {
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegMargin(address(legP)).toCore(100e6);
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
        _measure("local_exit", abi.encodeCall(IHyperliquidPortfolioMarginLegMargin.localExit, ()));
        // the exit's gate: a leg not read flat and settled is not exited
        _readsRefusedFailClosed("local_exit", MemberState.NotAllowed.selector);
        assertEq(lastActions, 6, "margin to spot, five tokens sent");
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// A spot buy, a short sale, a spot sale and a buyback in flight, each of a hundred steps.
    function _fourInFlight() internal {
        _order(true, true, 100, false);
        _order(false, false, 100, false);
        _order(true, false, 100, false);
        _order(false, true, 100, true);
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

    /// The owner's signature over `structHash`, as the owner's wallet gives it.
    function _ownerSig(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    /// The owner's signed Stop naming the leg at its recorded run and count of stops, an hour's deadline.
    function _ownerStopData() internal view returns (bytes memory) {
        (uint64 run,,,,,, uint64 stops) = legP.control();
        KernelMessages.Stop memory m;
        m.items = new KernelMessages.StopItem[](1);
        m.items[0] = KernelMessages.StopItem(chainIdOf(Domains.HYPEREVM), address(legP), run, stops, 0);
        m.deadline = vm.getBlockTimestamp() + 1 hours;
        return abi.encodeCall(Kernel.ownerStopSigned, (m, _ownerSig(KernelMessages.hash(m))));
    }

    /// The owner's signed Run of the leg's next run, in the group, naming the leg alone.
    function _recordRunData() internal view returns (bytes memory) {
        (uint64 run,,,,,,) = legP.control();
        OwnerMessages.Run memory m = _runOf(address(hubP), run + 1, GROUP);
        return abi.encodeCall(ILegOwnerSignedPortfolioMargin.recordRun, (m, bytes32(0), _ownerSig(OwnerMessages.hash(m))));
    }

    /// A CCTP V2 mint of `amount` to the leg from a burn on Arbitrum by no member.
    function _outsideMint(uint256 amount) internal view returns (bytes memory) {
        bytes32 self = bytes32(uint256(uint160(address(legP))));
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                Domains.ARBITRUM,
                Domains.HYPEREVM,
                bytes32(uint256(79)),
                messenger,
                messenger,
                self,
                uint32(2000),
                uint32(2000)
            ),
            abi.encodePacked(
                uint32(1),
                bytes32(uint256(uint160(USDC_ARBITRUM))),
                self,
                amount,
                bytes32(uint256(0xBAD)),
                uint256(0),
                uint256(0),
                uint256(0)
            )
        );
    }
}
