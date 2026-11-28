// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegState, HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {HyperliquidLegUnwind} from "../src/HyperliquidLegUnwind.sol";
import {HubReportStore} from "../src/HubState.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {IHubOwner, IHubUnwind} from "../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {RouteMath} from "../src/lib/RouteMath.sol";
import {LegReport, LegStatus} from "../src/lib/StrategyMessages.sol";
import {Domains} from "./Helpers.sol";
import {Assets, Holding} from "../src/Types.sol";

/// A cheatcode the pinned forge-std does not declare: marks an address's storage cold.
interface VmCoolHU {
    function cool(address target) external;
}

/// A precompile that always fails.
contract FailingPrecompile {
    fallback() external {
        revert("down");
    }
}

/*
 * The Hyperliquid leg's unwind: anyone drives it once the leg is stopped, closing the short by a
 * reduce-only IOC at a band that widens every six hours to its cap, then bringing the margin to spot,
 * HYPE for the transfers' fee (three purchases an unwind at most), spot USDC to HyperEVM and the pinned
 * tokens' sales, and every HyperEVM dollar to the hub; its readings (`status`, `holdings`, `owed`), its
 * report, and the end of its unwind once nothing but dust or quarantined residue remains.
 */
contract HyperliquidLegUnwindTest is HyperCoreWorld {
    uint256 internal constant STATUS_GAS = 150_000;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint64 internal constant USDE = 235;
    uint64 internal constant USDT0 = 268;
    uint64 internal constant HYPE = 150;
    uint32 internal constant HYPE_PERP = 159;
    uint64 internal constant RESERVE = 20_000; // the HYPE fee reserve at a zero base fee, Core wei

    function u(HyperliquidLeg l) internal pure returns (IHyperliquidLegUnwind) {
        return IHyperliquidLegUnwind(address(l));
    }

    function _ops() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(legH), bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    function _purchases() internal view returns (uint8) {
        return uint8(uint256(vm.load(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 7))));
    }

    function _flags() internal view returns (bool revoked, bool unwinding) {
        (,,, revoked, unwinding,,) = legH.control();
    }

    function _sentHome() internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = legH.counters();
        return sentTo[0];
    }

    /// The hub with capital added: the leg's run recorded, the world on HyperEVM.
    function _running() internal {
        _run(hubH);
        on(Domains.HYPEREVM);
    }

    /// The owner stops the strategy at its hub through the kernel; the stop reaches the leg.
    function _stopH() internal {
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
    }

    function _stop() internal {
        _running();
        _stopH();
    }

    /// The account flat and empty on HyperCore, HyperEVM's USDC home, past the last move's settling.
    function _flatAndHome() internal {
        core.setPosition(address(legH), uint16(PERP), 0);
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setWithdrawable(address(legH), 0);
        core.setSpot(address(legH), 0, 0);
        core.setSpot(address(legH), HYPE, 0);
        vm.roll(vm.getBlockNumber() + 20);
    }

    function _step() internal {
        vm.prank(STRANGER);
        u(legH).unwindStep();
    }

    /// The CoreWriter actions sent from `from` on: their ids.
    function _ids(uint256 from) internal view returns (uint24[] memory ids) {
        uint256 n = _count();
        ids = new uint24[](n - from);
        for (uint256 i = from; i < n; ++i) {
            (ids[i - from],) = _action(i);
        }
    }

    /// Action `i`, an order: its fields.
    function _orderAt(uint256 i)
        internal
        view
        returns (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif, uint128 cloid)
    {
        (uint24 id, bytes memory body) = _action(i);
        assertEq(id, 1, "an order");
        return abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
    }

    /// Action `i` is CoreWriter 7, perp → spot, of `ntl` (USDC, 6 dp).
    function _assertToSpot(uint256 i, uint64 ntl) internal view {
        (uint24 id, bytes memory body) = _action(i);
        assertEq(id, 7);
        (uint64 amount, bool toPerp) = abi.decode(body, (uint64, bool));
        assertEq(amount, ntl);
        assertFalse(toPerp);
    }

    /// Action `i` is CoreWriter 13, spot USDC → the leg on HyperEVM, of `wei_` (Core wei, 8 dp).
    function _assertToEvm(uint256 i, uint64 wei_) internal view {
        (uint24 id, bytes memory body) = _action(i);
        assertEq(id, 13);
        (address to,, uint32 src, uint32 dst, uint64 token, uint64 amount) =
            abi.decode(body, (address, address, uint32, uint32, uint64, uint64));
        assertEq(to, USDC_SYSTEM);
        assertEq(src, type(uint32).max);
        assertEq(dst, type(uint32).max);
        assertEq(token, 0);
        assertEq(amount, wei_);
    }

    function _setOrderBound(uint16 bp) internal {
        bytes32 slot = bytes32(uint256(HyperliquidStore.SLOT) + 2);
        uint256 w = uint256(vm.load(address(legH), slot));
        w = (w & ~(uint256(0xffff) << 8)) | (uint256(bp) << 8);
        vm.store(address(legH), slot, bytes32(w));
    }

    // ── the band ─────────────────────────────────────────────────────────────────────────────────────

    function test_theBandWidensEverySixHoursToTheCap() public {
        _running();
        _position(-400_000, EQUITY);
        assertEq(u(legH).unwindBandBp(), ORDER_BP, "no unwind: the base");
        _stopH();
        uint16 b0 = u(legH).unwindBandBp();
        assertEq(b0, ORDER_BP, "the order bound, under ETH's 94 bp ceiling");
        // nobody drove the unwind for a day: its clock has not started
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(u(legH).unwindBandBp(), b0);
        // the first close sent starts it, at the base
        uint256 n = _count();
        _step();
        (,, uint64 px,,,,) = _orderAt(n);
        assertEq(px, RouteMath.limitFor(PX, PX, ORDER_BP, true, 4));
        vm.warp(vm.getBlockTimestamp() + 6 hours - 1);
        assertEq(u(legH).unwindBandBp(), b0);
        vm.warp(vm.getBlockTimestamp() + 1);
        assertEq(u(legH).unwindBandBp(), 2 * b0);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        assertEq(u(legH).unwindBandBp(), 3 * b0);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertEq(u(legH).unwindBandBp(), 1_000);
    }

    function test_theBandStartsAtThePerpsMaintenanceCeiling() public {
        _stop();
        assertEq(RouteMath.ceilingBp(25), 94);
        _setOrderBound(200);
        assertEq(u(legH).unwindBandBp(), 94, "ETH 25x: its ceiling under a wider bound");
        _setOrderBound(94);
        assertEq(u(legH).unwindBandBp(), 94);
        _setOrderBound(93);
        assertEq(u(legH).unwindBandBp(), 93);
        _setOrderBound(200);
        core.setMaxLeverage(PERP, 40);
        assertEq(u(legH).unwindBandBp(), 57, "40x: 57 bp");
        _position(-400_000, EQUITY);
        _step();
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        assertEq(u(legH).unwindBandBp(), 3 * 57);
        // a perp whose facts can't be read has no band: nothing is closed at a guess
        vm.etch(HyperCore.PX_PERP_ASSET_INFO, type(FailingPrecompile).runtimeCode);
        assertEq(u(legH).unwindBandBp(), 0);
    }

    // ── the close ────────────────────────────────────────────────────────────────────────────────────

    function test_anyoneClosesReduceOnlyAndNeverGrows() public {
        _running();
        _position(-400_000, EQUITY);
        // a run going: nobody, the key neither
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legH).unwindStep();
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legH).unwindStep();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        u(legH).sendHome();
        _stopH();
        core.setWithdrawable(address(legH), 1_000e6);
        uint256 n = _count();
        uint64 ops = _ops();
        _step();
        assertEq(_count(), n + 1, "one order, and no margin out while a position is open");
        (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif, uint128 cloid) = _orderAt(n);
        assertEq(asset, PERP);
        assertTrue(isBuy, "the short bought back");
        assertTrue(ro, "reduce-only");
        assertEq(tif, 3, "IOC");
        assertEq(cloid, 0);
        assertEq(sz, 400_000 * STEP, "the whole position, never more");
        assertEq(px, RouteMath.limitFor(PX, PX, ORDER_BP, true, 4));
        assertEq(px, 251_250_000_000, "2,500 + 0.5 %");
        assertEq(_ops(), ops + 1, "an order sent: counted");
        // paced 20 blocks
        _step();
        assertEq(_count(), n + 1);
        assertEq(_ops(), ops + 1, "nothing sent: not counted");
        // six hours later the band has doubled; from the stricter of the oracle and the mark
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        vm.roll(vm.getBlockNumber() + 20);
        core.setMark(PERP, PX + 500);
        _step();
        (,, px,,,,) = _orderAt(n + 1);
        assertEq(px, RouteMath.limitFor(PX, PX + 500, 2 * ORDER_BP, true, 4));
        assertEq(px, 252_500_000_000, "from the oracle, the lower, + 1 %");
        // a long is sold, reduce-only, whole
        vm.roll(vm.getBlockNumber() + 20);
        _position(300_000, EQUITY);
        _step();
        (asset, isBuy,, sz, ro,,) = _orderAt(n + 2);
        assertEq(asset, PERP);
        assertFalse(isBuy);
        assertTrue(ro);
        assertEq(sz, 300_000 * STEP);
        assertEq(_count(), n + 3);
    }

    function test_anUnpriceablePerpKeepsTheLegUnsettled() public {
        _stop();
        _flatAndHome();
        core.setPosition(address(legH), uint16(PERP), -400_000);
        core.setOracle(PERP, 0, 4);
        uint256 n = _count();
        uint64 ops = _ops();
        _step();
        assertEq(_count(), n, "no order at a guess");
        assertEq(_ops(), ops);
        assertFalse(u(legH).status().settled);
        (, bool unwinding) = _flags();
        assertTrue(unwinding);
        // the mark alone gone: the same
        core.setOracle(PERP, PX, 4);
        core.setMark(PERP, 0);
        _step();
        assertEq(_count(), n);
        // priced again: closed
        core.setMark(PERP, PX);
        _step();
        assertEq(_count(), n + 1);
        assertFalse(u(legH).status().settled, "closing is not closed");
    }

    // ── the money home ───────────────────────────────────────────────────────────────────────────────

    /// Once flat: the margin to spot, then (HYPE on spot) spot USDC to HyperEVM, then to the hub.
    function test_onceFlatTheMarginComesHomeThroughSpot() public {
        _stop();
        _flatAndHome();
        core.setMargin(0, address(legH), 900e6, 0, 0);
        core.setWithdrawable(address(legH), 900e6);
        core.setSpot(address(legH), HYPE, RESERVE);
        uint256 n = _count();
        _step();
        assertEq(_count(), n + 1, "the margin only: spot holds nothing yet");
        _assertToSpot(n, 900e6);
        // HyperCore applied it
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setWithdrawable(address(legH), 0);
        core.setSpot(address(legH), 0, 900e8);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertEq(_count(), n + 2);
        _assertToEvm(n + 1, 900e8);
        (, uint64 lastMove,) = _lastMove();
        assertEq(lastMove, vm.getBlockNumber(), "a move between HyperEVM and HyperCore");
        // the read did not fall: the send may have been dropped for its first fee, so the next leaves
        // the fee's allowance on spot
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToEvm(n + 2, 900e8 - 105_000_000);
        // it landed: HyperEVM's USDC goes home with the next step
        core.setSpot(address(legH), 0, 0);
        _usdcH().mint(address(legH), 900e6);
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + 50);
        _step();
        assertEq(_sentHome(), 900e6);
        assertEq(_usdcH().balanceOf(address(legH)), 0);
        assertTrue(u(legH).status().settled);
    }

    function _lastMove() internal view returns (uint64 observation, uint64 lastMove, uint64 ops) {
        (,,, observation, lastMove, ops) = u(legH).holdings();
    }

    function test_hypeBoughtAtMostThreeTimesPerUnwind() public {
        _stop();
        _flatAndHome();
        core.setOracle(HYPE_PERP, 400_000, 2); // HYPE at $40
        core.setSpot(address(legH), 0, 100e8);
        uint256 n = _count();
        for (uint256 i; i < 4; ++i) {
            vm.roll(vm.getBlockNumber() + 20);
            _step();
        }
        assertEq(_count(), n + 3, "three purchases, nothing sent without HYPE");
        uint64 limit = HyperCore.boundedPx(40e8, ORDER_BP, true, 6);
        for (uint256 i; i < 3; ++i) {
            (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro,,) = _orderAt(n + i);
            assertEq(asset, 10_000 + 107, "HYPE/USDC");
            assertTrue(isBuy);
            assertFalse(ro);
            assertEq(px, limit);
            assertEq(sz, 25 * 1e6, "the fewest 0.01 steps worth $10 at the limit");
        }
        assertEq(_purchases(), 3);

        // the unwind ends; the owner allows the key, adds capital for a new run and stops it: a new unwind buys again
        core.setSpot(address(legH), 0, 0);
        core.setSpot(address(legH), HYPE, RESERVE);
        _step();
        (bool revoked, bool unwinding) = _flags();
        assertTrue(revoked);
        assertFalse(unwinding, "settled: the unwind ended");
        u(legH).report();
        relayAll();
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        IHubUnwind(address(hubH)).unwindStep();
        assertTrue(hubH.settled());
        _allowHere(address(hubH));
        _ownerAllow(address(legH), Domains.HYPEREVM);
        (revoked,) = _flags();
        assertFalse(revoked);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _running();
        (uint64 epoch,,,,,,) = legH.control();
        assertEq(epoch, 3);
        _stopH();
        core.setSpot(address(legH), 0, 100e8);
        core.setSpot(address(legH), HYPE, 0);
        vm.roll(vm.getBlockNumber() + 20);
        n = _count();
        _step();
        assertEq(_count(), n + 1);
        (uint32 a, bool buy,,,,,) = _orderAt(n);
        assertEq(a, 10_000 + 107);
        assertTrue(buy);
        assertEq(_purchases(), 1, "counted afresh in the new unwind");
    }

    function test_aMoveOnItsWayToHyperEvmIsNotSettled() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 50e8);
        _step();
        uint256 b = vm.getBlockNumber();
        // HyperCore applied the send at once, HyperEVM's credit not yet seen
        core.setSpot(address(legH), 0, 0);
        assertFalse(u(legH).status().settled, "the move's own block");
        vm.roll(b + 2);
        assertFalse(u(legH).status().settled);
        _step();
        (, bool unwinding) = _flags();
        assertTrue(unwinding, "nothing ends while the move settles");
        // three HyperEVM blocks, but HyperCore's clock has not run 50 blocks past the send
        vm.roll(b + 3);
        core.setL1Block(1_049);
        assertFalse(u(legH).status().settled, "HyperCore applies a send some 26 of its blocks later");
        core.setL1Block(1_050);
        assertTrue(u(legH).status().settled);
        // a clock that can't be read reads unsettled
        core.setL1Block(0);
        assertFalse(u(legH).status().settled);
        vm.etch(HyperCore.PX_L1_BLOCK, type(FailingPrecompile).runtimeCode);
        assertFalse(u(legH).status().settled);
    }

    /// A send is timed on HyperCore's clock, so none goes while it can't be read.
    function test_noSendToHyperEvmWithoutHyperCoresClock() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 50e8);
        core.setL1Block(0);
        uint256 n = _count();
        _step();
        assertEq(_count(), n);
        core.setL1Block(2_000);
        _step();
        _assertToEvm(n, 50e8);
        (,,,,, uint64 l1At) = _clocks();
        assertEq(l1At, 2_000);
    }

    /// The unwind's clocks: the close's and the spot band's starts, the purchases' step, `ended`, the
    /// last spot → HyperEVM send's HyperCore block.
    function _clocks()
        internal
        view
        returns (uint40 closeFrom, uint40 spotFrom, uint32 step, bool ended, uint64 purchasesFor, uint64 l1At)
    {
        uint256 w = uint256(vm.load(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 9)));
        purchasesFor = uint64(w);
        closeFrom = uint40(w >> 64);
        spotFrom = uint40(w >> 104);
        step = uint32(w >> 144);
        ended = uint8(w >> 176) != 0;
        l1At = uint64(w >> 184);
    }

    function test_theLegsUnwindingClearsItselfAtSettlement() public {
        _stop();
        _flatAndHome();
        core.setMargin(0, address(legH), 10_001, 0, 0); // a hair above DEX 0's dust
        vm.recordLogs();
        _step();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != MemberState.Unwound.selector, "not settled: no end");
        }
        (bool revoked, bool unwinding) = _flags();
        assertTrue(revoked && unwinding);
        core.setMargin(0, address(legH), 10_000, 0, 0);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        (revoked, unwinding) = _flags();
        assertTrue(revoked, "the key stays out");
        assertFalse(unwinding, "the unwind cleared itself");
        // a later step, a send home, a report: nothing starts it again
        _step();
        vm.prank(STRANGER);
        u(legH).sendHome();
        u(legH).report();
        (revoked, unwinding) = _flags();
        assertTrue(revoked);
        assertFalse(unwinding);
    }

    // ── what settled means ───────────────────────────────────────────────────────────────────────────

    function test_settledOnlyWhenFlatEmptyAndHome() public {
        _stop();
        _flatAndHome();
        LegStatus memory s = u(legH).status();
        assertTrue(s.settled);
        assertFalse(s.quarantined);
        assertTrue(s.revoked && s.unwinding);
        assertEq(s.runEpoch, 2);
        assertEq(s.owed, 0);
        // one step of a position
        core.setPosition(address(legH), uint16(PERP), 1);
        assertFalse(u(legH).status().settled);
        core.setPosition(address(legH), uint16(PERP), 0);
        // DEX 0's account value at most 0.01 USD
        core.setMargin(0, address(legH), 10_000, 0, 0);
        assertTrue(u(legH).status().settled);
        core.setMargin(0, address(legH), 10_001, 0, 0);
        assertFalse(u(legH).status().settled);
        core.setMargin(0, address(legH), 0, 0, 0);
        // spot USDC at most 1 USDC (Core wei, 8 dp), HYPE there to move it
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 1e8);
        assertTrue(u(legH).status().settled);
        core.setSpot(address(legH), 0, 1e8 + 1);
        assertFalse(u(legH).status().settled);
        core.setSpot(address(legH), 0, 0);
        // HyperEVM USDC at most 1 USDC
        _usdcH().mint(address(legH), 1e6);
        assertTrue(u(legH).status().settled);
        _usdcH().mint(address(legH), 1);
        assertFalse(u(legH).status().settled);
        _usdcH().burn(address(legH), 1e6 + 1);
        // HYPE up to its fee reserve is not residue
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), HYPE, RESERVE);
        assertTrue(u(legH).status().settled);
        // a read that fails reads unsettled, never a revert
        vm.etch(HyperCore.PX_MARGIN_SUMMARY, type(FailingPrecompile).runtimeCode);
        assertFalse(u(legH).status().settled);
        vm.etch(HyperCore.PX_MARGIN_SUMMARY, address(0x800).code);
        assertTrue(u(legH).status().settled);
        vm.etch(HyperCore.PX_SPOT_BALANCE, type(FailingPrecompile).runtimeCode);
        assertFalse(u(legH).status().settled);
    }

    function test_aTokenUnderTenDollarsIsQuarantinedNotHeld() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), USDE, 5e8);
        assertTrue(u(legH).status().settled);
        assertTrue(u(legH).status().quarantined);
        // never offered, so never counted
        uint64 ops = _ops();
        uint256 n = _count();
        _step();
        assertEq(_count(), n);
        assertEq(_ops(), ops);
        // dust is neither
        core.setSpot(address(legH), USDE, 0.009e8);
        assertTrue(u(legH).status().settled);
        assertFalse(u(legH).status().quarantined);
        // $10.02 is $9.97 at the sale's limit: it can't be sold, so it is quarantined, never held
        core.setSpot(address(legH), USDE, 10.02e8);
        assertTrue(u(legH).status().settled);
        assertTrue(u(legH).status().quarantined);
        // $50 can be sold: the leg holds it and the step sells it
        core.setSpot(address(legH), USDE, 50e8);
        assertFalse(u(legH).status().settled);
        assertFalse(u(legH).status().quarantined);
        _step();
        (uint32 asset, bool isBuy,, uint64 sz,,,) = _orderAt(n);
        assertEq(asset, 10_000 + 150, "USDE/USDC");
        assertFalse(isBuy);
        assertEq(sz, 50e8);
        // HYPE above its reserve: its oracle reading 0 quarantines it
        core.setSpot(address(legH), USDE, 0);
        core.setSpot(address(legH), HYPE, RESERVE + 1e8);
        core.setOracle(HYPE_PERP, 0, 2);
        assertTrue(u(legH).status().settled);
        assertTrue(u(legH).status().quarantined);
        core.setOracle(HYPE_PERP, 400_000, 2);
        assertFalse(u(legH).status().settled, "1 HYPE at $40 is sold");
    }

    /// A residue sale sent every 20 blocks that never fills: each send counts, but no reading the hub
    /// takes of this leg, nor its settlement, waits on the count. The reports carry no count, and a
    /// quarantined residue is never offered.
    function test_aSaleThatNeverFillsHoldsNeitherReportsNorTheCount() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), USDT0, 50e8);
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        uint64 ops = _ops();
        for (uint256 i; i < 3; ++i) {
            _step();
            uint256 m = t.sentCount();
            u(legH).report();
            assertEq(t.sentCount(), m + 1, "the report went");
            (,, LegReport memory r) = abi.decode(t.sent(m).body, (bytes32, uint32, LegReport));
            assertFalse(r.status.settled, "sellable money is held");
            vm.roll(vm.getBlockNumber() + 20);
        }
        assertEq(_ops(), ops + 3, "each sale sent counts");
        // once it fills, settlement follows at once: no count is waited on
        core.setSpot(address(legH), USDT0, 0);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
    }

    // ── what a stranger can count ────────────────────────────────────────────────────────────────────

    function test_aStepOfNothingCountsNoOperation() public {
        _stop();
        _flatAndHome();
        uint64 ops = _ops();
        _step();
        vm.startPrank(STRANGER);
        u(legH).sendHome();
        u(legH).report();
        vm.stopPrank();
        _usdcH().mint(address(legH), 30e6);
        _step();
        assertEq(_sentHome(), 30e6, "home, a move between members");
        assertEq(_ops(), ops, "nothing sent to HyperCore: nothing counted");
    }

    // ── late arrivals, outside money, failing reads ──────────────────────────────────────────────────

    function test_lateArrivalsAfterSettlementGoHomeByAnyone() public {
        _stop();
        _flatAndHome();
        _step();
        (bool revoked, bool unwinding) = _flags();
        assertTrue(revoked);
        assertFalse(unwinding);
        _usdcH().mint(address(legH), 40e6);
        vm.prank(STRANGER);
        u(legH).sendHome();
        assertEq(_sentHome(), 40e6);
        (revoked, unwinding) = _flags();
        assertTrue(revoked, "nothing lifts the stop");
        assertFalse(unwinding, "nothing restarts the unwind");
    }

    function test_sendHomeNeedsNoHyperCoreRead() public {
        _stop();
        for (uint160 a = 0x800; a <= 0x810; ++a) {
            vm.etch(address(a), type(FailingPrecompile).runtimeCode);
        }
        _usdcH().mint(address(legH), 70e6);
        vm.prank(STRANGER);
        u(legH).sendHome();
        assertEq(_sentHome(), 70e6);
        assertFalse(u(legH).status().settled, "nothing known of HyperCore: not settled");
        // a step under failing reads sends nothing and counts nothing
        uint64 ops = _ops();
        uint256 n = _count();
        _step();
        assertEq(_count(), n);
        assertEq(_ops(), ops);
    }

    /// During the unwind, a tiny mint whose forward alone Circle's fee would refuse (0.0005 USDC, a
    /// minimum fee of one unit) and a plain transfer of $3 reach the leg: nothing waits on either, the
    /// step sends the leg's whole USDC home, and the leg settles; its report counts the send.
    function test_strangersMoneyNeverHoldsTheUnwind() public {
        _stop();
        _flatAndHome();
        uint256 home = _sentHome();
        MockTokenMessenger(MESSENGER).setMinFeeBp(1);
        MockTokenMessenger(MESSENGER).setMinFeeFloor(1);
        mg(legH).receiveMint(_outsideMint(address(legH), 500), "");
        _usdcH().mint(address(legH), 3e6);
        _step();
        assertEq(_sentHome(), home + 3e6 + 500, "all of it home");
        assertEq(_usdcH().balanceOf(address(legH)), 0);
        (, bool unwinding) = _flags();
        assertFalse(unwinding, "unwound: nothing waits");
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        uint256 m = t.sentCount();
        u(legH).report();
        (,, LegReport memory r) = abi.decode(t.sent(m).body, (bytes32, uint32, LegReport));
        assertEq(r.sentTo[0], home + 3e6 + 500);
        assertTrue(r.status.settled);
    }

    /// A CCTP V2 mint of `amount` to `to` on HyperEVM from a burn on Arbitrum by no member.
    function _outsideMint(address to, uint256 amount) internal pure returns (bytes memory) {
        bytes32 self = bytes32(uint256(uint160(to)));
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1), Domains.ARBITRUM, Domains.HYPEREVM, bytes32(uint256(78)), messenger, messenger, self,
                uint32(2000), uint32(2000)
            ),
            abi.encodePacked(
                uint32(1), bytes32(uint256(uint160(USDC_ARBITRUM))), self, amount, bytes32(uint256(0xBAD)),
                uint256(0), uint256(0), uint256(0)
            )
        );
    }

    // ── the readings ─────────────────────────────────────────────────────────────────────────────────

    /// The holdings: `USD` = DEX 0's account value less the short at its mark (its cash), spot USDC and
    /// the leg's own HyperEVM USDC; the short's size as its asset; 18 decimals.
    function test_theHoldingsAreTheCashAndTheShort() public {
        _running();
        _position(-400_000, EQUITY);
        core.setSpot(address(legH), 0, 12e8);
        _usdcH().mint(address(legH), 3e6);
        (Holding[] memory h,,, uint64 observation, uint64 lastMove, uint64 ops) = u(legH).holdings();
        assertEq(h.length, 2);
        assertEq(h[0].asset, Assets.USD);
        int256 cash = int256(EQUITY) + 400_000 * int256(uint256(PX));
        assertEq(h[0].quantity, cash * 1e12 + 12e18 + 3e18);
        assertEq(h[1].asset, Assets.ETH);
        assertEq(h[1].quantity, -40e18);
        assertEq(observation, vm.getBlockNumber());
        assertEq(lastMove, 0);
        assertEq(ops, _ops());
        assertEq(u(legH).owed(), 0);
    }

    function test_holdingsHaveOneShapeInEveryState() public {
        _shape("fresh");
        _running();
        _position(-400_000, EQUITY);
        _shape("running");
        _stopH();
        _shape("unwinding");
        _flatAndHome();
        _step();
        (, bool unwinding) = _flags();
        assertFalse(unwinding);
        _shape("unwound");
    }

    function _shape(string memory state) internal view {
        (bool ok, bytes memory out) = address(legH).staticcall(abi.encodeCall(IHyperliquidLegUnwind.holdings, ()));
        assertTrue(ok, state);
        // the holdings' offset, sentTo[4], receivedFrom[4], three words, then two holdings
        assertEq(out.length, (12 + 1 + 2 * 2) * 32, state);
        assertEq(uint256(_slice(out, 0)), 12 * 32, state);
        assertEq(uint256(_slice(out, 12)), 2, state);
        assertEq(_slice(out, 13), Assets.USD, state);
        assertEq(_slice(out, 15), Assets.ETH, state);
        int256 most = int256(uint256(2 ** 120));
        for (uint256 i = 14; i <= 16; i += 2) {
            int256 q = int256(uint256(_slice(out, i)));
            assertTrue(q <= most && q >= -most, state);
        }
        for (uint256 i = 9; i < 12; ++i) {
            assertLe(uint256(_slice(out, i)), type(uint64).max, state);
        }
    }

    function _slice(bytes memory b, uint256 word) internal pure returns (bytes32 x) {
        assembly ("memory-safe") {
            x := mload(add(b, add(0x20, mul(word, 0x20))))
        }
    }

    function _cool(address a) internal {
        VmCoolHU(address(vm)).cool(a);
    }

    function _coolAll() internal {
        _cool(address(legH));
        _cool(address(kernel));
        _cool(address(hcImpl));
        _cool(address(hcUnwind));
        _cool(USDC_HYPEREVM);
        _cool(STATE);
        for (uint160 a = 0x800; a <= 0x810; ++a) {
            _cool(address(a));
        }
    }

    /// `status()` within the gas the hub reads a leg with, everything cold, every reading taken: nine
    /// HyperCore reads (the position, DEX 0's summary, spot USDC, the four pinned tokens, HYPE's oracle)
    /// and this contract's USDC. This leg is never beside its hub, so no hub reads it so; kept cheap all
    /// the same.
    function test_statusFitsTheHubsRead() public {
        _stop();
        _flatAndHome();
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), HYPE, RESERVE + 1_000);
        core.setSpot(address(legH), USDE, 1_000);
        _coolAll();
        uint256 g = gasleft();
        LegStatus memory s = u(legH).status();
        uint256 used = g - gasleft();
        assertTrue(s.settled);
        emit log_named_uint("Hyperliquid leg status() gas, cold, through the kernel", used);
        assertLt(used, STATUS_GAS * 19 / 20);
        _coolAll();
        (bool ok, bytes memory out) =
            address(legH).staticcall{gas: STATUS_GAS}(abi.encodeCall(IHyperliquidLegUnwind.status, ()));
        assertTrue(ok);
        assertEq(out.length, 6 * 32, "six words, as the hub reads them");
    }

    function test_theModuleRunsOnlyInALeg() public {
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidLegUnwind(address(hcUnwind)).unwindStep();
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidLegUnwind(address(hcUnwind)).status();
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidLegUnwind(address(hcImpl)).report();
        assertEq(hcUnwind.DEPLOYMENT(), hcImpl.DEPLOYMENT());
        vm.expectRevert(HyperliquidLegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLegUnwind).creationCode, abi.encode(USDC_ARBITRUM)));
    }

    // ── the spot band and residue that never fills ───────────────────────────────────────────────────

    /// Pinned token `i`'s offers at the widest band: the first's time and balance, the last's time, how many.
    function _offer(uint256 i) internal view returns (uint40 firstAt, uint40 lastAt, uint64 firstBalance, uint8 count) {
        uint256 w = uint256(vm.load(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 10 + i)));
        return (uint40(w), uint40(w >> 40), uint64(w >> 80), uint8(w >> 144));
    }

    function _lastLimit() internal view returns (uint64 px) {
        (,, px,,,,) = _lastOrder();
    }

    /// Sales and the status's judgement widen together on the spot band, from the first spot order.
    function test_residueIsSoldAndJudgedOnTheSameWideningBand() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), USDE, 50e8);
        vm.warp(vm.getBlockTimestamp() + 1 days); // nobody drove it: no widening yet
        _step();
        assertEq(_lastLimit(), 99_500_000, "the first sale at the order bound");
        core.setSpot(address(legH), USDE, 0);
        // $10.06 sells at 0.995 ($10.0097): held, not quarantined
        core.setSpot(address(legH), USDT0, 10.06e8);
        assertFalse(u(legH).status().settled);
        assertFalse(u(legH).status().quarantined);
        // six hours after the first sale the band is 1 %: $9.96 at the limit, neither sold nor held
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        vm.roll(vm.getBlockNumber() + 20);
        core.setSpot(address(legH), USDE, 50e8);
        uint256 n = _count();
        _step();
        assertEq(_count(), n + 1, "USDE sold, USDT0 not offered");
        (uint32 asset,, uint64 px,,,,) = _orderAt(n);
        assertEq(asset, 10_000 + 150);
        assertEq(px, 99_000_000);
        assertTrue(u(legH).status().quarantined);
        assertFalse(u(legH).status().settled, "USDE still there");
        // the route's sale by anyone is priced on the same band
        vm.roll(vm.getBlockNumber() + 20);
        vm.prank(STRANGER);
        r(legH).sellResidue(1);
        assertEq(_lastLimit(), 99_000_000);
        core.setSpot(address(legH), USDE, 0);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
    }

    /// USDT0 offered once, then the band widened to its cap (19 periods after the first sale).
    function _toCap() internal {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), USDT0, 50e8);
        _step();
        vm.warp(vm.getBlockTimestamp() + 19 * 6 hours);
        vm.roll(vm.getBlockNumber() + 20);
    }

    function test_aResidueThatNeverFillsIsQuarantinedAndTheLegSettles() public {
        _toCap();
        _step();
        assertEq(_lastLimit(), 90_000_000, "the widest band: 10 %");
        (uint40 firstAt, uint40 lastAt, uint64 firstBalance, uint8 count) = _offer(2);
        assertEq(firstAt, vm.getBlockTimestamp());
        assertEq(lastAt, firstAt);
        assertEq(firstBalance, 50e8);
        assertEq(count, 1);
        uint256 t0 = vm.getBlockTimestamp();
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        vm.warp(t0 + 24 hours - 1);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        (,,, count) = _offer(2);
        assertEq(count, 3);
        assertFalse(u(legH).status().quarantined, "three offers, but within a day");
        assertFalse(u(legH).status().settled);
        vm.warp(t0 + 24 hours);
        vm.roll(vm.getBlockNumber() + 20);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        LegStatus memory s = u(legH).status();
        assertTrue(s.settled && s.quarantined);
        // still offered by anyone afterwards
        vm.roll(vm.getBlockNumber() + 20);
        uint256 n = _count();
        _step();
        assertEq(_count(), n + 1);
        // never the position: a perp that won't close holds the leg however long
        core.setPosition(address(legH), uint16(PERP), -1);
        assertFalse(u(legH).status().settled);
    }

    /// A residue quarantined in an unwind stays quarantined only while anyone may act: once the owner's
    /// key allows the leg again its old offers read nothing, and a run's leg holding the token is not
    /// settled.
    function test_aReAllowedLegNeverReadsItsOldOffersAsQuarantine() public {
        _toCap();
        uint256 t0 = vm.getBlockTimestamp();
        _step();
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        vm.warp(t0 + 24 hours);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertTrue(u(legH).status().quarantined, "quarantined while stopped");
        _ownerAllow(address(legH), Domains.HYPEREVM);
        LegStatus memory s = u(legH).status();
        assertFalse(s.revoked);
        assertFalse(s.quarantined, "allowed: no quarantine");
        assertFalse(s.settled, "its USDT0 is held, not quarantined");
    }

    function test_aStrangersTopUpCannotHurryTheQuarantine() public {
        _toCap();
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i; i < 6; ++i) {
            core.setSpot(address(legH), USDT0, uint64(50e8 + i * 1e8)); // a stranger adds a dollar each time
            _step();
            vm.roll(vm.getBlockNumber() + 20);
        }
        (uint40 firstAt,, uint64 firstBalance, uint8 count) = _offer(2);
        assertEq(firstAt, t0);
        assertEq(firstBalance, 50e8, "the first offer's balance stands");
        assertEq(count, 6);
        vm.warp(t0 + 24 hours - 1);
        assertFalse(u(legH).status().quarantined, "the day is what counts, not the offers");
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertFalse(u(legH).status().quarantined);
        vm.warp(t0 + 24 hours);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertTrue(u(legH).status().quarantined);
    }

    function test_aBalanceThatFellCountsTheOffersAfresh() public {
        _toCap();
        uint256 t0 = vm.getBlockTimestamp();
        _step();
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        // part of it filled: the offers count from the next, and nothing else restarts
        vm.warp(t0 + 23 hours);
        vm.roll(vm.getBlockNumber() + 20);
        core.setSpot(address(legH), USDT0, 30e8);
        _step();
        assertEq(_lastLimit(), 90_000_000, "the band stays at its cap");
        (uint40 firstAt,, uint64 firstBalance, uint8 count) = _offer(2);
        assertEq(firstAt, t0 + 23 hours);
        assertEq(firstBalance, 30e8);
        assertEq(count, 1);
        vm.warp(t0 + 25 hours);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertFalse(u(legH).status().quarantined, "a day from the first offer, not from the fall");
        vm.warp(t0 + 47 hours);
        vm.roll(vm.getBlockNumber() + 20);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        assertTrue(u(legH).status().quarantined);
        // a balance under the first offer's, not yet offered again, is not stale
        core.setSpot(address(legH), USDT0, 29e8);
        assertFalse(u(legH).status().quarantined);
        core.setSpot(address(legH), USDT0, 30e8);
        assertTrue(u(legH).status().quarantined);
    }

    // ── HYPE and spot USDC that can't move ───────────────────────────────────────────────────────────

    function test_purchasesArePricedAtTheSpotBandThreeEachStep() public {
        _stop();
        _flatAndHome();
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), 0, 100e8);
        uint256 n = _count();
        for (uint256 i; i < 4; ++i) {
            vm.roll(vm.getBlockNumber() + 20);
            _step();
        }
        assertEq(_count(), n + 3, "three in the band's first step");
        // six hours after the first purchase: the band's next step, at its wider price
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        for (uint256 i; i < 4; ++i) {
            vm.roll(vm.getBlockNumber() + 20);
            _step();
        }
        assertEq(_count(), n + 6, "three more");
        (uint32 asset, bool isBuy, uint64 px, uint64 sz,,,) = _orderAt(n + 3);
        assertEq(asset, 10_000 + 107);
        assertTrue(isBuy);
        assertEq(px, HyperCore.boundedPx(40e8, 2 * ORDER_BP, true, 6));
        assertEq(px, 40.4e8);
        assertEq(sz, 25e6);
        (,, uint32 step,,,) = _clocks();
        assertEq(step, 1);
    }

    function test_spotUsdcThatCannotMoveIsQuarantined() public {
        _stop();
        _flatAndHome();
        core.setOracle(HYPE_PERP, 400_000, 2); // a purchase costs $10.05
        core.setSpot(address(legH), 0, 11e8);
        assertFalse(u(legH).status().settled, "enough to buy the fee's HYPE");
        core.setSpot(address(legH), 0, 9e8);
        core.setSpot(address(legH), HYPE, RESERVE);
        assertFalse(u(legH).status().settled, "HYPE there: it moves");
        core.setSpot(address(legH), HYPE, 0);
        LegStatus memory s = u(legH).status();
        assertTrue(s.settled && s.quarantined, "no HYPE and too little to buy it");
        // HYPE unpriced: nothing is known of a purchase's cost, so no amount is quarantined
        core.setSpot(address(legH), 0, 50e8);
        core.setOracle(HYPE_PERP, 0, 2);
        s = u(legH).status();
        assertFalse(s.settled, "$50 with HYPE unpriced");
        assertFalse(s.quarantined);
        core.setSpot(address(legH), 0, 9e8);
        assertFalse(u(legH).status().settled, "nor $9");
        vm.etch(HyperCore.PX_ORACLE, type(FailingPrecompile).runtimeCode);
        assertFalse(u(legH).status().settled, "a failing oracle read either");
        _step();
        (, bool unwinding) = _flags();
        assertTrue(unwinding, "the unwind holds");
        vm.etch(HyperCore.PX_ORACLE, address(0x800).code);
        core.setOracle(HYPE_PERP, 400_000, 2);
        // at the widest band a purchase costs $10.12: the most spot USDC ever quarantined at $40
        core.setSpot(address(legH), 0, 50e8);
        _step();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (,, uint256 capCost) = _purchaseAt(1_000);
        assertEq(capCost, 1_012_000_000);
        core.setSpot(address(legH), 0, uint64(capCost));
        assertFalse(u(legH).status().settled, "a purchase's cost is enough to buy");
        core.setSpot(address(legH), 0, uint64(capCost - 1));
        s = u(legH).status();
        assertTrue(s.settled && s.quarantined);
        core.setSpot(address(legH), 0, 9e8);
        uint256 n = _count();
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        assertEq(_count(), n, "nothing bought, nothing sent");
    }

    /// An account that never paid its first outgoing transfer's fee drops every send of a balance under
    /// that fee: once a send's read has not fallen past HyperCore's settling, the balance is quarantined
    /// and the unwind ends, and a top-up to the fee's allowance moves it again.
    function test_aSendDroppedForTheFirstFeeIsQuarantined() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 102e6); // 1.02 USDC: under the first transfer's fee
        assertFalse(u(legH).status().settled, "not sent yet: it may move");
        uint256 n = _count();
        _step();
        _assertToEvm(n, 102e6);
        // HyperCore dropped it: the read has not fallen
        vm.roll(vm.getBlockNumber() + 20);
        assertFalse(u(legH).status().settled, "HyperCore's settling not over");
        core.setL1Block(core.l1Block() + 50);
        LegStatus memory s = u(legH).status();
        assertTrue(s.settled && s.quarantined, "a dropped send's balance under the fee");
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        assertEq(_count(), n + 1, "not sent again");
        // a top-up to the fee's allowance moves it: the send keeps the fee back
        core.setSpot(address(legH), 0, 102e6 + 105_000_000);
        assertFalse(u(legH).status().settled, "it moves again");
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToEvm(n + 1, 102e6);
        // any other change of the read is sent whole, never held as dropped
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + 50);
        core.setSpot(address(legH), 0, 104e6);
        assertFalse(u(legH).status().settled);
    }

    /// A send's read is evidence for that send only: a later balance equal to it is sent, never held as
    /// dropped, once a step saw the read fall (the send landed), and in a later unwind.
    function test_anOldSendsReadNeverHoldsALaterBalance() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 102e6);
        uint256 n = _count();
        _step();
        _assertToEvm(n, 102e6);
        // it landed: spot reads nothing, a step sees it, and the unwind ends
        core.setSpot(address(legH), 0, 0);
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + 50);
        _step();
        (, bool unwinding) = _flags();
        assertFalse(unwinding, "settled");
        // another 1.02 USDC on spot: a balance to send, not a dropped one
        core.setSpot(address(legH), 0, 102e6);
        assertFalse(u(legH).status().settled, "it can move");
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToEvm(n + 1, 102e6);
        // HyperCore drops this one, and the unwind ends with it quarantined
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + 50);
        assertTrue(u(legH).status().quarantined, "dropped: quarantined");
        _step();
        assertEq(_count(), n + 2, "not resent");
        // a new unwind (the escape hatch's, the owner's remote stop being no longer offered): the old send's
        // read is no evidence in it
        _hatchHere();
        assertFalse(u(legH).status().settled, "a new unwind tries it afresh");
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToEvm(n + 2, 102e6);
    }

    /// A send that landed is forgotten however the unwind ends: here by `sendHome`, which reads no spot
    /// balance to move. A later 1.02 USDC is then sent, never held as dropped.
    function test_anUnwindEndedBySendHomeForgetsALandedSend() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 102e6);
        uint256 n = _count();
        _step();
        _assertToEvm(n, 102e6);
        // it landed on HyperEVM; past both settling windows, anyone's sendHome ends the unwind
        core.setSpot(address(legH), 0, 0);
        _usdcH().mint(address(legH), 1.02e6);
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + 50);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        vm.prank(STRANGER);
        u(legH).sendHome();
        core.setSpot(address(legH), 0, 102e6);
        assertFalse(u(legH).status().settled, "a later 1.02: it can move");
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToEvm(n + 1, 102e6);
    }

    /// Late recoveries after the unwind ended, the leg still revoked: each 1.02 USDC is sent, lands and goes
    /// home by `sendHome`, and the next 1.02 is sent too, never held as dropped.
    function test_lateRecoveriesThroughSendHomeAreNeverHeldAsDropped() public {
        _stop();
        _flatAndHome();
        core.setSpot(address(legH), HYPE, RESERVE);
        uint256 n = _count();
        for (uint256 i; i < 3; ++i) {
            core.setSpot(address(legH), 0, 102e6);
            assertFalse(u(legH).status().settled, "it can move");
            vm.roll(vm.getBlockNumber() + 20);
            _step();
            _assertToEvm(n + i, 102e6);
            // it landed on HyperEVM; anyone's sendHome forwards it
            core.setSpot(address(legH), 0, 0);
            _usdcH().mint(address(legH), 1.02e6);
            vm.roll(vm.getBlockNumber() + 20);
            core.setL1Block(core.l1Block() + 50);
            vm.prank(STRANGER);
            u(legH).sendHome();
            assertTrue(u(legH).status().settled);
        }
        (, bool unwinding) = _flags();
        assertFalse(unwinding, "ended at the first, still revoked");
    }

    /// A HYPE purchase at $40 and `bandBp`: its limit, its steps and its cost in Core wei of USDC.
    function _purchaseAt(uint256 bandBp) internal pure returns (uint64 limit, uint64 steps, uint256 cost) {
        limit = HyperCore.boundedPx(40e8, bandBp, true, 6);
        steps = uint64((uint256(10e8) * 100 + limit - 1) / limit);
        cost = uint256(steps) * limit / 100;
    }

    // ── dust, failed reads, a flat perp with notional, a re-stop ─────────────────────────────────────

    function test_dustStaysAStrangersWeiBuysNoTransfer() public {
        _stop();
        _flatAndHome();
        _usdcH().mint(address(legH), 1);
        _step();
        assertEq(_sentHome(), 0, "1 wei stays");
        (, bool unwinding) = _flags();
        assertFalse(unwinding, "dust: settled");
        _usdcH().mint(address(legH), 999_999);
        vm.prank(STRANGER);
        u(legH).sendHome();
        assertEq(_sentHome(), 0, "1 USDC stays");
        _usdcH().mint(address(legH), 1);
        vm.prank(STRANGER);
        u(legH).sendHome();
        assertEq(_sentHome(), 1_000_001);
    }

    /// While the leg runs only the run's key reports, so no stranger's report can take the place of the
    /// one a valuation reads; anyone reports once it is stopped.
    function test_onlyTheKeyReportsWhileTheLegRuns() public {
        _running();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        u(legH).report();
        vm.prank(_key());
        u(legH).report();
        _stopH();
        vm.prank(STRANGER);
        u(legH).report();
    }

    function test_holdingsRevertWhenAReadFails() public {
        _running();
        _position(-400_000, EQUITY);
        vm.etch(HyperCore.PX_MARGIN_SUMMARY, type(FailingPrecompile).runtimeCode);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_MARGIN_SUMMARY));
        u(legH).holdings();
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_MARGIN_SUMMARY));
        u(legH).report();
        vm.etch(HyperCore.PX_MARGIN_SUMMARY, address(0x800).code);
        vm.etch(HyperCore.PX_MARK, type(FailingPrecompile).runtimeCode);
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_MARK));
        u(legH).holdings();
    }

    function test_noPositionButNotionalKeepsTheMarginOnDexZero() public {
        _stop();
        _flatAndHome();
        core.setMargin(0, address(legH), 900e6, 0, 100e6);
        core.setWithdrawable(address(legH), 900e6);
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 50e8);
        uint256 n = _count();
        _step();
        assertEq(_count(), n, "DEX 0 shows notional: nothing moves");
        assertFalse(u(legH).status().settled);
        core.setMargin(0, address(legH), 900e6, 0, 0);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        _assertToSpot(n, 900e6);
    }

    /// A stop seconds after the key's `fromMargin`: its money is in flight, off HyperCore and not yet on
    /// HyperEVM, so every reading is empty; the leg is not settled until HyperCore's clock has run 50
    /// blocks past the move, by which time the money shows on HyperEVM and goes home.
    function test_aStopJustAfterTheKeysMoveWaitsOnHyperCoresClock() public {
        _running();
        core.setMargin(0, address(legH), 100e6, 0, 0);
        vm.prank(_key());
        mg(legH).fromMargin(100e6);
        (,,,,, uint64 l1At) = _clocks();
        assertEq(l1At, 1_000, "the key's move records HyperCore's block");
        // HyperCore applied both actions; HyperEVM's credit not yet seen
        core.setMargin(0, address(legH), 0, 0, 0);
        _stopH();
        vm.roll(vm.getBlockNumber() + 3);
        assertFalse(u(legH).status().settled, "in flight: HyperCore's clock has not run");
        _step();
        (, bool unwinding) = _flags();
        assertTrue(unwinding);
        core.setL1Block(1_030);
        _usdcH().mint(address(legH), 100e6); // it lands
        core.setL1Block(1_049);
        assertFalse(u(legH).status().settled);
        core.setL1Block(1_050);
        assertFalse(u(legH).status().settled, "the money shows on HyperEVM");
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        assertEq(_sentHome(), 100e6);
    }

    /// Each of the key's moves records HyperCore's block. With the clock unreadable, `fromMargin` and
    /// `prime` are refused, and `toMargin`, which protects a position, goes recorded as never settling until
    /// a later move is timed.
    function test_theKeysMovesRecordHyperCoresClock() public {
        _running();
        core.setMargin(0, address(legH), 100e6, 0, 0);
        _usdcH().mint(address(legH), 50e6);
        core.setL1Block(2_000);
        vm.prank(_key());
        mg(legH).toMargin(50e6);
        (,,,,, uint64 l1At) = _clocks();
        assertEq(l1At, 2_000, "toMargin");
        core.setL1Block(3_000);
        vm.prank(_key());
        mg(legH).prime();
        (,,,,, l1At) = _clocks();
        assertEq(l1At, 3_000, "prime");
        core.setL1Block(4_000);
        core.setSpot(address(legH), 0, 10e8);
        vm.prank(_key());
        mg(legH).fromMargin(10e6); // spot covers it: no margin out, only the send
        (,,,,, l1At) = _clocks();
        assertEq(l1At, 4_000, "fromMargin");
        _usdcH().mint(address(legH), 10e6);
        core.setL1Block(0);
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_L1_BLOCK));
        mg(legH).fromMargin(10e6);
        vm.prank(_key());
        vm.expectRevert(abi.encodeWithSelector(HyperCore.PrecompileFailed.selector, HyperCore.PX_L1_BLOCK));
        mg(legH).prime();
        vm.prank(_key());
        mg(legH).toMargin(10e6);
        (,,,,, l1At) = _clocks();
        assertEq(l1At, type(uint64).max, "toMargin goes, never settling as recorded");
        // a later move that is timed overwrites it
        core.setL1Block(5_000);
        vm.prank(_key());
        mg(legH).fromMargin(10e6);
        (,,,,, l1At) = _clocks();
        assertEq(l1At, 5_000);
    }

    /// A `toMargin` with HyperCore's clock unreadable holds the leg unsettled, however long, until a step
    /// times it (here the unwind's own timed send overwrites it) and that settles.
    function test_aToMarginWithoutAClockHoldsTheLegUntilATimedMove() public {
        _running();
        _usdcH().mint(address(legH), 50e6);
        core.setL1Block(0);
        vm.prank(_key());
        mg(legH).toMargin(50e6);
        _stopH();
        _flatAndHome();
        core.setL1Block(1_000_000);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        assertFalse(u(legH).status().settled, "the move was never timed");
        // the deposit landed on DEX 0 and came to spot: the unwind's send to HyperEVM is timed
        core.setSpot(address(legH), HYPE, RESERVE);
        core.setSpot(address(legH), 0, 50e8);
        _step();
        (,,,,, uint64 l1At) = _clocks();
        assertEq(l1At, 1_000_000);
        core.setSpot(address(legH), 0, 0);
        _usdcH().mint(address(legH), 50e6);
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(1_000_050);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
        assertEq(_sentHome(), 50e6);
    }

    /// A `toMargin` with HyperCore's clock unreadable, then nothing left for the unwind to send: once the
    /// clock reads again, the unwind's next step times the move at that read, and the leg settles when
    /// HyperCore's settling from it is over (rather than never).
    function test_aClockReadAgainTimesAnUntimedMove() public {
        _running();
        _usdcH().mint(address(legH), 50e6);
        core.setL1Block(0);
        vm.prank(_key());
        mg(legH).toMargin(50e6);
        _stopH();
        _flatAndHome();
        _step();
        (,,,,, uint64 l1At) = _clocks();
        assertEq(l1At, type(uint64).max, "no clock yet: untimed");
        core.setL1Block(1_000_000);
        assertFalse(u(legH).status().settled, "untimed until a step reads the clock");
        _step();
        (,,,,, l1At) = _clocks();
        assertEq(l1At, 1_000_000, "timed at the clock's first read");
        core.setL1Block(1_000_049);
        assertFalse(u(legH).status().settled, "HyperCore's settling from that read");
        core.setL1Block(1_000_050);
        vm.expectEmit(address(legH));
        emit MemberState.Unwound(2);
        _step();
    }

    /// The unwind ends and a remote key stops the run again in the same second: a new unwind, counted
    /// afresh, though it starts at the same time as the last.
    function test_theCountersResetAcrossAReStopInTheSameSecond() public {
        _stop();
        _flatAndHome();
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), 0, 100e8);
        for (uint256 i; i < 3; ++i) {
            vm.roll(vm.getBlockNumber() + 20);
            _step();
        }
        assertEq(_purchases(), 3);
        core.setSpot(address(legH), 0, 0);
        core.setSpot(address(legH), HYPE, RESERVE);
        _step();
        (,,, bool ended, uint64 startedFor,) = _clocks();
        assertTrue(ended);
        (,,, bool revoked, bool unwinding, uint64 startedAt,) = legH.control();
        assertFalse(unwinding);
        _hatchHere();
        uint64 again;
        (,,, revoked, unwinding, again,) = legH.control();
        assertTrue(revoked && unwinding);
        assertEq(again, startedAt, "the same second");
        assertEq(startedFor, startedAt);
        core.setSpot(address(legH), 0, 100e8);
        core.setSpot(address(legH), HYPE, 0);
        vm.roll(vm.getBlockNumber() + 20);
        uint256 n = _count();
        _step();
        assertEq(_count(), n + 1, "a purchase in the new unwind");
        assertEq(_purchases(), 1);
        (,,, ended,,) = _clocks();
        assertFalse(ended);
    }
}
