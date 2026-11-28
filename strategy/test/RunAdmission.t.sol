// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {Domains} from "./Helpers.sol";
import {HubWorld, IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockERC20, MockTransmitter} from "./mocks/Mocks.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {StopBy, StrategyConfig} from "../src/Types.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/// What run admission adds to a leg: its own admission read.
interface IRunAdmission {
    function runAdmissible() external view returns (bool);
}

/*
 * A leg's run, as its owner's signed run sets it, in the hub's world (the real hub on Ethereum; test legs
 * leg3 on Arbitrum, leg19 on HyperEVM and leg0 on Ethereum, each the hub's link 0, 1 and 2). A run is
 * recorded only above the one recorded and on a leg with no position open (a test leg's
 * `runAdmissible()` answers as a test sets it), else the relay reverts and nothing is recorded. The hub's
 * STOP of any run, earlier or later, stops the recorded run and never moves it; one at a leg already
 * revoked changes nothing. The hub's own start never waits for a leg. Each leg recorded the creation's
 * run 1.
 */
contract RunAdmissionTest is HubWorld {
    uint64 internal constant G = 3;

    /// The owner's signed run `epoch` in `group`, relayed to `l` alone on its chain.
    function _runAt(WorldLeg l, uint64 epoch, uint64 group) internal {
        _recordRunAt(address(l), _domainOf(l), _runOf(address(hub), epoch, group), _signedRun(epoch, group));
    }

    function _signedRun(uint64 epoch, uint64 group) internal view returns (bytes memory) {
        return _runSig(_runOf(address(hub), epoch, group), bytes32(0), OWNER_PK);
    }

    /// The same relayed to `l`, expected to revert with `err`; the world on `l`'s chain.
    function _runRefused(WorldLeg l, uint64 epoch, uint64 group, bytes memory err) internal {
        if (domain != _domainOf(l)) on(_domainOf(l));
        OwnerMessages.Run memory r = _runOf(address(hub), epoch, group);
        bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
        vm.prank(STRANGER);
        vm.expectRevert(err);
        LegOwner(address(l)).recordRun(r, bytes32(0), sig);
    }

    /// Circle delivers the hub's STOP of `epoch` to `l`, finalized, on `l`'s chain: the delivery completes.
    function _stopMsg(WorldLeg l, uint64 epoch) internal {
        if (domain != _domainOf(l)) on(_domainOf(l));
        vm.prank(TRANSMITTER);
        assertTrue(
            l.handleReceiveFinalizedMessage(
                Domains.ETHEREUM, _b(address(hub)), 2000, StrategyMessages.stop(1, epoch, StopBy.OWNER)
            ),
            "delivered"
        );
    }

    /// Delivers the messages not yet delivered to `d`, the latest sent first.
    function _relayLatestFirst(uint32 d) internal {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        for (uint256 i = t.itemCount(); i > 0; --i) {
            MockTransmitter.Item memory it = t.item(i - 1);
            if (!it.isBurn && !it.delivered && it.destinationDomain == d) relayAt(i - 1);
        }
    }

    function _stops(address l) internal view returns (uint64 q) {
        (,,,,,, q) = WorldLeg(l).control();
    }

    function _started(address l) internal view returns (uint64 t) {
        (,,,,, t,) = WorldLeg(l).control();
    }

    function test_run_refused_unless_above() public {
        _runAt(leg3, 3, G);
        assertEq(_epoch(address(leg3)), 3, "a step of two: recorded");
        // the same run again, an earlier run: each refused, nothing recorded
        _runRefused(leg3, 3, G + 1, abi.encodeWithSelector(LegOwner.StaleRun.selector));
        _runRefused(leg3, 2, G + 1, abi.encodeWithSelector(LegOwner.StaleRun.selector));
        assertEq(_epoch(address(leg3)), 3, "nothing recorded");
        assertEq(_group(address(leg3)), G, "the group kept");
        OwnerMessages.Run memory r = _runOf(address(hub), 4, G + 1);
        bytes memory sig = _signedRun(4, G + 1);
        vm.expectEmit(address(leg3));
        emit MemberState.RunRecorded(4, G + 1);
        vm.prank(STRANGER);
        LegOwner(address(leg3)).recordRun(r, bytes32(0), sig);
        assertEq(abi.encode(_epoch(address(leg3)), _group(address(leg3))), abi.encode(uint64(4), G + 1));
    }

    /// A leg whose own admission read reverts, answers nothing or says a position is open refuses the
    /// run: the relay reverts, nothing recorded.
    function test_run_refused_when_its_admission_read_fails() public {
        uint8[3] memory modes = [2, 3, 1];
        for (uint256 i; i < 3; ++i) {
            leg19.setExposure(modes[i]);
            _runRefused(leg19, 2, G, abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
            assertEq(_epoch(address(leg19)), 1);
        }
        leg19.setExposure(0);
        _runAt(leg19, 2, G);
        assertEq(_epoch(address(leg19)), 2, "no position: admitted");
    }

    /// The hub's start never waits for a leg, on its chain or not: a leg with a position open stays on its
    /// run, refusing the owner's next one until it is flat, while the hub runs the next.
    function test_the_hubs_start_never_waits_for_a_leg() public {
        leg0.setExposure(1);
        _approveFund(10e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
        assertEq(_epoch(address(hub)), 2);
        _runRefused(leg0, 2, G, abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        assertEq(_epoch(address(leg0)), 1, "the leg on its run");
        leg0.setExposure(0);
        _relayRun(address(hub));
        assertEq(abi.encode(_epoch(address(leg0)), _group(address(leg0))), abi.encode(uint64(2), G));
    }

    function test_bridged_stop_never_moves_epoch() public {
        // a stop of a far later run stops the run recorded, the epoch unmoved
        _runAt(leg3, 2, G);
        on(Domains.ARBITRUM);
        vm.expectEmit(address(leg3));
        emit MemberState.Stopped(2, StopBy.OWNER);
        _stopMsg(leg3, 9);
        assertEq(_epoch(address(leg3)), 2, "the epoch unmoved");
        assertTrue(_revoked(address(leg3)) && _unwinding(address(leg3)), "the run recorded stopped");
        assertEq(_stops(address(leg3)), 1);
        // then any later stop, the largest epoch too, changes nothing more
        vm.recordLogs();
        _stopMsg(leg3, type(uint64).max);
        assertEq(vm.getRecordedLogs().length, 0, "nothing");
        assertEq(_epoch(address(leg3)), 2);
        assertEq(_stops(address(leg3)), 1);
        // the next run is still admitted, and stays revoked
        _runAt(leg3, 3, G);
        assertEq(_epoch(address(leg3)), 3);
        assertTrue(_revoked(address(leg3)), "a run never lifts it");
    }

    /// A late STOP of an earlier run, arriving during the leg's run 3, stops run 3 (the stated cost: a
    /// forced unwind of a run the hub did not stop); at a leg already revoked, a late one changes nothing.
    function test_late_stop_of_an_earlier_run_stops_the_recorded_run() public {
        _runAt(leg3, 3, G);
        on(Domains.ARBITRUM);
        vm.expectEmit(address(leg3));
        emit MemberState.Stopped(3, StopBy.OWNER);
        _stopMsg(leg3, 2);
        assertTrue(_revoked(address(leg3)) && _unwinding(address(leg3)), "run 3 stopped");
        assertEq(_epoch(address(leg3)), 3);
        assertEq(_stops(address(leg3)), 1);
        vm.recordLogs();
        _stopMsg(leg3, 1);
        assertEq(vm.getRecordedLogs().length, 0, "revoked: nothing");
        assertEq(_stops(address(leg3)), 1);
    }

    /// The hub starts run 2 and stops it before the owner's run 2 reaches the leg: the hub's STOP(2)
    /// stops the leg's run 1; the owner's run 2 then arrives and is admitted, the leg still revoked, and
    /// the leg tells its hub a stop of run 2.
    function test_stop_before_the_owners_run_stops_the_recorded_run() public {
        _approveFund(10e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
        assertEq(_epoch(address(hub)), 2);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        vm.recordLogs();
        _relayLatestFirst(Domains.ARBITRUM);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool stopped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(leg3) && logs[i].topics[0] == MemberState.Stopped.selector) {
                assertEq(uint256(logs[i].topics[1]), 1, "the run recorded then, 1, stopped");
                stopped = true;
            }
        }
        assertTrue(stopped);
        _runAt(leg3, 2, G);
        assertEq(_epoch(address(leg3)), 2, "the owner's run 2 admitted after the STOP");
        assertTrue(_revoked(address(leg3)), "the STOP held, revoked");
        assertTrue(_unwinding(address(leg3)));
        assertEq(_stops(address(leg3)), 1);
        assertEq(leg3.tellPending(), 0, "the hub told of the stop at run 2");
    }

    function test_stop_after_unwind_is_noop() public {
        vm.warp(1_000_000);
        _stopMsg(leg3, 1);
        assertTrue(_revoked(address(leg3)) && _unwinding(address(leg3)));
        assertEq(_stops(address(leg3)), 1);
        // the unwind ends (the leg settled), the key still revoked
        leg3.setUnwinding(false);
        vm.warp(2_000_000);
        // the hub's STOP of the run again, of a later run: nothing; the owner's own Stop: refused, the leg
        // already stopped
        vm.recordLogs();
        _stopMsg(leg3, 1);
        _stopMsg(leg3, 2);
        assertEq(_stops(address(leg3)), 1, "the hub's: nothing");
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        _ownerStop(address(leg3));
        // the escape hatch, once open: nothing either, the ended unwind not begun again
        reg.setStopped(_group(address(leg3)), true);
        vm.prank(STRANGER);
        leg3.stopStopped();
        assertEq(vm.getRecordedLogs().length, 0, "nothing");
        assertFalse(_unwinding(address(leg3)), "no new unwind");
        assertTrue(_revoked(address(leg3)));
        assertEq(_started(address(leg3)), 1_000_000);
        assertEq(_stops(address(leg3)), 1, "the owner's: the count unmoved");
    }

    /// A tell kept pending is the stop's, and the owner's Allow ends that stop: run 1's stop of leg3,
    /// its tell refused by Circle, is never told against the hub's next run once the owner allowed leg3
    /// again, whoever calls `tellHub`.
    function test_a_pending_tell_ends_with_the_allow() public {
        on(Domains.ARBITRUM);
        blockCircle(true);
        vm.prank(OWNER);
        _ownerStop(address(leg3));
        assertEq(leg3.tellPending(), StopBy.OWNER, "its tell refused: pending");
        blockCircle(false);
        uint64 stops = _stops(address(leg3));
        vm.prank(OWNER);
        LegOwner(address(leg3)).allow(1, stops);
        assertEq(leg3.tellPending(), 0, "the stop allowed: nothing to tell");
        on(Domains.ETHEREUM);
        _approveFund(10e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(10e6, G);
        assertEq(_epoch(address(hub)), 2);
        _runAt(leg3, 2, G);
        assertFalse(_revoked(address(leg3)), "leg3 runs run 2");
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg3.tellHub();
        relayAll();
        on(Domains.ETHEREUM);
        assertFalse(_revoked(address(hub)) || _unwinding(address(hub)), "the hub's run 2 goes on");
    }

    /// The owner's call sets any run above the recorded one on a leg with no position open; a stranger's
    /// call is refused.
    function test_the_owners_run_by_call() public {
        leg3.setExposure(1);
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        LegOwner(address(leg3)).recordRunByOwner(7, G);
        leg3.setExposure(0);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        LegOwner(address(leg3)).recordRunByOwner(7, G);
        vm.prank(OWNER);
        vm.expectRevert(LegOwner.StaleRun.selector);
        LegOwner(address(leg3)).recordRunByOwner(1, G);
        vm.prank(OWNER);
        LegOwner(address(leg3)).recordRunByOwner(7, G);
        assertEq(abi.encode(_epoch(address(leg3)), _group(address(leg3))), abi.encode(uint64(7), G));
    }

    function test_run_never_lifts_revoked() public {
        _stopMsg(leg3, 1);
        leg3.setUnwinding(false); // settled, still revoked
        _fund(10e6, G);
        assertEq(_epoch(address(leg3)), 2, "the next run admitted");
        assertTrue(_revoked(address(leg3)), "still revoked");
        on(Domains.ARBITRUM);
        vm.prank(GROUP_KEY(G));
        vm.expectRevert(MemberState.Revoked.selector);
        leg3.work();
        // only the owner's Allow lifts it
        uint64 stops = _stops(address(leg3));
        vm.prank(OWNER);
        LegOwner(address(leg3)).allow(2, stops);
        assertFalse(_revoked(address(leg3)));
        vm.prank(GROUP_KEY(G));
        leg3.work();
    }
}

/// The Hyperliquid leg's growth orders.
interface IOrder {
    function order(bool isBuy, uint64 sz, bool reduceOnly, uint128 cloid) external;
    function inFlight() external view returns (uint64, uint64, uint64, uint64, uint64, uint64, uint64);
}

/*
 * Run admission at the real legs: the Hyperliquid leg on HyperEVM refuses a run while it holds a perp
 * position or a growth order is in flight; the AAVE V3 leg on Arbitrum while it owes a debt or holds its
 * asset. Idle cash never refuses a run: the hub's own money landing first, or a stranger's, a cent or a
 * thousand USDC, before the first run or a later one. Each run is the owner's signed run, relayed by a
 * stranger.
 */
contract RunAdmissionRealLegsTest is HyperCoreWorld {
    uint64 internal constant SETTLE_L1_BLOCKS = 260;

    function _runAt(address leg, address hub, uint32 d, uint64 epoch) internal {
        _recordRunAt(leg, d, _runOf(hub, epoch, GROUP), _runSig(_runOf(hub, epoch, GROUP), bytes32(0), OWNER_PK));
    }

    function _runRefusedAt(address leg, address hub, uint32 d, uint64 epoch) internal {
        if (domain != d) on(d);
        OwnerMessages.Run memory r = _runOf(hub, epoch, GROUP);
        bytes memory sig = _runSig(r, bytes32(0), OWNER_PK);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        LegOwner(leg).recordRun(r, bytes32(0), sig);
    }

    function _epochOf(address leg) internal view returns (uint64 e) {
        (e,,,,,,) = IControl(leg).control();
    }

    function test_run_refused_unless_settled() public {
        // the Hyperliquid leg with a perp position
        on(Domains.HYPEREVM);
        _position(-300_000, EQUITY);
        uint64 e = _epochOf(address(legH));
        _runRefusedAt(address(legH), address(hubH), Domains.HYPEREVM, e + 1);
        assertEq(_epochOf(address(legH)), e, "nothing recorded");
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        LegOwner(address(legH)).recordRunByOwner(e + 1, GROUP);
        // the position closed, its $10,000 of margin kept as cash: admitted
        core.setPosition(address(legH), uint16(PERP), 0);
        core.setMargin(0, address(legH), EQUITY, 0, 0);
        _runAt(address(legH), address(hubH), Domains.HYPEREVM, e + 1);
        assertEq(_epochOf(address(legH)), e + 1);

        // the AAVE leg owing a debt; then, with none, holding its asset
        on(Domains.ARBITRUM);
        uint64 a = _epochOf(address(legA));
        arbm.aave.setDebt(address(legA), arbm.usdc, 100e6);
        _runRefusedAt(address(legA), address(hubA), Domains.ARBITRUM, a + 1);
        assertEq(_epochOf(address(legA)), a);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(MemberState.RunNotAdmitted.selector));
        LegOwner(address(legA)).recordRunByOwner(a + 1, GROUP);
        arbm.aave.setDebt(address(legA), arbm.usdc, 0);
        arbm.weth.mint(address(legA), 1e18);
        _runAt(address(legA), address(hubA), Domains.ARBITRUM, a + 1);
        assertEq(_epochOf(address(legA)), a + 1, "its asset held without a debt: admitted");
    }

    function test_run_refused_with_order_in_flight() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-300_000, EQUITY);
        core.setL1Block(core.l1Block() + 1_000);
        (, uint64 g,,,,,) = IControl(address(legH)).control();
        vm.prank(GROUP_KEY(g));
        IOrder(address(legH)).order(false, 40_000 * STEP, false, 0);
        (uint64 steps,,,,,,) = IOrder(address(legH)).inFlight();
        assertGt(steps, 0, "a growth order in flight");
        // the position gone, the order still in flight: refused
        core.setPosition(address(legH), uint16(PERP), 0);
        core.setMargin(0, address(legH), EQUITY, 0, 0);
        uint64 e = _epochOf(address(legH));
        _runRefusedAt(address(legH), address(hubH), Domains.HYPEREVM, e + 1);
        assertEq(_epochOf(address(legH)), e);
        // HyperCore's clock past the order's settling: nothing in flight, admitted
        core.setL1Block(core.l1Block() + SETTLE_L1_BLOCKS + 1);
        (steps,,,,,,) = IOrder(address(legH)).inFlight();
        assertEq(steps, 0);
        _runAt(address(legH), address(hubH), Domains.HYPEREVM, e + 1);
        assertEq(_epochOf(address(legH)), e + 1);
    }

    /// Money or tokens landing before the first run (the hub's own fast send, here its USDC at the leg,
    /// or a stranger's: a cent or a thousand USDC, WETH, aWETH) never refuse it: run 1 is admitted.
    function test_cash_before_the_first_run_admitted() public {
        uint256[2] memory gifts = [uint256(1e4), 1_000e6];
        for (uint256 i; i < 4; ++i) {
            Part[] memory parts = _kindOf(arbm.d.memberType, Domains.ARBITRUM, address(arbm.impl), legParams(arbm));
            StrategyConfig memory c = _list(parts, profileOf(arbm, 30), bytes32(++made), RELEASE);
            _createOn(Domains.ARBITRUM, c);
            address leg = _addresses(c, 2)[1];
            on(Domains.ARBITRUM);
            if (i < 2) MockERC20(arbm.usdc).mint(leg, gifts[i]);
            else (i == 2 ? arbm.weth : arbm.aWeth).mint(leg, 1e16);
            assertEq(_epochOf(leg), 0);
            _createHome(c);
            assertEq(_epochOf(leg), 1, "run 1 admitted");
        }
    }

    /// Cash and tokens before a later run, at both legs: USDC on HyperEVM and on HyperCore's spot, HYPE
    /// and USDE there; USDC, WETH and aWETH at the AAVE leg; a cent and a thousand USDC.
    function test_cash_before_a_later_run_admitted() public {
        uint256[2] memory gifts = [uint256(1e4), 1_000e6];
        for (uint256 i; i < 2; ++i) {
            on(Domains.HYPEREVM);
            _usdcH().mint(address(legH), gifts[i]);
            core.setSpot(address(legH), 0, uint64(gifts[i] * 100));
            core.setSpot(address(legH), 150, 1_000e8); // HYPE, far above its reserve
            core.setSpot(address(legH), 235, uint64(gifts[i] * 100)); // USDE
            uint64 e = _epochOf(address(legH));
            _runAt(address(legH), address(hubH), Domains.HYPEREVM, e + 1);
            assertEq(_epochOf(address(legH)), e + 1, "HL: admitted");
            on(Domains.ARBITRUM);
            MockERC20(arbm.usdc).mint(address(legA), gifts[i]);
            arbm.weth.mint(address(legA), 1e18);
            arbm.aWeth.mint(address(legA), 1e18);
            uint64 a = _epochOf(address(legA));
            _runAt(address(legA), address(hubA), Domains.ARBITRUM, a + 1);
            assertEq(_epochOf(address(legA)), a + 1, "AAVE: admitted");
        }
    }

    /// A WETH donation at the address of a strategy's leg on the hub's chain, before its creation: the
    /// creation still succeeds, and the leg records the owner's run 1.
    function test_creation_with_weth_at_the_local_leg_succeeds() public {
        Part[] memory parts = _kindOf(eth.d.memberType, Domains.ETHEREUM, address(eth.impl), legParams(eth));
        StrategyConfig memory c = _list(parts, profileOf(eth, 30), bytes32(++made), RELEASE);
        address leg = _addresses(c, 2)[1];
        on(Domains.ETHEREUM);
        eth.weth.mint(leg, 1e18);
        _createHome(c);
        assertEq(_epochOf(leg), 1, "run 1 recorded");
    }

    /// The admission read's gas, measured at each real leg, cold, within two thirds of `RUN_READ_GAS`
    /// (150,000).
    function test_admission_read_fits_its_gas() public {
        on(Domains.HYPEREVM);
        _position(-300_000, EQUITY);
        uint256 g = gasleft();
        IRunAdmission(address(legH)).runAdmissible();
        uint256 hl = g - gasleft();
        on(Domains.ARBITRUM);
        g = gasleft();
        IRunAdmission(address(legA)).runAdmissible();
        uint256 aave = g - gasleft();
        emit log_named_uint("Hyperliquid leg runAdmissible gas", hl);
        emit log_named_uint("AAVE leg runAdmissible gas", aave);
        assertLt(hl, 100_000);
        assertLt(aave, 100_000);
    }

    /// A relay left too little gas for the admission read reverts (`LowGas`), the signed run not spent: a
    /// retry with enough gas admits it.
    function test_starved_relay_reverts_then_admits() public {
        on(Domains.HYPEREVM);
        uint64 e = _epochOf(address(legH));
        OwnerMessages.Run memory r = _runOf(address(hubH), e + 1, GROUP);
        bytes memory call = abi.encodeCall(LegOwner.recordRun, (r, bytes32(0), _runSig(r, bytes32(0), OWNER_PK)));
        uint256 floor = uint256(150_000) * 64 / 63 + 5_000;
        vm.prank(STRANGER);
        (bool ok, bytes memory ret) = address(legH).call{gas: floor}(call);
        assertFalse(ok);
        assertEq(bytes4(ret), RegistryReads.LowGas.selector);
        assertEq(_epochOf(address(legH)), e, "nothing recorded");
        vm.prank(STRANGER);
        (ok,) = address(legH).call{gas: floor + 200_000}(call);
        assertTrue(ok);
        assertEq(_epochOf(address(legH)), e + 1, "admitted");
    }

    /// The owner's run by its call at a leg that holds only cash and no run yet.
    function test_owners_run_at_epoch_zero_on_a_cash_only_leg() public {
        Part[] memory parts = _kindOf(arbm.d.memberType, Domains.ARBITRUM, address(arbm.impl), legParams(arbm));
        StrategyConfig memory c = _list(parts, profileOf(arbm, 30), bytes32(++made), RELEASE);
        _createOn(Domains.ARBITRUM, c);
        address leg = _addresses(c, 2)[1];
        on(Domains.ARBITRUM);
        MockERC20(arbm.usdc).mint(leg, 1_000e6);
        assertTrue(IRunAdmission(leg).runAdmissible());
        vm.prank(OWNER);
        LegOwner(leg).recordRunByOwner(1, GROUP);
        assertEq(_epochOf(leg), 1);
    }
}

interface IControl {
    function control() external view returns (uint64, uint64, bool, bool, bool, uint64, uint64);
}
