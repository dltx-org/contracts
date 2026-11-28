// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "../Helpers.sol";
import {DrillWorld} from "../fixtures/DrillWorld.sol";
import {Hub} from "../../src/Hub.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../../src/AaveV3LegMarket.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {MemberState} from "../../src/MemberState.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {IHubOwner, IHubUnwind} from "../../src/interfaces/IHub.sol";
import {StopBy, StrategyConfig} from "../../src/Types.sol";

/*
 * The drills of the owner's Stop through the kernel, end to end on the builder: with Circle down,
 * replayed into a later run, and delivered twice while an unwind is stuck and a repair waits.
 */
contract OwnerStopDrillsTest is DrillWorld {
    /// Circle blocked when the owner's Stop arrives: the hub stops anyway, both remote stops kept
    /// pending; once Circle is back anyone tells them, both legs stop in
    /// run 1, and the unwind brings every dollar to the owner's wallet.
    function test_drill_owner_stop_bridge_down() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));

        blockCircle(true);
        _ownerStops(_one(address(hub)));
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub stopped");
        assertEq(_tellPending(hub), 3, "both stops kept: Circle refused them");
        assertEq(_stopBy(hub), StopBy.OWNER);
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.Unwinding.selector);
        hub.send(0, 1e6, false, 0);
        _relay();
        (,, bool revoked,) = _control(long, Domains.ARBITRUM);
        assertFalse(revoked, "the long not told yet");
        vm.expectRevert();
        IHubUnwind(address(hub)).tellStop(0);

        blockCircle(false);
        vm.startPrank(STRANGER);
        IHubUnwind(address(hub)).tellStop(0);
        IHubUnwind(address(hub)).tellStop(1);
        vm.stopPrank();
        assertEq(_tellPending(hub), 0);
        _relay();
        bool unwinding;
        uint64 run;
        (run,, revoked, unwinding) = _control(long, Domains.ARBITRUM);
        assertTrue(run == 1 && revoked && unwinding, "the long stopped in run 1");
        (run,, revoked, unwinding) = _control(short, Domains.HYPEREVM);
        assertTrue(run == 1 && revoked && unwinding, "the short stopped in run 1");

        _unwindAndSettle(address(hub));
        assertFalse(_unwinding(address(hub)));
        assertTrue(hub.settled());
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "every dollar to the owner's wallet");
        assertEq(_usdc().balanceOf(address(hub)), 0);
    }

    /// The owner's Stop for run 1, delivered, unwound and settled; the owner allows execution and funds
    /// run 2. The same signed Stop replayed then is refused at the hub and at the leg (it names run 1),
    /// and run 2 goes on untouched.
    function test_drill_old_stop_after_new_run() public {
        Hub hub = _create(K_HOME, 1_000e6, 3);
        (address long,) = _legs(address(hub));
        _open(address(hub), 400e6, 0);
        address[] memory ms = new address[](2);
        (ms[0], ms[1]) = (address(hub), long);
        uint256[] memory chains = new uint256[](2);
        (chains[0], chains[1]) = (1, 1);
        (KernelMessages.Stop memory em, bytes memory sig) = _signStop(ms, chains);
        vm.prank(STRANGER);
        _k(address(hub)).ownerStopSigned(em, sig);
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        assertEq(_usdc().balanceOf(OWNER), 1_000e6, "run 1 paid out whole");

        // run 2
        _allowHere(address(hub));
        _usdc().mint(OWNER, 500e6);
        vm.startPrank(OWNER);
        _usdc().approve(address(hub), 500e6);
        IHubOwner(address(hub)).addCapital(500e6, 4);
        vm.stopPrank();
        _relayRun(address(hub)); // the owner's run 2, at the long
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(2), uint64(4), true));

        // the old Stop, replayed at each member: refused, nothing changes
        for (uint256 i; i < 2; ++i) {
            vm.prank(STRANGER);
            vm.expectRevert(Kernel.WrongRun.selector);
            _k(ms[i]).ownerStopSigned(em, sig);
        }
        assertFalse(_revoked(address(hub)) || _unwinding(address(hub)));
        (uint64 run, uint64 group, bool revoked, bool unwinding) = _control(long, Domains.ETHEREUM);
        assertEq(abi.encode(run, group, revoked, unwinding), abi.encode(uint64(2), uint64(4), false, false));
        vm.prank(GROUP_KEY(4));
        hub.send(0, 500e6, false, 0);
        assertEq(_usdc().balanceOf(long), 500e6, "run 2's key acts");
    }

    /// The long on Arbitrum buys 1 WETH with the hub's money and supplies it. One Stop naming the hub and
    /// its long, delivered at both; the long's collateral cannot be sold within its band, so the unwind is
    /// stuck, and the owner applies a repair at the long and at the hub. The same Stop delivered again at
    /// both is refused (each member already stopped, its count moved), the repair in place at each; the
    /// unwind then goes on.
    function test_drill_owner_stop_twice_during_unwind() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 2_500e6, 0);
        (address long,) = _legs(address(hub));
        on(Domains.ARBITRUM);
        vm.startPrank(GROUP_KEY(3));
        AaveV3LegMarket(long).swap(0, false, 2_500e6, 0); // 1 WETH at the pool
        AaveV3Leg(payable(long)).supply(1e18);
        vm.stopPrank();
        _atOracle(arbm, 600); // the pool 6 % under AAVE's price: no sale within the band

        address[] memory ms = new address[](2);
        (ms[0], ms[1]) = (address(hub), long);
        uint256[] memory chains = new uint256[](2);
        (chains[0], chains[1]) = (1, 42161);
        (KernelMessages.Stop memory em, bytes memory sig) = _signStop(ms, chains);
        _deliver(em, sig, ms, false);
        _relay();
        assertTrue(_unwinding(address(hub)));
        (,, bool revoked, bool unwinding) = _control(long, Domains.ARBITRUM);
        assertTrue(revoked && unwinding);
        _longStep(address(hub));
        on(Domains.ARBITRUM);
        assertEq(arbm.weth.balanceOf(long) + arbm.aWeth.balanceOf(long), 1e18, "stuck: the WETH unsold");
        assertEq(_sentHomeOf(long), 0);
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        IHubUnwind(address(hub)).unwindStep();
        assertTrue(_unwinding(address(hub)), "the hub waits for its leg");

        // the repair, applied at both
        StrategyConfig memory c = _configOf(address(hub));
        bytes32 hubFix = _listRelease(c, 0, Domains.ETHEREUM, 2, address(hubImpl));
        bytes32 longFix = _listRelease(c, 1, Domains.ARBITRUM, 2, address(arbm.impl));
        vm.prank(OWNER);
        _k(address(hub)).upgrade(hubFix);
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _k(long).upgrade(longFix);

        // the same Stop again: refused at each, nothing at all
        vm.recordLogs();
        _deliver(em, sig, ms, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 0, "the second delivery changes nothing");
        on(Domains.ETHEREUM);
        assertEq(_k(address(hub)).number(), 2, "the hub's repair stays");
        on(Domains.ARBITRUM);
        assertEq(_k(long).number(), 2, "the long's repair stays");
        (,, revoked, unwinding) = _control(long, Domains.ARBITRUM);
        assertTrue(revoked && unwinding, "still stopped, still unwinding");
        _atOracle(arbm, 0);
        _longStep(address(hub));
        on(Domains.ARBITRUM);
        assertEq(arbm.weth.balanceOf(long) + arbm.aWeth.balanceOf(long), 0, "the unwind goes on: the WETH sold");
        assertGt(_sentHomeOf(long), 0, "and its USDC on its way home");
        on(Domains.ETHEREUM);
    }

    /// `em` delivered by a stranger at each of `ms`, on its own chain; `refused`: each refuses it, the
    /// member already stopped (its count moved since).
    function _deliver(KernelMessages.Stop memory em, bytes memory sig, address[] memory ms, bool refused) internal {
        for (uint256 i; i < ms.length; ++i) {
            on(em.items[i].chainId == 1 ? Domains.ETHEREUM : Domains.ARBITRUM);
            vm.prank(STRANGER);
            if (refused) vm.expectRevert(Kernel.StaleStop.selector);
            _k(ms[i]).ownerStopSigned(em, sig);
        }
        on(Domains.ETHEREUM);
    }

    function _stopBy(Hub hub) internal view returns (uint8 by) {
        (,,,, by,) = HubUnwind(address(hub)).unwindState();
    }

    function _tellPending(Hub hub) internal view returns (uint8 p) {
        (,,,,, p) = HubUnwind(address(hub)).unwindState();
    }

    function _sentHomeOf(address leg) internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = MemberBase(leg).counters();
        return sentTo[0];
    }
}
