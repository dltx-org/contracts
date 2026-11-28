// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockCoreWriter} from "./mocks/Mocks.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {HyperliquidLegState, HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";

/*
 * The Hyperliquid leg's local exit: once DLTX is gone (the registry stopped the leg's group), the leg
 * revoked, flat and with no move of money outstanding, anyone has the leg pay its owner its HyperEVM USDC
 * and HYPE, move DEX 0's withdrawable USDC to its own spot, and send by CoreWriter `sendAsset` to the
 * owner's own HyperCore account its spot USDC, HYPE and pinned stablecoins. Each is a move: no call sends
 * again inside HyperCore's window, and after it a call reads the balances anew and sends what is still
 * there, spot USDC by the unwind's rule for the account's first transfer fee. From the first local exit
 * on, the unwind moves no money of its own.
 */
contract LocalExitHyperliquidTest is HyperCoreWorld {
    uint32 internal constant SPOT_DEX = type(uint32).max;
    uint64 internal constant HYPE = 150;
    uint64 internal constant USDE = 235;
    uint64 internal constant USDT0 = 268;
    uint64 internal constant USDH = 360;
    uint64 internal constant L1 = 1_000;

    function _x() internal view returns (HyperliquidLegMargin) {
        return HyperliquidLegMargin(address(legH));
    }

    function _u() internal view returns (IHyperliquidLegUnwind) {
        return IHyperliquidLegUnwind(address(legH));
    }

    function _sentHome() internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = legH.counters();
        return sentTo[0];
    }

    function _moveL1() internal view returns (uint64) {
        // the layout's word 9 holds `moveL1` at byte 23
        return uint64(uint256(vm.load(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 9))) >> 184);
    }

    /// The leg running, then stopped by its owner at the hub, flat on HyperCore, the registry's group
    /// stopped, HyperCore's clock at `L1`; the world on HyperEVM.
    function _stopped() internal {
        _run(hubH);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setL1Block(L1);
        vm.roll(vm.getBlockNumber() + 10);
        reg.setStopped(GROUP, true);
    }

    /// HyperCore balances to send: $500 withdrawable on DEX 0, 300 USDC, 2 HYPE, 10 USDE and 5 USDH on
    /// spot (1 USDH held by an order).
    function _coreBalances() internal {
        core.setWithdrawable(address(legH), 500e6);
        core.setSpot(address(legH), 0, 300e8);
        core.setSpot(address(legH), HYPE, 2e8);
        core.setSpot(address(legH), USDE, 10e8);
        core.setSpot(address(legH), USDH, 5e8);
        core.setHold(address(legH), USDH, 1e8);
    }

    /// Action `i` is a `sendAsset` to the owner from `src` to the owner's spot, of `amount` of `token`.
    function _assertSent(uint256 i, uint32 src, uint64 token, uint64 amount) internal view {
        (address to, address sub, uint32 s, uint32 d, uint64 t, uint64 a) = MockCoreWriter(CORE_WRITER).sendAssetAt(i);
        assertEq(to, OWNER, "to the owner");
        assertEq(sub, address(0));
        assertEq(s, src, "from");
        assertEq(d, SPOT_DEX, "to the owner's spot");
        assertEq(t, token, "the token");
        assertEq(a, amount, "the amount");
    }

    /// Action `i` moves `ntl` (USD × 1e6) of DEX 0's withdrawable margin to the leg's own spot.
    function _assertToSpot(uint256 i, uint64 ntl) internal view {
        assertEq(
            MockCoreWriter(CORE_WRITER).action(i).data, abi.encodePacked(uint8(1), uint24(7), abi.encode(ntl, false))
        );
    }

    /// Past the move's window: the HyperEVM blocks and HyperCore's.
    function _pastWindow() internal {
        vm.roll(vm.getBlockNumber() + 3);
        core.setL1Block(core.l1Block() + 50);
    }

    // ── the gate ─────────────────────────────────────────────────────────────────────────────────────

    function test_refusedWhileTheKeyMayAct() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        reg.setStopped(GROUP, true);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _x().localExit();
    }

    function test_refusedWhileTheGroupRuns() public {
        _stopped();
        reg.setStopped(GROUP, false);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        _x().localExit();
    }

    /// A local exit once begun finishes though the group's key checks in again between its calls: the
    /// margin moved to spot by the first call reaches the owner by the next, the leg still revoked.
    function test_aBegunLocalExitFinishesAfterACheckIn() public {
        _stopped();
        MockCoreWriter(CORE_WRITER).playFirstFee(0); // HyperCore applies each action, no first-send fee
        core.setWithdrawable(address(legH), 500e6);
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(core.withdrawableOf(address(legH)), 0, "the margin moved to spot");
        reg.setStopped(GROUP, false);
        for (uint256 i; i < 2; ++i) {
            _pastWindow();
            vm.prank(STRANGER);
            _x().localExit();
        }
        assertEq(core.spot(address(legH), 0), 0, "sent on to the owner");
        (,,, bool revoked,,,) = legH.control();
        assertTrue(revoked, "still revoked: the key acts no more");
    }

    function test_refusedWithAPositionOpen() public {
        _stopped();
        _position(-10, EQUITY);
        assertFalse(_x().exitReady());
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _x().localExit();
        // a position that can't be read is none only while DEX 0 shows no notional
        core.setPosition(address(legH), uint16(PERP), 0);
        core.setMargin(0, address(legH), 0, 0, 1);
        assertFalse(_x().exitReady(), "notional on DEX 0");
    }

    /// The key's move of money still in its window: not ready until both clocks passed it.
    function test_refusedWhileAMoveIsOutstanding() public {
        _stopped();
        vm.store(address(legH), bytes32(uint256(TransferStore.SLOT) + 13), bytes32(uint256(vm.getBlockNumber()) << 128));
        vm.store(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 9), bytes32(uint256(L1) << 184));
        assertFalse(_x().exitReady(), "inside the HyperEVM window");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _x().localExit();
        vm.roll(vm.getBlockNumber() + 3);
        assertFalse(_x().exitReady(), "inside HyperCore's window");
        core.setL1Block(L1 + 50);
        assertTrue(_x().exitReady(), "both windows passed");
        core.setL1Block(0);
        assertFalse(_x().exitReady(), "HyperCore's clock unreadable");
    }

    // ── what it pays and sends ───────────────────────────────────────────────────────────────────────

    function test_paysHyperEvmAndSendsEveryHyperCoreBalance() public {
        _stopped();
        _usdcH().mint(address(legH), 40e6);
        vm.deal(address(legH), 3 ether);
        _coreBalances();
        uint256 n = _count();
        vm.expectEmit(address(legH));
        emit MemberState.LocalExitPaid(USDC_HYPEREVM, 40e6);
        vm.expectEmit(address(legH));
        emit MemberState.LocalExitPaid(address(0), 3 ether);
        vm.expectEmit(address(legH));
        emit HyperliquidLegState.LocalExitSent(0, 300e8);
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_usdcH().balanceOf(OWNER), 40e6, "HyperEVM USDC");
        assertEq(OWNER.balance, 3 ether, "HyperEVM HYPE");
        assertEq(_count(), n + 5, "five actions");
        _assertToSpot(n, 500e6); // DEX 0's withdrawable, to the leg's spot: the next call sends it on
        _assertSent(n + 1, SPOT_DEX, 0, 300e8);
        _assertSent(n + 2, SPOT_DEX, HYPE, 2e8);
        _assertSent(n + 3, SPOT_DEX, USDE, 10e8);
        _assertSent(n + 4, SPOT_DEX, USDH, 4e8); // what the order does not hold
        assertEq(_moveL1(), L1, "recorded as a move at HyperCore's block");
        assertEq(_sentHome(), 0, "nothing counted toward the hub");
    }

    /// A second call inside the window is refused; once it passed, a call reads the balances anew and
    /// sends what is still there: a send HyperCore dropped is sent again (spot USDC, its read not fallen,
    /// less the first transfer fee's allowance), one that landed is not.
    function test_noSecondSendInsideTheWindowThenTheRetry() public {
        _stopped();
        _coreBalances();
        vm.prank(STRANGER);
        _x().localExit();
        assertFalse(_x().exitReady(), "the sends' window");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _x().localExit();
        // HyperCore applied all but the USDC spot send
        core.setWithdrawable(address(legH), 0);
        core.setSpot(address(legH), HYPE, 0);
        core.setSpot(address(legH), USDE, 0);
        core.setSpot(address(legH), USDH, 1e8);
        _pastWindow();
        assertTrue(_x().exitReady());
        uint256 n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_count(), n + 1, "only what is still there");
        _assertSent(n, SPOT_DEX, 0, 300e8 - 105e6);
        // it landed: after the window, nothing left to send, nothing sent
        core.setSpot(address(legH), 0, 0);
        _pastWindow();
        n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_count(), n, "confirmed by the balances, nothing sent");
    }

    /// The mock plays HyperCore: a whole-balance spot send that can't pay the account's first transfer fee
    /// is dropped; the next call, after the window, sends it again.
    function test_aDroppedSendIsSentAgainAfterTheWindow() public {
        _stopped();
        MockCoreWriter(CORE_WRITER).playFirstFee(1e8);
        core.setSpot(address(legH), USDE, 10e8);
        core.setSpot(address(legH), 0, 1e8);
        vm.prank(STRANGER);
        _x().localExit(); // the USDC send can't pay the fee on top and is dropped; USDE pays it and lands
        assertEq(core.spot(address(legH), USDE), 0, "USDE sent");
        assertEq(core.spot(address(legH), 0), 0, "the fee paid from spot USDC");
        _pastWindow();
        uint256 n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_count(), n, "nothing left to send");
        // a credit arrives on HyperCore: the next call after the window sends it
        core.setSpot(address(legH), 0, 25e8);
        _pastWindow();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(core.spot(address(legH), 0), 0, "the late credit sent");
    }

    /// The account's first transfer fee unpaid, with nothing but spot USDC to pay it: the whole balance
    /// can't pay it on top and is dropped; the next send, its read not fallen since, keeps the fee's
    /// allowance back and lands, paying the fee; what it kept back goes whole after it.
    function test_aWholeSpotSendDroppedForTheFeeKeepsTheAllowanceNext() public {
        _stopped();
        MockCoreWriter w = MockCoreWriter(CORE_WRITER);
        w.playFirstFee(1e8);
        core.setSpot(address(legH), 0, 300e8);
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(w.dropped(), 1, "dropped: no fee on top");
        _pastWindow();
        uint256 n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        _assertSent(n, SPOT_DEX, 0, 300e8 - 105e6);
        assertEq(core.spot(address(legH), 0), 5e6, "the fee paid from the allowance kept");
        _pastWindow();
        n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        _assertSent(n, SPOT_DEX, 0, 5e6);
        assertEq(core.spot(address(legH), 0), 0, "all of it sent");
        assertEq(w.dropped(), 1);
    }

    /// DEX 0's margin alone, the fee unpaid: it goes to the leg's own spot (no fee), then on as spot USDC
    /// by the same rule, the fee's allowance kept back once the whole send was dropped.
    function test_theMarginAloneReachesTheOwnerDespiteTheFee() public {
        _stopped();
        MockCoreWriter w = MockCoreWriter(CORE_WRITER);
        w.playFirstFee(1e8);
        core.setWithdrawable(address(legH), 500e6);
        for (uint256 i; i < 3; ++i) {
            vm.prank(STRANGER);
            _x().localExit();
            _pastWindow();
        }
        assertEq(core.withdrawableOf(address(legH)), 0, "the margin moved");
        assertEq(core.spot(address(legH), 0), 0, "and sent");
        assertEq(w.dropped(), 1, "one whole send dropped, then the allowance kept");
    }

    /// Spot USDC under the fee's allowance, its send dropped: the same read is not sent again (it would
    /// be dropped again); a top-up changes the read, and the next send keeps the allowance back.
    function test_aDroppedSendUnderTheAllowanceIsNotSentAgain() public {
        _stopped();
        MockCoreWriter w = MockCoreWriter(CORE_WRITER);
        w.playFirstFee(1e8);
        core.setSpot(address(legH), 0, 50e6);
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(w.dropped(), 1);
        _pastWindow();
        uint256 n = _count();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_count(), n, "not sent again");
        core.setSpot(address(legH), 0, 200e6);
        vm.prank(STRANGER);
        _x().localExit();
        _assertSent(n, SPOT_DEX, 0, 200e6 - 105e6);
        assertEq(core.spot(address(legH), 0), 5e6, "landed, the fee paid");
    }

    /// HyperCore's clock unreadable at the exit: its sends are a move no window times; the leg is not
    /// ready until a step reads the clock again and times it, then the window runs from there.
    function test_anUntimedMoveHoldsUntilAStepTimesIt() public {
        _stopped();
        _coreBalances();
        core.setL1Block(0);
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_moveL1(), type(uint64).max, "untimed");
        core.setL1Block(L1);
        vm.roll(vm.getBlockNumber() + 3);
        assertFalse(_x().exitReady(), "untimed: outstanding");
        vm.prank(STRANGER);
        _u().unwindStep();
        assertEq(_moveL1(), L1, "timed by the step");
        assertFalse(_x().exitReady());
        core.setL1Block(L1 + 50);
        assertTrue(_x().exitReady());
    }

    // ── after it ─────────────────────────────────────────────────────────────────────────────────────

    /// After a local exit the unwind moves no money: no margin to spot, no send to HyperEVM, no sale,
    /// nothing home, even with HyperEVM USDC and spot USDC to move; a late mint is paid by the next call.
    function test_theUnwindMovesNoMoneyAfterALocalExit() public {
        _stopped();
        vm.prank(STRANGER);
        _x().localExit();
        core.setWithdrawable(address(legH), 50e6);
        core.setSpot(address(legH), 0, 80e8);
        core.setSpot(address(legH), HYPE, 1e8);
        core.setSpot(address(legH), USDE, 20e8);
        _usdcH().mint(address(legH), 60e6); // a late Circle mint
        vm.roll(vm.getBlockNumber() + 30);
        uint256 n = _count();
        vm.prank(STRANGER);
        _u().unwindStep();
        vm.prank(STRANGER);
        _u().sendHome();
        assertEq(_count(), n, "no action on HyperCore");
        assertEq(_sentHome(), 0, "nothing home");
        assertEq(_usdcH().balanceOf(address(legH)), 60e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        HyperliquidLegRoute(address(legH)).sellResidue(1);
        _pastWindow();
        vm.prank(STRANGER);
        _x().localExit();
        assertEq(_usdcH().balanceOf(OWNER), 60e6, "the late mint paid by the next call");
        assertEq(_count(), n + 4, "the new HyperCore balances sent");
    }

    /// The owner refuses HYPE, burning the gas it is given: the HYPE stays, the rest goes, within a
    /// bounded gas; the HYPE then goes to spot by anyone's top-up and on HyperCore by the next call.
    function test_aRefusedHypePaymentLeavesTheRest() public {
        _stopped();
        _usdcH().mint(address(legH), 40e6);
        vm.deal(address(legH), 1 ether);
        vm.etch(OWNER, hex"fe");
        uint256 g = gasleft();
        vm.prank(STRANGER);
        _x().localExit();
        assertLt(g - gasleft(), 1_000_000, "bounded");
        assertEq(address(legH).balance, 1 ether, "the HYPE stays");
        assertEq(_usdcH().balanceOf(OWNER), 40e6, "the USDC goes");
        vm.prank(STRANGER);
        legH.topUpHype(1 ether);
        assertEq(address(legH).balance, 0, "to spot");
    }
}
