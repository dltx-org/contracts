// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHyperliquidPortfolioMarginLegUnwind} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {PortfolioMarginUnwindWorld} from "./fixtures/PortfolioMarginUnwindWorld.sol";

/// The unwind module's calls from cold on HyperEVM's real CoreWriter, every read at its cap (or refused),
/// each within half HyperEVM's small block.
/// forge-config: default.evm_version = "cancun"
contract HyperliquidPortfolioMarginLegUnwindGasTest is PortfolioMarginUnwindWorld {
    // ── gas: from cold, the real CoreWriter, every read at its cap ───────────────────────────────────

    function test_gasBuybackStep() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(400e8, 40_000, -4_000e8));
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
        assertEq(rawActions, 1);
    }

    function test_gasSaleStep() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(400e8, 100, -4_000e8));
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
        assertEq(rawActions, 1);
    }

    function test_gasWithdrawalStep() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(1e6, 0, 4_000e8));
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
        assertEq(rawActions, 1);
    }

    /// The step home that ends the unwind: its settled check read at cap too.
    function test_gasHomeStepEndingTheUnwind() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(1e6, 0, 0));
        core.setBorrowLendEmpty(address(legP), USDC);
        _settle();
        _u().exitStandard();
        _switchApplied(1e6);
        _settle();
        _usdcP().mint(address(legP), 1_000e6);
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
        assertEq(rawActions, 0);
        assertFalse(_u().status().unwinding, "settled");
    }

    /// The unwind's own switch back: flat and settled read at cap, then the switch.
    function test_gasSwitchStep() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(1e6, 0, 0));
        _settle();
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
        assertEq(rawActions, 1);
        assertTrue(_exited());
    }

    function test_gasStepWithEveryReadRefused() public {
        _portfolioMarginOn();
        _stopped();
        _refuseAll(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.unwindStep, ()), true), BAR);
    }

    function test_gasExitStandardAndReport() public {
        _portfolioMarginOn();
        _stopped();
        _play(Sim(1e6, 0, 0));
        _settle();
        portfolioMargin.setAtCap(true);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.exitStandard, ()), true), BAR);
        assertEq(rawActions, 1);
        assertLe(_coldGas(address(0xBEEF), abi.encodeCall(IHyperliquidPortfolioMarginLegUnwind.report, ()), true), BAR);
    }

    /// The run's admission, every read answering at its cap and a reduction of each leg on record (so
    /// HyperCore's clock is read): the owner's next Run, relayed to the leg, is recorded, so the leg's read
    /// of itself (`runAdmissible`, at its fixed 150,000) answered true. A standalone call is no measure:
    /// it reads the kernel's slots cold, which the leg's own read never does.
    function test_runAdmissibleWithinTheSelfReadAtCap() public {
        _portfolioMarginOn();
        _play(Sim(0, 0, 100e8));
        _order(true, false, 0, false);
        _settle();
        (uint64 e,,,,,,) = legP.control();
        portfolioMargin.setAtCap(true);
        _runAtLink(address(hubP), 0, e + 1, GROUP);
        (uint64 after_,,,,,,) = legP.control();
        assertEq(after_, e + 1, "admitted at cap");
    }
}
