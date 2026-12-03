// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {MemberState} from "../src/MemberState.sol";
import {Domains} from "./Helpers.sol";

/*
 * The unwind's capped close: the same step as the whole close, its order at most the caller's size in
 * whole size steps; paced by a kind of its own, so that no capped close delays the whole close; nothing
 * sent and no pace taken for a part of the position under Hyperliquid's $10 minimum; and, once the
 * position is flat, the rest of the step as the whole close runs it, to the unwind's end.
 */
contract HyperliquidLegUnwindAtMostTest is HyperCoreWorld {
    /// Hyperliquid's $10 minimum in size steps at the world's oracle price ($2,500, one step $0.25).
    uint64 internal constant MIN_STEPS = 40;

    function u() internal view returns (IHyperliquidLegUnwind) {
        return IHyperliquidLegUnwind(address(legH));
    }

    /// The strategy stopped by its owner with a short of `steps` size steps open.
    function _stoppedShort(int64 steps) internal {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-steps, EQUITY);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
    }

    /// The size (1e-8) of the order the last call sent, none when it sent no order.
    function _sent(uint256 before) internal view returns (uint64) {
        if (_count() == before) return 0;
        (uint24 id, bytes memory body) = _action(before);
        assertEq(id, 1, "an order");
        (, bool isBuy,, uint64 sz, bool ro,,) = abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
        assertTrue(isBuy, "a short is closed by a purchase");
        assertTrue(ro, "reduce-only");
        return sz;
    }

    function _atMost(uint64 maxSteps) internal returns (uint64) {
        uint256 n = _count();
        vm.prank(STRANGER);
        u().unwindStepAtMost(maxSteps);
        return _sent(n);
    }

    function _whole() internal returns (uint64) {
        uint256 n = _count();
        vm.prank(STRANGER);
        u().unwindStep();
        return _sent(n);
    }

    function test_aCappedCloseSendsTheCap() public {
        _stoppedShort(400_000);
        assertEq(_atMost(1_000), 1_000 * STEP, "the cap, in size steps");
    }

    function test_aCapAboveThePositionSendsThePosition() public {
        _stoppedShort(400_000);
        assertEq(_atMost(type(uint64).max), 400_000 * STEP, "the whole position");
    }

    /// The cap never lifts the whole close's own bound.
    function test_theCapNeverPassesTheValueBound() public {
        uint64 most = uint64(uint256(15_000_000) * 1e6 / PX);
        _stoppedShort(int64(most) * 2);
        assertEq(_atMost(most * 2), most * STEP, "the value bound");
    }

    /// Capped closes and the whole close are paced apart: a capped close never delays the whole one.
    function test_aCappedCloseNeverDelaysTheWholeClose() public {
        _stoppedShort(400_000);
        assertEq(_atMost(1_000), 1_000 * STEP, "a capped close");
        assertEq(_whole(), 400_000 * STEP, "the whole close goes in the same block");
    }

    function test_cappedClosesArePacedByTheirOwnKind() public {
        _stoppedShort(400_000);
        assertEq(_atMost(1_000), 1_000 * STEP, "the first");
        assertEq(_atMost(1_000), 0, "the next waits its pace");
        vm.roll(vm.getBlockNumber() + 20);
        assertEq(_atMost(1_000), 1_000 * STEP, "then goes");
    }

    /// A part of the position under the minimum is refused unsent, and takes no pace: the next capped
    /// close in the same block goes.
    function test_aPartUnderTheMinimumSendsNothingAndTakesNoPace() public {
        _stoppedShort(400_000);
        assertEq(_atMost(MIN_STEPS - 1), 0, "under $10: nothing");
        assertEq(_atMost(0), 0, "a zero cap: nothing");
        assertEq(_atMost(MIN_STEPS), MIN_STEPS * STEP, "at $10: sent, in the same block");
    }

    /// Valued at the order's own limit too: a part worth $10 at the oracle but under it at a limit below
    /// the oracle (a mark under it) is refused unsent, and takes no pace.
    function test_aPartUnderTheMinimumAtItsLimitSendsNothing() public {
        _stoppedShort(400_000);
        core.setMark(PERP, PX - PX / 100); // the mark 1 % under the oracle: the buy's limit under $2,500
        assertEq(_atMost(MIN_STEPS), 0, "$10 at the oracle, under it at the limit: nothing");
        assertEq(_atMost(MIN_STEPS + 1), (MIN_STEPS + 1) * STEP, "over $10 at the limit: sent, in the same block");
    }

    /// The whole remainder goes whatever its value: nothing else can close it.
    function test_aRemainderUnderTheMinimumStillCloses() public {
        _stoppedShort(10);
        assertEq(_atMost(10), 10 * STEP, "the whole remainder");
    }

    /// Closed in capped pieces, the position goes flat; then the capped step runs the rest of the unwind
    /// as the whole one does, to its end.
    function test_cappedStepsCloseAndEndTheUnwind() public {
        _stoppedShort(3_000);
        for (uint256 i; i < 3; ++i) {
            assertEq(_atMost(1_000), 1_000 * STEP, "one piece");
            core.setPosition(address(legH), uint16(PERP), -int64(uint64(2 - i)) * 1_000); // the fill
            vm.roll(vm.getBlockNumber() + 20);
        }
        assertEq(_atMost(1_000), 0, "flat: no order");
        // the account empty on HyperCore and its USDC home, past the last move's settling
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setWithdrawable(address(legH), 0);
        core.setSpot(address(legH), 0, 0);
        vm.roll(vm.getBlockNumber() + 20);
        vm.recordLogs();
        vm.prank(STRANGER);
        u().unwindStepAtMost(1_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool ended;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(legH) && logs[i].topics[0] == MemberState.Unwound.selector) ended = true;
        }
        assertTrue(ended, "the capped step ends the unwind once settled");
    }

    /// Anyone, but only while the leg is unwinding or revoked.
    function test_onlyOnceStopped() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-400_000, EQUITY);
        vm.prank(STRANGER);
        vm.expectRevert();
        u().unwindStepAtMost(1_000);
    }
}
