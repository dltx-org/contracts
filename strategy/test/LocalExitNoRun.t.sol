// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockERC20, MockTransmitter} from "./mocks/Mocks.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {IHubFee} from "../src/interfaces/IHub.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {MemberTypes, Permit, Profile, StopBy, StrategyConfig} from "../src/Types.sol";

/*
 * A leg funded before any run reaches it: made on its chain, it announced itself ready, and its hub sent
 * it money; the owner's run was never relayed there. Once DLTX is gone (every group stopped) and Circle
 * with it, the owner's Stop still stops the leg at run 0, its tell to the hub kept pending (the hub would
 * read it as late), and the local exit pays the owner, at an AAVE V3 leg and at a Hyperliquid leg alike.
 * And while DLTX runs, a leg so stopped starts again as any: the owner's Allow at run 0, then the run.
 *
 * A run recorded while the leg is stopped: it tells the hub a stop of that run, and its group is the
 * leg's from then on, but the local exit stays the stop's, gated on the group the leg was stopped in and
 * holding the unwind's own sends until the owner's Allow. And a stop that revokes the leg tells its hub
 * even when the leg's unwind was already under way (an unwind outlives the Allow and the next run).
 */
contract LocalExitNoRunTest is HyperCoreWorld {
    uint256 internal constant SENT = 600e6;

    /// The strategy of `parts` on `p`: the leg made on its chain, then the hub created and funded with
    /// $1,000 in GROUP, its run 1 never relayed to the leg; the leg's readiness delivered, then the run's
    /// key sends the leg `SENT` and Circle delivers it. The world on Ethereum.
    function _fundedWithNoRun(Part[] memory parts, bytes memory profileBytes)
        internal
        returns (address hub, address leg)
    {
        StrategyConfig memory c = _listed(parts, profileBytes);
        address[] memory members = _addresses(c, 2);
        (hub, leg) = (members[0], members[1]);
        _createOn(parts[1].domain, c);
        on(Domains.ETHEREUM);
        MockERC20(USDC_ETHEREUM).mint(OWNER, 1_000e6);
        vm.prank(OWNER);
        MockERC20(USDC_ETHEREUM).approve(address(builder), 1_000e6);
        OwnerMessages.Run memory r = _createRun(c, OWNER, GROUP);
        bytes memory sig = _createSig(c, r, OWNER_PK);
        vm.prank(OWNER);
        builder.create(c, 1_000e6, r, Permit(0, 0, 0, 0), sig);
        relayAll();
        vm.prank(GROUP_KEY(GROUP));
        IHubFee(hub).send(0, SENT, false, 0);
        relayAll();
        on(parts[1].domain);
        assertEq(_epoch(leg), 0, "no run recorded at the leg");
        on(Domains.ETHEREUM);
        assertEq(_epoch(hub), 1, "the hub's run 1");
    }

    function _listed(Part[] memory parts, bytes memory profileBytes) internal returns (StrategyConfig memory) {
        return _list(parts, abi.decode(profileBytes, (Profile)), bytes32(++made), RELEASE);
    }

    function _epoch(address m) internal view returns (uint64 e) {
        (e,,,,,,) = MemberBase(m).control();
    }

    function _revoked(address m) internal view returns (bool r) {
        (,,, r,,,) = MemberBase(m).control();
    }

    function _aavePair() internal returns (address hub, address leg) {
        Part[] memory parts = _kindOf(arbm.d.memberType, Domains.ARBITRUM, address(arbm.impl), legParams(arbm));
        return _fundedWithNoRun(parts, abi.encode(profileOf(arbm, 30)));
    }

    function _hyperliquidPair() internal returns (address hub, address leg) {
        Part[] memory parts =
            _kindOf(MemberTypes.HYPERCORE, Domains.HYPEREVM, address(hcImpl), hcParamsBytes(hcParams()));
        return _fundedWithNoRun(parts, abi.encode(hcProfileOf(hcSection())));
    }

    /// DLTX gone: every group stopped at the registry, Circle down.
    function _dltxGone() internal {
        for (uint64 g; g < 16; ++g) {
            reg.setStopped(g, true);
        }
        MockTransmitter(TRANSMITTER).setPaused(true);
    }

    /// The leg on chain `d`: the hatch and the local exit both refused before the owner's Stop; then the
    /// owner's Stop (signed when `signed`) stops it at run 0, its tell to the hub pending.
    function _stopUnrun(address leg, uint32 d, bool signed) internal {
        on(d);
        vm.expectRevert(MemberState.NoRun.selector);
        MemberBase(leg).stopStopped();
        KernelMessages.Stop memory st = _stopFor(leg, d);
        assertEq(st.items[0].runEpoch, 0, "the Stop names run 0");
        bytes memory sig = _stopSig(st, OWNER_PK);
        vm.expectEmit(leg);
        emit MemberState.Stopped(0, StopBy.OWNER);
        vm.expectEmit(leg);
        emit MemberState.HubToldPending();
        if (signed) {
            vm.prank(STRANGER);
            Kernel(payable(leg)).ownerStopSigned(st, sig);
        } else {
            vm.prank(OWNER);
            Kernel(payable(leg)).ownerStop();
        }
        assertTrue(_revoked(leg), "the leg stopped at run 0");
        assertEq(_epoch(leg), 0, "its run unmoved");
        (,,,,,, uint64 stops) = MemberBase(leg).control();
        assertEq(stops, 1, "counted");
    }

    // ── the AAVE V3 leg ──────────────────────────────────────────────────────────────────────────────

    function _aaveExit(bool signed) internal {
        (, address leg) = _aavePair();
        on(Domains.ARBITRUM);
        uint256 held = MockERC20(USDC_ARBITRUM).balanceOf(leg);
        assertGt(held, 0, "the leg funded");
        _dltxGone();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegUnwindResidue(leg).localExit();
        _stopUnrun(leg, Domains.ARBITRUM, signed);
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(leg).localExit();
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(OWNER), held, "the owner paid");
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(leg), 0, "nothing left");
    }

    function test_aave_owner_stop_then_local_exit() public {
        _aaveExit(false);
    }

    function test_aave_signed_stop_then_local_exit() public {
        _aaveExit(true);
    }

    // ── the Hyperliquid leg ──────────────────────────────────────────────────────────────────────────

    function _hyperliquidExit(bool signed) internal {
        (, address leg) = _hyperliquidPair();
        on(Domains.HYPEREVM);
        uint256 held = _usdcH().balanceOf(leg);
        assertGt(held, 0, "the leg funded");
        _dltxGone();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        HyperliquidLegMargin(leg).localExit();
        _stopUnrun(leg, Domains.HYPEREVM, signed);
        vm.prank(STRANGER);
        HyperliquidLegMargin(leg).localExit();
        assertEq(_usdcH().balanceOf(OWNER), held, "the owner paid");
        assertEq(_usdcH().balanceOf(leg), 0, "nothing left");
    }

    function test_hyperliquid_owner_stop_then_local_exit() public {
        _hyperliquidExit(false);
    }

    function test_hyperliquid_signed_stop_then_local_exit() public {
        _hyperliquidExit(true);
    }

    // ── starting again ───────────────────────────────────────────────────────────────────────────────

    /// While DLTX runs: the owner stops the leg at run 0; its tell reaches the hub, which reads it as late
    /// (its run is 1) and runs on. The owner's Allow at run 0 lifts the stop, then the owner's run 1 is
    /// recorded with no stop told of it: the hub still runs, and the leg's key may act once its unwind
    /// clears.
    function test_allow_then_run_after_a_stop_at_run_0() public {
        (address hub, address leg) = _aavePair();
        on(Domains.ARBITRUM);
        vm.expectEmit(leg);
        emit MemberState.HubTold();
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        assertTrue(_revoked(leg));
        relayAll();
        on(Domains.ETHEREUM);
        assertFalse(_revoked(hub), "the hub reads a stop of run 0 as late");
        _ownerAllow(leg, Domains.ARBITRUM);
        on(Domains.ARBITRUM);
        assertFalse(_revoked(leg), "the stop lifted");
        _relayRun(hub);
        on(Domains.ARBITRUM);
        assertEq(_epoch(leg), 1, "run 1 recorded");
        assertFalse(_revoked(leg));
        relayAll();
        on(Domains.ETHEREUM);
        assertFalse(_revoked(hub), "no stop told of run 1");
        on(Domains.ARBITRUM);
        for (uint256 i; i < 4 && _unwindingAt(leg); ++i) {
            _prices();
            vm.prank(STRANGER);
            AaveV3LegUnwindResidue(leg).unwindStep(0, 0);
            relayAll();
            on(Domains.ARBITRUM);
        }
        assertFalse(_unwindingAt(leg), "the unwind cleared itself");
    }

    /// Without the Allow, the run recorded at the leg still revoked tells the hub a stop of that run: the
    /// hub stops, as before.
    function test_run_without_allow_tells_the_hub() public {
        (address hub, address leg) = _aavePair();
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        relayAll();
        _relayRun(hub);
        relayAll();
        on(Domains.ETHEREUM);
        assertTrue(_revoked(hub), "the hub stopped by the leg's stop of run 1");
    }

    function _unwindingAt(address m) internal view returns (bool w) {
        (,,,, w,,) = MemberBase(m).control();
    }

    function _groupAt(address m) internal view returns (uint64 g) {
        (, g,,,,,) = MemberBase(m).control();
    }

    function _localExited(address m) internal view returns (bool) {
        return uint256(vm.load(m, bytes32(uint256(TransferStore.SLOT) + 15))) & 0xff != 0;
    }

    // ── a run recorded while the leg is stopped ──────────────────────────────────────────────────────

    uint64 internal constant NEXT_GROUP = GROUP + 1;

    /// The leg on chain `d` records run 1 in GROUP; the owner signs run 2 in NEXT_GROUP, not yet relayed.
    /// DLTX then stops GROUP and Circle goes down; the owner stops the leg, its tell pending.
    function _stoppedBeforeTheNextRun(address hub, address leg, uint32 d)
        internal
        returns (OwnerMessages.Run memory r, bytes memory sig)
    {
        _relayRun(hub);
        on(d);
        assertEq(_epoch(leg), 1, "run 1 recorded");
        assertEq(_groupAt(leg), GROUP);
        on(Domains.ETHEREUM);
        r = _runOf(hub, 2, NEXT_GROUP);
        sig = _runSig(r, bytes32(0), OWNER_PK);
        reg.setStopped(GROUP, true);
        MockTransmitter(TRANSMITTER).setPaused(true);
        on(d);
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        assertTrue(_revoked(leg));
    }

    /// Anyone relays the run signed before the stop: the leg records it, revoked still, its tell pending;
    /// the local exit, gated on GROUP, still pays the owner.
    function _exitAfterALateRun(address hub, address leg, uint32 d, MockERC20 usdc, bytes4 exitSel) internal {
        (OwnerMessages.Run memory r, bytes memory sig) = _stoppedBeforeTheNextRun(hub, leg, d);
        uint256 held = usdc.balanceOf(leg);
        assertGt(held, 0, "the leg funded");
        vm.expectEmit(leg);
        emit MemberState.HubToldPending();
        _recordRunAt(leg, d, r, sig);
        assertEq(_epoch(leg), 2, "run 2 recorded");
        assertEq(_groupAt(leg), NEXT_GROUP, "its group the leg's");
        assertTrue(_revoked(leg), "the stop holds");
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        vm.prank(STRANGER);
        (bool ok, bytes memory why) = leg.call(abi.encodeWithSelector(exitSel));
        assertTrue(ok, string(why));
        assertEq(usdc.balanceOf(OWNER), held, "the owner paid");
        assertEq(usdc.balanceOf(leg), 0, "nothing left");
    }

    function test_aave_a_run_relayed_after_the_stop_keeps_the_local_exit() public {
        (address hub, address leg) = _aavePair();
        _exitAfterALateRun(
            hub, leg, Domains.ARBITRUM, MockERC20(USDC_ARBITRUM), AaveV3LegUnwindResidue.localExit.selector
        );
    }

    function test_hyperliquid_a_run_relayed_after_the_stop_keeps_the_local_exit() public {
        (address hub, address leg) = _hyperliquidPair();
        _exitAfterALateRun(hub, leg, Domains.HYPEREVM, _usdcH(), HyperliquidLegMargin.localExit.selector);
    }

    /// The local exit first, then the late run: the hold on the unwind's own sends stays, and a late
    /// arrival is the local exit's still.
    function test_a_run_relayed_after_a_local_exit_keeps_its_hold() public {
        (address hub, address leg) = _aavePair();
        (OwnerMessages.Run memory r, bytes memory sig) = _stoppedBeforeTheNextRun(hub, leg, Domains.ARBITRUM);
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(leg).localExit();
        assertTrue(_localExited(leg));
        _recordRunAt(leg, Domains.ARBITRUM, r, sig);
        assertTrue(_localExited(leg), "the hold stays");
        MockERC20(USDC_ARBITRUM).mint(leg, 40e6); // a late arrival
        uint256 before = MockERC20(USDC_ARBITRUM).balanceOf(OWNER);
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(leg).localExit();
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(OWNER) - before, 40e6, "paid by the local exit");
    }

    /// The late run, then the owner's Allow once DLTX runs again: the leg runs in the run's group, and
    /// the Allow lifts the local exit's hold.
    function test_the_allow_after_a_late_run_lifts_the_hold() public {
        (address hub, address leg) = _aavePair();
        (OwnerMessages.Run memory r, bytes memory sig) = _stoppedBeforeTheNextRun(hub, leg, Domains.ARBITRUM);
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(leg).localExit();
        _recordRunAt(leg, Domains.ARBITRUM, r, sig);
        reg.setStopped(GROUP, false);
        MockTransmitter(TRANSMITTER).setPaused(false);
        _ownerAllow(leg, Domains.ARBITRUM);
        on(Domains.ARBITRUM);
        assertFalse(_revoked(leg));
        assertFalse(_localExited(leg), "the Allow lifts the hold");
        assertEq(_groupAt(leg), NEXT_GROUP, "the run's group");
    }

    // ── a stop while an earlier unwind still runs ────────────────────────────────────────────────────

    /// The owner stops the leg at run 0 (the hub reads the tell as late), allows it at run 0 and records
    /// run 1 before its unwind ends; the owner's Stop at run 1 then revokes the leg with its unwind under
    /// way already, and still tells the hub, which stops. With Circle down the tell is kept for `tellHub`.
    function _stopDuringAnUnwind(address hub, address leg, uint32 d, bool circleDown) internal {
        on(d);
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        relayAll();
        on(Domains.ETHEREUM);
        assertFalse(_revoked(hub), "a stop of run 0 is late");
        _ownerAllow(leg, d);
        _relayRun(hub);
        on(d);
        assertEq(_epoch(leg), 1);
        assertFalse(_revoked(leg));
        assertTrue(_unwindingAt(leg), "the unwind still runs");
        if (circleDown) MockTransmitter(TRANSMITTER).setPaused(true);
        vm.expectEmit(leg);
        emit MemberState.Stopped(1, StopBy.OWNER);
        vm.expectEmit(leg);
        if (circleDown) emit MemberState.HubToldPending();
        else emit MemberState.HubTold();
        vm.prank(OWNER);
        Kernel(payable(leg)).ownerStop();
        if (circleDown) {
            MockTransmitter(TRANSMITTER).setPaused(false);
            vm.prank(STRANGER);
            MemberBase(leg).tellHub();
        }
        relayAll();
        on(Domains.ETHEREUM);
        assertTrue(_revoked(hub), "the hub stopped by the leg's stop of run 1");
    }

    function test_aave_a_stop_during_an_unwind_tells_the_hub() public {
        (address hub, address leg) = _aavePair();
        _stopDuringAnUnwind(hub, leg, Domains.ARBITRUM, false);
    }

    function test_aave_a_stop_during_an_unwind_keeps_its_tell_pending() public {
        (address hub, address leg) = _aavePair();
        _stopDuringAnUnwind(hub, leg, Domains.ARBITRUM, true);
    }

    function test_hyperliquid_a_stop_during_an_unwind_tells_the_hub() public {
        (address hub, address leg) = _hyperliquidPair();
        _stopDuringAnUnwind(hub, leg, Domains.HYPEREVM, false);
    }

    function test_hyperliquid_a_stop_during_an_unwind_keeps_its_tell_pending() public {
        (address hub, address leg) = _hyperliquidPair();
        _stopDuringAnUnwind(hub, leg, Domains.HYPEREVM, true);
    }
}
