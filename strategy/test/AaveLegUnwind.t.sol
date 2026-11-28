// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {AaveWorld, Market} from "./fixtures/AaveWorld.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {HostilePeggedSource, PeggedSource} from "./mocks/MockPeggedSource.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../src/Hub.sol";
import {HubReportStore} from "../src/HubState.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubOwner, IHubUnwind} from "../src/interfaces/IHub.sol";
import {LegReport, LegStatus} from "../src/lib/StrategyMessages.sol";
import {Assets, Holding, MemberTypes, Profile, Section} from "../src/Types.sol";

/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCoolU {
    function cool(address target) external;
}

/*
 * The AAVE V3 leg's unwind: anyone drives it once the leg is stopped, it repays first (the leg's USDC,
 * its aUSDC, its collateral through the receiver within the band, else by sales within the band), brings
 * the collateral home as USDC and keeps only what still repays the debt; its readings (`owed`, `status`,
 * `holdings`) and its report, and the end of the unwind once nothing but dust remains.
 */
contract AaveLegUnwindTest is AaveWorld {
    uint256 internal constant STATUS_GAS = 150_000;
    uint256 internal constant HUB_GAS = 500_000;

    function u(AaveV3Leg l) internal pure returns (IAaveLegUnwind) {
        return IAaveLegUnwind(address(l));
    }

    function usdcE() internal pure returns (MockERC20) {
        return MockERC20(USDC_ETHEREUM);
    }

    function usdcA() internal pure returns (MockERC20) {
        return MockERC20(USDC_ARBITRUM);
    }

    function _withHeadroom(uint256 debt) internal pure returns (uint256) {
        return debt + debt * 10 / 10_000 + 1e6;
    }

    /// The money namespace's `opCount` (word 13: `reportSeq`, then `opCount`).
    function _ops(address l) internal view returns (uint64) {
        return uint64(uint256(vm.load(l, bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    function _flags(AaveV3Leg l) internal view returns (bool revoked, bool unwinding) {
        (,,, revoked, unwinding,,) = l.control();
    }

    function _sentHome(AaveV3Leg l) internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = l.counters();
        return sentTo[0];
    }

    /// The owner stops hubE: legE, beside it, stops with it.
    function _stopE() internal {
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
    }

    /// The owner stops hubA: its STOP reaches legA on Arbitrum.
    function _stopA() internal {
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubA));
        relayAll();
    }

    /// legE runs with 1 WETH supplied and `debt` USDC owed, holding no USDC.
    function _positionE(uint256 debt) internal {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.prank(_key());
        legE.supply(1e18);
        if (debt > 0) eth.aave.setDebt(address(legE), USDC_ETHEREUM, debt);
    }

    function _step(AaveV3Leg l) internal {
        vm.prank(STRANGER);
        u(l).unwindStep(0, 0);
    }

    // ── who drives it ────────────────────────────────────────────────────────────────────────────────

    function test_anyoneDrivesTheUnwindOnlyOnceStopped() public {
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).unwindStep(0, 0);
        _positionE(0);
        // a run going: neither the key nor a stranger
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).unwindStep(0, 0);
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).unwindStep(0, 0);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).sendHome();
        // the unwind's own parts are the leg's alone, in every state
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).unwindPart(7, 0);
        _stopE();
        _step(legE);
        assertEq(eth.aWeth.balanceOf(address(legE)), 0, "the collateral came home");
        assertEq(_sentHome(legE), 2_500e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legE).unwindPart(7, 0);
        // the implementation and the module never run on their own
        vm.expectRevert(MemberState.NotAllowed.selector);
        IAaveLegUnwind(address(eth.unwindResidue)).unwindStep(0, 0);
        vm.expectRevert();
        IAaveLegUnwind(address(eth.impl)).unwindStep(0, 0);
    }

    // ── the unwind's parts ───────────────────────────────────────────────────────────────────────────

    function test_theUnwindRepaysWithCollateralThenSellsWithinTheBand() public {
        _positionE(500e6);
        _stopE();
        // the pool 0.6 % under AAVE's price: beyond the band (min(50, 100 − 5) bp), nothing moves
        _atOracle(eth, 60);
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 500e6, "no repay while the pool is beyond the band");
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18);
        (, bool unwinding) = _flags(legE);
        assertTrue(unwinding);
        // at AAVE's price: the debt repaid through the receiver, the rest withdrawn, sold and sent home
        _atOracle(eth, 0);
        vm.expectEmit(address(legE));
        emit AaveV3LegState.RepaidWithCollateral(500e6, 0.2e18, 0);
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0, "debt 0");
        assertEq(eth.aWeth.balanceOf(address(legE)), 0);
        assertEq(eth.weth.balanceOf(address(legE)), 0, "the asset sold");
        assertEq(usdcE().balanceOf(address(legE)), 0);
        assertEq(_sentHome(legE), 2_000e6, "0.8 WETH at 2,500 USD, home");
        // the sale's limit is the band's: never past AAVE's price less 50 bp
        uint160 limit = eth.pool.lastLimit();
        (uint160 lo, uint160 hi) = address(eth.weth) < USDC_ETHEREUM
            ? (_limit(eth, ETH_PRICE, 51), _limit(eth, ETH_PRICE, 49))
            : (_limit(eth, ETH_PRICE, 49), _limit(eth, ETH_PRICE, 51));
        assertTrue(limit > lo && limit < hi, "the band's limit");
    }

    function test_theUnwindKeepsWhatRepaysTheDebt() public {
        _run(hubE);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 500e6);
        usdcE().mint(address(legE), 800e6);
        eth.aave.setRepayRefused(true);
        _stopE();
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 500e6, "the pool refused the repay");
        assertEq(_sentHome(legE), 800e6 - _withHeadroom(500e6), "only what the debt does not need");
        assertEq(usdcE().balanceOf(address(legE)), _withHeadroom(500e6));
        assertEq(u(legE).owed(), 0, "it holds what repays its debt");
        // the pool takes the repay again: the next step repays and sends the rest
        eth.aave.setRepayRefused(false);
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0);
        assertEq(usdcE().balanceOf(address(legE)), 0);
        assertEq(_sentHome(legE), 300e6);
    }

    function test_theUnwindRepaysFromItsATokens() public {
        _run(hubE);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 500e6);
        eth.aUsdc.mint(address(legE), 700e6);
        _stopE();
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0);
        assertEq(eth.aUsdc.balanceOf(address(legE)), 0, "the rest withdrawn");
        assertEq(_sentHome(legE), 200e6);
    }

    /// The receiver's price beyond the bound: its part fails, logged, and the fallback repays by a sale
    /// within the band.
    function test_theFallbackRepaysBySaleWhenTheReceiverFails() public {
        _positionE(500e6);
        eth.aave.setReceiverPremiumBp(300);
        _stopE();
        vm.recordLogs();
        _step(legE);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0, "repaid by the sale");
        assertEq(eth.aWeth.balanceOf(address(legE)), 0);
        assertEq(usdcE().balanceOf(address(legE)), 0);
        assertEq(_sentHome(legE), 2_000e6, "2,500 USD of WETH less the 500 USD debt");
        bool failed;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == AaveV3LegState.UnwindPartFailed.selector) {
                (uint8 part,) = abi.decode(logs[i].data, (uint8, bytes));
                if (part == 3) failed = true;
            }
        }
        assertTrue(failed, "part 3 logged as failed");
    }

    /// The fallback's withdrawal is held to what AAVE lets go above the debt and to what the reserve holds.
    function test_theFallbackWithdrawsOnlyWhatIsReleasable() public {
        _positionE(500e6);
        eth.aave.setReceiverPremiumBp(300);
        eth.aave.setLiquidity(address(eth.weth), 0.1e18);
        _stopE();
        _step(legE);
        // 0.1 WETH sold for 250 USDC, repaid; nothing more withdrawn while debt remains
        assertEq(eth.vDebt.balanceOf(address(legE)), 250e6);
        assertEq(eth.aWeth.balanceOf(address(legE)), 0.9e18);
        assertEq(_sentHome(legE), 0);
        assertEq(u(legE).owed(), _withHeadroom(250e6));
    }

    function test_theUnwindSellsTheRewardOnArbitrum() public {
        _run(hubA);
        _stopA();
        on(Domains.ARBITRUM);
        arb.mint(address(legA), 4e18);
        arbm.aave.setCollateralOn(address(legA), address(arb), true);
        _step(legA);
        assertEq(arb.balanceOf(address(legA)), 0, "the reward sold");
        assertEq(_sentHome(legA), 2e6, "its USDC burnt home");
        assertEq(usdcA().balanceOf(address(legA)), 0);
        (, bool unwinding) = _flags(legA);
        assertFalse(unwinding);
        on(Domains.ETHEREUM);
    }

    // ── quarantine ───────────────────────────────────────────────────────────────────────────────────

    /// A stranger's 10 ARB at the stopped leg, its pool beyond the band: no step can sell it. It holds the
    /// unwind open until the unwind attempted it three times over a day, its balance never lower; then it
    /// is quarantined (the leg settles, its status says so). Once its pool is back, anyone sells it.
    function test_anUnsellableRewardIsQuarantinedAfterADayOfAttempts() public {
        _run(hubA);
        _stopA();
        on(Domains.ARBITRUM);
        arb.mint(address(legA), 10e18);
        _arbAtFeed(200); // 2 % under its feed: beyond the unwind's band
        _step(legA);
        assertFalse(u(legA).status().settled, "one attempt");
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        _step(legA);
        _step(legA);
        assertFalse(u(legA).status().settled, "three attempts, but over 12 hours");
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        vm.expectEmit(address(legA));
        emit MemberState.Unwound(2);
        _step(legA);
        LegStatus memory s = u(legA).status();
        assertTrue(s.settled && s.quarantined, "a day of attempts: quarantined");
        assertEq(arb.balanceOf(address(legA)), 10e18, "still the leg's");
        // the pool comes back: anyone sells it, and nothing is quarantined any more
        _arbAtFeed(0);
        _step(legA);
        assertEq(arb.balanceOf(address(legA)), 0, "sold later");
        s = u(legA).status();
        assertTrue(s.settled);
        assertFalse(s.quarantined);
        on(Domains.ETHEREUM);
    }

    /// The asset and aUSDC beside the hub, their reserves without liquidity: after a day of attempts both
    /// are quarantined, the leg settles, and the unwind ends with the residue where it is. Once
    /// the owner allows the leg again it runs: nothing reads quarantined while the key may act.
    function test_aStuckAssetAndAUsdcAreQuarantinedAndTheUnwindEnds() public {
        _positionE(0);
        eth.aUsdc.mint(address(legE), 50e6);
        eth.aave.setLiquidity(address(eth.weth), 0);
        eth.aave.setLiquidity(USDC_ETHEREUM, 0);
        _stopE();
        for (uint256 i; i < 3; ++i) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            _step(legE);
        }
        LegStatus memory s = u(legE).status();
        assertTrue(s.settled && s.quarantined);
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18);
        assertEq(eth.aUsdc.balanceOf(address(legE)), 50e6);
        vm.prank(STRANGER);
        IHubUnwind(address(hubE)).unwindStep();
        (,,, bool revoked, bool unwinding,,) = hubE.control();
        assertTrue(revoked && !unwinding, "ended, like any residue");
        _allowHere(address(hubE));
        s = u(legE).status();
        assertFalse(s.settled || s.quarantined, "running: its holdings are its own again");
    }

    /// A residue that moves in part counts its attempts afresh: two attempts a day apart with a partial
    /// withdrawal between them are not a day of attempts at an unchanged balance, and the step that moved
    /// it is no failed attempt.
    function test_aResidueThatMovesInPartCountsAfresh() public {
        _positionE(0);
        eth.aave.setLiquidity(address(eth.weth), 0);
        _stopE();
        _step(legE);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        eth.aave.setLiquidity(address(eth.weth), 0.4e18);
        _step(legE); // 0.4 WETH withdrawn and sold
        eth.aave.setLiquidity(address(eth.weth), 0);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        _step(legE);
        _step(legE);
        assertEq(eth.aWeth.balanceOf(address(legE)), 0.6e18);
        assertFalse(u(legE).status().settled, "two attempts since the move");
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        _step(legE);
        assertFalse(u(legE).status().settled, "three attempts since the move, over 12 hours only");
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        _prices();
        _step(legE);
        assertTrue(u(legE).status().quarantined);
    }

    /// Sellable collateral is never quarantined by steps that offer 1 wei of it, the wei put back after
    /// each: a sale of part of a residue is no attempt at it, and a step that moves some of it starts its
    /// evidence afresh. The next whole step sells it.
    function test_aStepOfOneWeiIsNoAttemptAtTheCollateral() public {
        _positionE(0);
        _stopE();
        for (uint256 i; i < 4; ++i) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            vm.prank(STRANGER);
            u(legE).unwindStep(0, 1);
            eth.weth.mint(address(legE), 1);
        }
        LegStatus memory s = u(legE).status();
        assertFalse(s.settled || s.quarantined, "liquid collateral: never quarantined");
        assertEq(eth.weth.balanceOf(address(legE)), 1e18);
        _step(legE);
        assertEq(eth.weth.balanceOf(address(legE)), 0, "the whole step sells it");
        assertTrue(u(legE).status().settled);
    }

    function _starvedStep() internal {
        IAaveLegUnwind leg = u(legE);
        vm.prank(STRANGER);
        leg.unwindStep{gas: 1_000_000}(0, 0);
    }

    /// A step short of the gas its parts need fails them for the gas alone: no attempt at any residue.
    function test_aStepShortOfGasIsNoAttempt() public {
        _positionE(0);
        eth.aave.setLiquidity(address(eth.weth), 0);
        _stopE();
        for (uint256 i; i < 3; ++i) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            _starvedStep();
        }
        assertFalse(u(legE).status().settled, "starved steps: no evidence");
    }

    // ── what the hub reads ───────────────────────────────────────────────────────────────────────────

    function test_owedIsWhatTheHubMustRoute() public {
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 1_000e6);
        usdcE().mint(address(legE), 400e6);
        assertEq(u(legE).owed(), _withHeadroom(1_000e6) - 400e6);
        // its aUSDC repays too
        eth.aUsdc.mint(address(legE), 100e6);
        assertEq(u(legE).owed(), _withHeadroom(1_000e6) - 500e6);
        // as much as the debt: nothing owed
        usdcE().mint(address(legE), 500e6);
        assertEq(u(legE).owed(), 0);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        assertEq(u(legE).owed(), 0);
        // the report's figure is the same
        assertEq(u(legE).status().owed, u(legE).owed());
    }

    /// What the hub routed and landed is not asked for again while the pool refuses the repay.
    function test_aDebtTheHubPaidIsNotRoutedAgain() public {
        _run(hubE);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 500e6);
        eth.aave.setRepayRefused(true);
        _stopE();
        assertEq(u(legE).owed(), _withHeadroom(500e6));
        vm.prank(STRANGER);
        IHubUnwind(address(hubE)).unwindStep();
        (, uint256[4] memory received,) = legE.counters();
        assertEq(received[0], _withHeadroom(500e6), "routed once");
        assertEq(u(legE).owed(), 0);
        _step(legE);
        assertEq(usdcE().balanceOf(address(legE)), _withHeadroom(500e6), "kept for the debt");
        // more money at the hub: nothing more goes to the leg
        usdcE().mint(address(hubE), 100e6);
        vm.prank(STRANGER);
        IHubUnwind(address(hubE)).unwindStep();
        (, received,) = legE.counters();
        assertEq(received[0], _withHeadroom(500e6), "not routed again");
    }

    function test_settledOnlyWhenEverythingIsHomeAndDustRemains() public {
        _run(hubE);
        _stopE();
        LegStatus memory s = u(legE).status();
        assertTrue(s.settled, "holding nothing");
        assertFalse(s.quarantined);
        assertTrue(s.revoked && s.unwinding);
        assertEq(s.runEpoch, 2);
        // 1 wei of debt
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 1);
        assertFalse(u(legE).status().settled);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        // collateral worth 0.009 USD (3.6e12 wei at 2,500 USD): dust
        eth.aWeth.mint(address(legE), 3.6e12);
        assertTrue(u(legE).status().settled);
        // idle and supplied together worth 0.011 USD
        eth.weth.mint(address(legE), 0.8e12);
        assertFalse(u(legE).status().settled);
        eth.weth.burn(address(legE), 0.8e12);
        // 0.009 USDC is dust, 0.02 is not; the same for aUSDC
        usdcE().mint(address(legE), 9_000);
        assertTrue(u(legE).status().settled);
        usdcE().mint(address(legE), 11_000);
        assertFalse(u(legE).status().settled);
        usdcE().burn(address(legE), 20_000);
        eth.aUsdc.mint(address(legE), 20_000);
        assertFalse(u(legE).status().settled);
        eth.aUsdc.burn(address(legE), 20_000);
        assertTrue(u(legE).status().settled);
        // a reward held above its dust (0.01 ARB), on the market that has one
        _run(hubA);
        _stopA();
        on(Domains.ARBITRUM);
        assertTrue(u(legA).status().settled);
        arb.mint(address(legA), 0.009e18);
        assertTrue(u(legA).status().settled);
        aArb.mint(address(legA), 0.002e18);
        assertFalse(u(legA).status().settled, "idle and supplied together");
        on(Domains.ETHEREUM);
    }

    function test_theLegsUnwindingClearsItselfAtSettlement() public {
        _positionE(0);
        _stopE();
        _atOracle(eth, 60);
        vm.recordLogs();
        _step(legE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != MemberState.Unwound.selector, "not settled: no end");
        }
        (bool revoked, bool unwinding) = _flags(legE);
        assertTrue(revoked && unwinding);
        _atOracle(eth, 0);
        vm.expectEmit(address(legE));
        emit MemberState.Unwound(2);
        _step(legE);
        (revoked, unwinding) = _flags(legE);
        assertTrue(revoked, "the key stays out");
        assertFalse(unwinding, "the unwind cleared itself");
        assertTrue(u(legE).status().settled);
        // the hub's own unwind ends on it, and leaves the leg's ended
        vm.prank(STRANGER);
        IHubUnwind(address(hubE)).unwindStep();
        assertTrue(hubE.settled());
        (revoked, unwinding) = _flags(legE);
        assertTrue(revoked);
        assertFalse(unwinding, "the hub's end does not start the leg's unwind again");
        // the owner allows execution and adds capital for a new run: the key acts at once, nobody stepping the leg
        _allowHere(address(hubE));
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.prank(_key());
        legE.supply(1e18);
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18);
    }

    // ── the unwind's bounds ──────────────────────────────────────────────────────────────────────────

    /// The parts that failed in the recorded logs (bit `p` for part `p`), and part `p`'s reason.
    function _failed(Vm.Log[] memory logs) internal pure returns (uint256 mask) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != AaveV3LegState.UnwindPartFailed.selector) continue;
            (uint8 part,) = abi.decode(logs[i].data, (uint8, bytes));
            mask |= 1 << part;
        }
    }

    function _reason(Vm.Log[] memory logs, uint8 p) internal pure returns (bytes memory reason) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != AaveV3LegState.UnwindPartFailed.selector) continue;
            (uint8 part, bytes memory r) = abi.decode(logs[i].data, (uint8, bytes));
            if (part == p) return r;
        }
    }

    function _emitted(Vm.Log[] memory logs, bytes32 topic) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) return true;
        }
        return false;
    }

    /// The fallback's withdrawal is held to what AAVE lets go: the liquidation-weighted collateral above
    /// the debt, less 1 %.
    function test_theFallbackIsHeldToWhatAaveLetsGo() public {
        _positionE(2_000e6);
        eth.aave.setReceiverPremiumBp(300);
        // 2,500 USD of collateral at 85 % is 2,125 against a debt of 2,000: 123.75 USD free, 0.0495 WETH
        eth.aave.setLiquidationThreshold(8_500);
        _stopE();
        _step(legE);
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18 - 0.0495e18);
        assertEq(eth.vDebt.balanceOf(address(legE)), 2_000e6 - 123.75e6);
        assertEq(_sentHome(legE), 0);
    }

    /// A fallback that would leave the health factor lower fails whole.
    function test_theFallbackNeverLowersTheHealthFactor() public {
        _positionE(500e6);
        eth.aave.setReceiverPremiumBp(300);
        eth.aave.setHealthAfterWithdraw(1.5e18);
        _stopE();
        vm.recordLogs();
        _step(legE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_reason(logs, 4), abi.encodeWithSelector(AaveV3LegState.HealthFell.selector));
        assertEq(eth.vDebt.balanceOf(address(legE)), 500e6, "nothing repaid");
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18, "nothing withdrawn");
    }

    /// The receiver's repay is undone when its swap leaves the pool beyond the band; the fallback then
    /// repays by a sale within it. On both markets: WETH is the pool's token0 on Ethereum's, token1 on
    /// Arbitrum's.
    function test_theReceiversRepayIsUndoneWhenItCrossesTheBand() public {
        assertTrue(address(eth.weth) < USDC_ETHEREUM && address(arbm.weth) > USDC_ARBITRUM, "both orders");
        _crossed(false);
        _crossed(true);
    }

    function _crossed(bool onArbitrum) internal {
        Market storage mk = onArbitrum ? arbm : eth;
        AaveV3Leg l = _positioned(onArbitrum, 500e6);
        // the receiver's swap leaves the pool 0.6 % under AAVE's price
        mk.aave.setReceiverMoves(address(mk.pool), _limit(mk, ETH_PRICE, 60));
        vm.recordLogs();
        _step(l);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_reason(logs, 3), abi.encodeWithSelector(AaveV3LegState.BandCrossed.selector));
        assertFalse(_emitted(logs, AaveV3LegState.RepaidWithCollateral.selector), "the receiver's repay undone");
        assertEq(mk.vDebt.balanceOf(address(l)), 0, "repaid by the fallback's sale");
        assertEq(_sentHome(l), 2_000e6);
        on(Domains.ETHEREUM);
    }

    /// The asset's sale waits while the pool is beyond the band and sells at the band's limit once it is
    /// not, in both token orders.
    function test_theSaleIsHeldToTheBandInBothOrders() public {
        _sale(false);
        _sale(true);
    }

    function _sale(bool onArbitrum) internal {
        Market storage mk = onArbitrum ? arbm : eth;
        AaveV3Leg l = _positioned(onArbitrum, 0);
        _atOracle(mk, 60);
        _step(l);
        assertEq(mk.aWeth.balanceOf(address(l)), 0, "withdrawn");
        assertEq(mk.weth.balanceOf(address(l)), 1e18, "not sold beyond the band");
        _atOracle(mk, 0);
        _step(l);
        assertEq(mk.weth.balanceOf(address(l)), 0);
        assertEq(_sentHome(l), 2_500e6);
        uint160 limit = mk.pool.lastLimit();
        bool t0 = address(mk.weth) < mk.usdc;
        assertEq(mk.pool.lastZeroForOne(), t0);
        (uint160 lo, uint160 hi) =
            t0 ? (_limit(mk, ETH_PRICE, 51), _limit(mk, ETH_PRICE, 49)) : (_limit(mk, ETH_PRICE, 49), _limit(mk, ETH_PRICE, 51));
        assertTrue(limit > lo && limit < hi, "the band's limit");
        on(Domains.ETHEREUM);
    }

    /// legE or legA running with 1 WETH supplied and `debt` owed, then stopped; the world on its chain.
    function _positioned(bool onArbitrum, uint256 debt) internal returns (AaveV3Leg l) {
        if (!onArbitrum) {
            _positionE(debt);
            _stopE();
            return legE;
        }
        _run(hubA);
        on(Domains.ARBITRUM);
        arbm.weth.mint(address(legA), 1e18);
        vm.prank(_key());
        legA.supply(1e18);
        if (debt > 0) arbm.aave.setDebt(address(legA), USDC_ARBITRUM, debt);
        _stopA();
        on(Domains.ARBITRUM);
        return legA;
    }

    /// With Arbitrum's sequencer down every priced part waits (3, 4, 6), logged; the repays from the leg's
    /// own money and the other parts still run.
    function test_aSequencerDownStallsOnlyThePricedParts() public {
        AaveV3Leg l = _positioned(true, 100e6);
        usdcA().mint(address(l), 30e6);
        arbm.aUsdc.mint(address(l), 20e6);
        arbm.weth.mint(address(l), 0.1e18);
        seqFeed.setStatus(9, 1, vm.getBlockTimestamp());
        vm.recordLogs();
        _step(l);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_failed(logs), (1 << 3) | (1 << 4) | (1 << 6), "parts 3, 4 and 6 only");
        bytes memory stale = abi.encodeWithSelector(AaveV3LegState.StalePrice.selector);
        assertEq(_reason(logs, 3), stale);
        assertEq(_reason(logs, 4), stale);
        assertEq(_reason(logs, 6), stale);
        assertEq(arbm.vDebt.balanceOf(address(l)), 50e6, "parts 1 and 2 repaid 30 and 20");
        assertEq(usdcA().balanceOf(address(l)), 0);
        assertEq(arbm.aUsdc.balanceOf(address(l)), 0);
        assertEq(arbm.weth.balanceOf(address(l)), 0.1e18, "nothing sold");
        on(Domains.ETHEREUM);
    }

    /// A pegged source whose getter burns its gas, or answers a flood of data, fails only the priced
    /// parts (3, 4, 6), each within the read's own gas: the repays from the leg's own money and the
    /// step's bookkeeping still run in a step of 3,000,000 gas, and nothing is sold.
    function test_aHostilePeggedSourceStallsOnlyThePricedParts() public {
        MockAggregator rate = new MockAggregator(8);
        MockAggregator base = new MockAggregator(8);
        rate.push(rate.id(1, 1), 1e8, vm.getBlockTimestamp());
        base.push(base.id(1, 1), int256(ETH_PRICE), vm.getBlockTimestamp());
        // the pair on the pegged profile first (a profile is fixed at creation), then its position
        _peggedE(address(new PeggedSource(address(rate), address(base))), address(rate), address(base));
        _positionE(150e6);
        eth.weth.mint(address(legE), 0.1e18);
        _stopE();
        address[2] memory hostile = [
            address(new HostilePeggedSource(address(rate), address(base), true, 0)),
            address(new HostilePeggedSource(address(rate), address(base), false, 4_000))
        ];
        for (uint256 i; i < hostile.length; ++i) {
            eth.aave.setPrice(address(eth.weth), ETH_PRICE, hostile[i]);
            usdcE().mint(address(legE), 30e6);
            eth.aUsdc.mint(address(legE), 20e6);
            uint256 debt = eth.vDebt.balanceOf(address(legE));
            vm.recordLogs();
            vm.prank(STRANGER);
            u(legE).unwindStep{gas: 3_000_000}(0, 0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(_failed(logs), (1 << 3) | (1 << 4) | (1 << 6), "parts 3, 4 and 6 only");
            bytes memory stale = abi.encodeWithSelector(AaveV3LegState.StalePrice.selector);
            assertEq(_reason(logs, 3), stale);
            assertEq(_reason(logs, 6), stale);
            assertEq(eth.vDebt.balanceOf(address(legE)), debt - 50e6, "parts 1 and 2 repaid 30 and 20");
            assertEq(eth.aWeth.balanceOf(address(legE)), 1e18, "no collateral sold");
            assertEq(eth.weth.balanceOf(address(legE)), 0.1e18, "nor the idle asset");
        }
    }

    /// A reserve that holds nothing for withdrawals stops its part with a reason.
    function test_aReserveHoldingNothingSaysSo() public {
        _positionE(500e6);
        eth.aave.setReceiverPremiumBp(300);
        eth.aave.setLiquidity(address(eth.weth), 0);
        _stopE();
        vm.recordLogs();
        _step(legE);
        bytes memory none = abi.encodeWithSelector(AaveV3LegState.NoLiquidity.selector);
        assertEq(_reason(vm.getRecordedLogs(), 4), none, "the fallback");
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        vm.recordLogs();
        _step(legE);
        assertEq(_reason(vm.getRecordedLogs(), 5), none, "the withdrawal");
        assertEq(eth.aWeth.balanceOf(address(legE)), 1e18);
    }

    function test_aPoolWithoutVirtualAccountingIsRefused() public {
        eth.aave.setNoVirtual(true);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegUnwindResidue).creationCode, abi.encode(eth.d)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(eth.d)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3Leg).creationCode, abi.encode(eth.d, modulesOf(eth))));
        eth.aave.setNoVirtual(false);
        new AaveV3LegUnwindResidue(eth.d);
    }

    // ── the key's money ──────────────────────────────────────────────────────────────────────────────

    /// A stranger's mint at the leg is the leg's cash, like any USDC it holds: the key may repay with it
    /// and send it, and it counts in the leg's equity.
    function test_aStrangersMintIsTheLegsCash() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        arbm.weth.mint(address(legA), 1e18);
        vm.prank(_key());
        legA.supply(1e18);
        arbm.aave.setDebt(address(legA), USDC_ARBITRUM, 100e6);
        vm.expectEmit(address(legA));
        emit MemberState.ReceivedFromOutside(address(0xBAD), Domains.HYPEREVM, 50e6);
        u(legA).receiveMint(_outsideMint(address(legA), 50e6), "");
        assertEq(usdcA().balanceOf(address(legA)), 50e6, "kept: nothing sent on");
        vm.startPrank(_key());
        IAaveLegUnwind(address(legA)).repay(30e6);
        legA.send(0, 10e6, false, 0);
        vm.stopPrank();
        assertEq(arbm.vDebt.balanceOf(address(legA)), 70e6, "repaid with it");
        assertEq(_sentHome(legA), 10e6, "sent with it");
        on(Domains.ETHEREUM);
    }

    // ── the collateral switch ────────────────────────────────────────────────────────────────────────

    /// Anyone's switch while a debt is left keeps the floor and never lowers the health factor; with no
    /// debt left it is free.
    function test_aStrangersCollateralOffNeverLowersTheHealthWhileADebtIsLeft() public {
        _positionE(100e6);
        eth.aave.setCollateralOn(address(legE), USDC_ETHEREUM, true);
        _stopE();
        eth.aave.setHealthAfterCollateralOff(1.5e18);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.HealthFell.selector);
        u(legE).collateralOff(USDC_ETHEREUM);
        eth.aave.setHealthAfterCollateralOff(1.1e18);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        u(legE).collateralOff(USDC_ETHEREUM);
        // no debt left: nothing to protect
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        vm.prank(STRANGER);
        u(legE).collateralOff(USDC_ETHEREUM);
        assertEq(eth.aave.getUserConfiguration(address(legE)) & (1 << (12 * 2 + 1)), 0);
    }

    /// A step whose only work is the move home counts no operation: a move between members.
    function test_theMoveHomeIsNeverCounted() public {
        _run(hubE);
        _stopE();
        usdcE().mint(address(legE), 50e6);
        uint64 ops = _ops(address(legE));
        _step(legE);
        assertEq(_sentHome(legE), 50e6);
        assertEq(_ops(address(legE)), ops, "a move between members");
    }

    function test_lateArrivalsAfterAStopGoHomeByAnyone() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        usdcA().mint(address(legA), 5e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legA).sendHome();
        _stopA();
        on(Domains.ARBITRUM);
        _step(legA);
        (, bool unwinding) = _flags(legA);
        assertFalse(unwinding, "unwound");
        assertEq(_sentHome(legA), 5e6);
        // USDC arrives after the end: anyone sends it home, by a burn only the hub completes
        usdcA().mint(address(legA), 7e6);
        assertFalse(u(legA).status().settled);
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        uint256 burns = mm.burnCount();
        vm.prank(STRANGER);
        u(legA).sendHome();
        assertEq(mm.burnCount(), burns + 1);
        MockTokenMessenger.Burn memory b = mm.burn(burns);
        assertEq(b.amount, 7e6);
        assertEq(b.destinationDomain, Domains.ETHEREUM);
        assertEq(b.mintRecipient, bytes32(uint256(uint160(address(hubA)))));
        assertEq(b.destinationCaller, bytes32(uint256(uint160(address(hubA)))));
        assertEq(_sentHome(legA), 12e6);
        assertEq(usdcA().balanceOf(address(legA)), 0);
        assertTrue(u(legA).status().settled);
        // with a debt, what repays it stays
        arbm.aave.setDebt(address(legA), USDC_ARBITRUM, 10e6);
        usdcA().mint(address(legA), 30e6);
        vm.prank(STRANGER);
        u(legA).sendHome();
        assertEq(usdcA().balanceOf(address(legA)), _withHeadroom(10e6));
        assertEq(_sentHome(legA), 12e6 + 30e6 - _withHeadroom(10e6));
        on(Domains.ETHEREUM);
    }

    /// During the unwind, a tiny mint whose forward alone Circle's fee would refuse (0.0005 USDC, a
    /// minimum fee of one unit) and a plain transfer of $3 reach the leg: nothing waits on either, the
    /// step sends the leg's whole USDC home, and the leg settles.
    function test_strangersMoneyNeverHoldsTheUnwind() public {
        _run(hubA);
        _stopA();
        on(Domains.ARBITRUM);
        MockTokenMessenger(MESSENGER).setMinFeeBp(1);
        MockTokenMessenger(MESSENGER).setMinFeeFloor(1);
        u(legA).receiveMint(_outsideMint(address(legA), 500), "");
        usdcA().mint(address(legA), 3e6);
        _step(legA);
        assertEq(_sentHome(legA), 3e6 + 500, "all of it home");
        assertEq(usdcA().balanceOf(address(legA)), 0);
        assertTrue(u(legA).status().settled);
        (, bool unwinding) = _flags(legA);
        assertFalse(unwinding, "unwound: nothing waits");
        on(Domains.ETHEREUM);
    }

    /// A CCTP V2 mint of `amount` to `to` on Arbitrum from a burn on HyperEVM by no member.
    function _outsideMint(address to, uint256 amount) internal pure returns (bytes memory) {
        bytes32 self = bytes32(uint256(uint160(to)));
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1), Domains.HYPEREVM, Domains.ARBITRUM, bytes32(uint256(77)), messenger, messenger, self,
                uint32(2000), uint32(2000)
            ),
            abi.encodePacked(
                uint32(1), bytes32(uint256(uint160(USDC_HYPEREVM))), self, amount, bytes32(uint256(0xBAD)),
                uint256(0), uint256(0), uint256(0)
            )
        );
    }

    function test_theReportCarriesOwedAndStatus() public {
        _run(hubE);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 1_000e6);
        usdcE().mint(address(legE), 400e6);
        eth.aWeth.mint(address(legE), 2e18);
        eth.aave.setRepayRefused(true);
        _stopE();
        vm.prank(STRANGER);
        u(legE).report();
        HubReportStore.StoredReport memory stored = hubE.reportOf(0);
        assertEq(stored.seq, 1);
        (,, LegReport memory r) = abi.decode(stored.body, (bytes32, uint32, LegReport));
        assertEq(r.status.owed, u(legE).owed());
        assertEq(r.status.owed, _withHeadroom(1_000e6) - 400e6);
        assertTrue(r.status.unwinding && r.status.revoked);
        assertFalse(r.status.settled);
        assertFalse(r.status.quarantined);
        assertEq(r.status.runEpoch, 2);
        assertEq(r.observationBlock, block.number);
        assertEq(r.holdings.length, 2);
        assertEq(r.holdings[0].asset, Assets.ETH);
        assertEq(r.holdings[0].quantity, 2e18);
        assertEq(r.holdings[1].asset, Assets.USD);
        assertEq(r.holdings[1].quantity, -600e18, "400 USDC less 1,000 owed, 18 decimals");
    }

    /// `holdings()` answers in one encoding in every state: the hub reads it word by word.
    function test_holdingsHaveOneShapeInEveryState() public {
        _shape(legE, "fresh");
        _positionE(700e6);
        _shape(legE, "running");
        _stopE();
        _shape(legE, "unwinding");
        _step(legE);
        (, bool unwinding) = _flags(legE);
        assertFalse(unwinding);
        _shape(legE, "unwound");
        (Holding[] memory h,,, uint64 block_, uint64 lastMove, uint64 ops) = u(legE).holdings();
        assertEq(h[0].quantity, 0);
        assertEq(h[1].quantity, 0);
        assertEq(block_, block.number);
        assertEq(lastMove, 0);
        assertEq(ops, _ops(address(legE)));
    }

    function _shape(AaveV3Leg l, string memory state) internal view {
        (bool ok, bytes memory out) = address(l).staticcall(abi.encodeCall(IAaveLegUnwind.holdings, ()));
        assertTrue(ok, state);
        // the holdings' offset, sentTo[4], receivedFrom[4], three words, then two holdings
        assertEq(out.length, (12 + 1 + 2 * 2) * 32, state);
        assertEq(uint256(bytes32(_slice(out, 0))), 12 * 32, state);
        assertEq(uint256(bytes32(_slice(out, 12))), 2, state);
        assertEq(bytes32(_slice(out, 13)), Assets.ETH, state);
        assertEq(bytes32(_slice(out, 15)), Assets.USD, state);
        int256 most = int256(uint256(2 ** 120));
        for (uint256 i = 14; i <= 16; i += 2) {
            int256 q = int256(uint256(bytes32(_slice(out, i))));
            assertTrue(q <= most && q >= -most, state);
        }
        for (uint256 i = 9; i < 12; ++i) {
            assertLe(uint256(bytes32(_slice(out, i))), type(uint64).max, state);
        }
    }

    function _slice(bytes memory b, uint256 word) internal pure returns (bytes32 x) {
        assembly ("memory-safe") {
            x := mload(add(b, add(0x20, mul(word, 0x20))))
        }
    }

    // ── what a stranger can count ────────────────────────────────────────────────────────────────────

    /// While anyone may drive the unwind, a call that changes nothing counts no operation.
    function test_aStepOfNothingCountsNoOperation() public {
        _positionE(0);
        _stopE();
        uint64 ops = _ops(address(legE));
        _step(legE);
        assertEq(_ops(address(legE)), ops + 1, "the collateral sold: one operation");
        ops = _ops(address(legE));
        _step(legE);
        vm.startPrank(STRANGER);
        u(legE).sendHome();
        u(legE).collateralOff(USDC_ETHEREUM);
        u(legE).report();
        vm.stopPrank();
        assertEq(_ops(address(legE)), ops, "nothing changed: nothing counted");
        // a pool beyond the band leaves the position as it was: nothing counted either
        eth.weth.mint(address(legE), 1e18);
        _atOracle(eth, 60);
        _step(legE);
        assertEq(_ops(address(legE)), ops);
    }

    function test_collateralOffTheKeysWhileRunningAnyonesOnceStopped() public {
        _positionE(0);
        eth.aave.setCollateralOn(address(legE), USDC_ETHEREUM, true);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        u(legE).collateralOff(USDC_ETHEREUM);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.BadAsset.selector);
        u(legE).collateralOff(address(eth.weth));
        // the key keeps the floor
        eth.aave.setHealth(1.1e18);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        u(legE).collateralOff(USDC_ETHEREUM);
        eth.aave.setHealth(2e18);
        uint64 ops = _ops(address(legE));
        vm.prank(_key());
        u(legE).collateralOff(USDC_ETHEREUM);
        assertEq(_ops(address(legE)), ops + 1);
        assertEq(eth.aave.getUserConfiguration(address(legE)) & (1 << (12 * 2 + 1)), 0);
        // stopped: anyone, below the floor too; the asset never
        eth.aave.setCollateralOn(address(legE), USDC_ETHEREUM, true);
        _stopE();
        eth.aave.setHealth(1.1e18);
        vm.prank(STRANGER);
        u(legE).collateralOff(USDC_ETHEREUM);
        assertEq(_ops(address(legE)), ops + 2);
        vm.prank(STRANGER);
        vm.expectRevert(AaveV3LegState.BadAsset.selector);
        u(legE).collateralOff(address(eth.weth));
    }

    // ── gas ──────────────────────────────────────────────────────────────────────────────────────────

    function _cool(address a) internal {
        VmCoolU(address(vm)).cool(a);
    }

    function _coolMarket(AaveV3Leg l) internal {
        address[11] memory all = [
            address(l), address(eth.impl), address(eth.unwindResidue), address(eth.aave), address(eth.weth),
            address(eth.aWeth), address(eth.aUsdc), address(eth.vDebt), USDC_ETHEREUM, address(eth.market),
            address(kernel)
        ];
        for (uint256 i; i < all.length; ++i) {
            _cool(all[i]);
        }
    }

    /// `status()` within the gas the hub reads it with, everything cold, every reading taken (no debt,
    /// dust everywhere).
    function test_statusFitsTheHubsRead() public {
        _run(hubE);
        _stopE();
        eth.aWeth.mint(address(legE), 1e12);
        eth.weth.mint(address(legE), 1e12);
        usdcE().mint(address(legE), 1_000);
        _coolMarket(legE);
        uint256 g = gasleft();
        LegStatus memory s = u(legE).status();
        uint256 used = g - gasleft();
        assertTrue(s.settled);
        emit log_named_uint("AAVE leg status() gas, cold, through the kernel", used);
        assertLt(used, STATUS_GAS * 3 / 5);
        _coolMarket(legE);
        (bool ok, bytes memory out) =
            address(legE).staticcall{gas: STATUS_GAS}(abi.encodeCall(IAaveLegUnwind.status, ()));
        assertTrue(ok);
        assertEq(out.length, 6 * 32, "six words, as the hub reads them");
    }

    /// `settled()` within the gas the owner's account gives it, with this leg beside the hub and two
    /// reports from AAVE legs on Arbitrum, every state cold.
    /// While the leg runs only the run's key reports, so no stranger's report can take the place of the
    /// one a valuation reads (the creation's run included); anyone reports once it is stopped.
    function test_onlyTheKeyReportsWhileTheLegRuns() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        u(legA).report();
        vm.prank(_key());
        u(legA).report();
        _stopA();
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        u(legA).report();
        on(Domains.ETHEREUM);
    }

    function test_settledFitsHubGasWithAnAaveLegBeside() public {
        on(Domains.ETHEREUM);
        Part[] memory parts = new Part[](4);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), _hubParams());
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(eth.impl), legParams(eth));
        parts[2] = part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, address(arbm.impl), legParams(arbm));
        parts[3] = part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, address(arbm.impl), legParams(arbm));
        // one section per member type: the two legs on Arbitrum read the same one
        Profile memory p = profileOf(eth, 30);
        Section[] memory both = new Section[](2);
        (both[0], both[1]) = (p.sections[0], profileOf(arbm, 30).sections[0]);
        p.sections = both;
        address[] memory members = make(parts, p, "three legs");
        (Hub hub3, AaveV3Leg leg3e) = (Hub(members[0]), AaveV3Leg(payable(members[1])));
        (AaveV3Leg leg3a, AaveV3Leg leg3b) = (AaveV3Leg(payable(members[2])), AaveV3Leg(payable(members[3])));
        on(Domains.ARBITRUM); // each leg reports by its run's key
        _keyReport(address(leg3a));
        _keyReport(address(leg3b));
        relayAll();
        on(Domains.ETHEREUM);
        assertEq(hub3.reportOf(1).seq, 1);
        assertEq(hub3.reportOf(2).seq, 1);
        // the leg beside the hub holds dust, so that every one of its readings is taken
        eth.aWeth.mint(address(leg3e), 1e12);
        usdcE().mint(address(leg3e), 1_000);
        _coolMarket(leg3e);
        _cool(address(hub3));
        _cool(address(hubImpl));
        _cool(address(kernel));
        uint256 g = gasleft();
        bool done = hub3.settled();
        uint256 used = g - gasleft();
        assertTrue(done, "the full predicate ran");
        emit log_named_uint("settled() gas, an AAVE leg beside and two remote AAVE reports", used);
        assertLt(used, HUB_GAS);
        _coolMarket(leg3e);
        _cool(address(hub3));
        _cool(address(hubImpl));
        _cool(address(kernel));
        (bool ok, bytes memory out) = address(hub3).staticcall{gas: HUB_GAS}(abi.encodeCall(Hub.settled, ()));
        assertTrue(ok);
        assertTrue(abi.decode(out, (bool)));
    }
}
