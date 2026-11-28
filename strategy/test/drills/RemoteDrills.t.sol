// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "../Helpers.sol";
import {DrillWorld} from "../fixtures/DrillWorld.sol";
import {Hub} from "../../src/Hub.sol";
import {HyperliquidLeg} from "../../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../../src/HyperliquidLegMargin.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {MemberState} from "../../src/MemberState.sol";
import {OwnerStore} from "../../src/OwnerStore.sol";
import {IHubOwner, IHubUnwind} from "../../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../../src/interfaces/IHyperliquidLeg.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {RouteMath} from "../../src/lib/RouteMath.sol";
import {StrategyMessages} from "../../src/lib/StrategyMessages.sol";
import {Settings} from "../../src/Types.sol";

/*
 * The drills of a strategy's legs on other chains than its hub, on the owner's own signature, end to end
 * on the builder (kind `K_ARBITRUM`: the hub on Ethereum, the long on Arbitrum, the short on HyperEVM):
 * a full stop and a new run, each remote leg allowed by the owner's signed Allow; one Stop signature
 * relayed straight to the remote legs while Circle is down; an old Stop at a leg in a later run; a
 * forged run refused, as no message carries one; a leg ahead of its hub by the owner's run, stopped by
 * the hub's stop of its earlier run; a narrower order bound in force at once, which the unwind's
 * close then uses; a signature relayed to a member it does not name.
 */
contract RemoteDrillsTest is DrillWorld {
    uint64 internal constant FORGED_G = 9;

    // ── the owner's signed messages ──────────────────────────────────────────────────────────────────

    function _sig(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r_, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r_, s, v);
    }

    function _deadline() internal view returns (uint256) {
        return vm.getBlockTimestamp() + 1 hours;
    }

    function _chainOf(uint32 d) internal pure returns (uint256) {
        return chainIdOf(d);
    }

    /// The owner's Allow for `leg` on `d`, at the leg's recorded run and count of stops now.
    function _allowFor(address leg, uint32 d) internal returns (OwnerMessages.Allow memory a) {
        uint32 back = domain;
        on(d);
        (uint64 e,,,,,, uint64 stops) = MemberBase(leg).control();
        a = OwnerMessages.Allow(
            _chainOf(d), leg, e, stops, _k(leg).generation(), LegOwner(leg).lastOwnerNonce() + 1, _deadline()
        );
        on(back);
    }

    /// The owner's one Stop naming the hub and both its legs, each on its chain, at its run and count now.
    function _stopAll(Hub hub) internal view returns (KernelMessages.Stop memory, bytes memory) {
        (address long, address short) = _legs(address(hub));
        address[] memory ms = new address[](3);
        (ms[0], ms[1], ms[2]) = (address(hub), long, short);
        uint256[] memory chains = new uint256[](3);
        (chains[0], chains[1], chains[2]) = (1, _chainOf(Domains.ARBITRUM), _chainOf(Domains.HYPEREVM));
        return _signStop(ms, chains);
    }

    /// `em` relayed by a stranger at each member it names, on that member's chain.
    function _relayStop(KernelMessages.Stop memory em, bytes memory sig) internal {
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i; i < em.items.length; ++i) {
            on(ds[i]);
            vm.prank(STRANGER);
            _k(em.items[i].member).ownerStopSigned(em, sig);
        }
        on(Domains.ETHEREUM);
    }

    /// The owner adds `amount` to the hub in `group`: the hub's next run, the owner's signed run relayed
    /// to every leg.
    function _rerun(Hub hub, uint256 amount, uint64 group) internal {
        on(Domains.ETHEREUM);
        _usdc().mint(OWNER, amount);
        vm.startPrank(OWNER);
        _usdc().approve(address(hub), amount);
        IHubOwner(address(hub)).addCapital(amount, group);
        vm.stopPrank();
        _relay();
        _relayRun(address(hub));
    }

    function _assertLeg(address leg, uint32 d, uint64 run, uint64 group, bool revoked, bool unwinding) internal {
        (uint64 r_, uint64 g, bool rv, bool uw) = _control(leg, d);
        assertEq(abi.encode(r_, g, rv, uw), abi.encode(run, group, revoked, unwinding));
    }

    // ── the drills ───────────────────────────────────────────────────────────────────────────────────

    /// The owner stops the strategy at its hub; both remote legs stop, unwind and report, the hub settles
    /// and pays the owner. An Allow signed before the stop is void (it named the count of stops then);
    /// the owner's signed Allow at each remote leg, relayed by a stranger, frees it; the owner's next run
    /// is admitted at both and its key acts at each.
    function test_drill_stop_allow_rerun() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));
        OwnerMessages.Allow memory early = _allowFor(short, Domains.HYPEREVM);

        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relay();
        _assertLeg(long, Domains.ARBITRUM, 1, 3, true, true);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, true, true);
        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "every dollar to the owner's wallet");
        _assertLeg(long, Domains.ARBITRUM, 1, 3, true, false);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, true, false);

        // the hub's own allow reaches no remote leg; the early Allow is void
        _allowHere(address(hub));
        on(Domains.HYPEREVM);
        bytes memory earlySig = _sig(OwnerMessages.hash(early));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.StaleStop.selector);
        LegOwner(short).allowSigned(early, earlySig);

        OwnerMessages.Allow memory a = _allowFor(long, Domains.ARBITRUM);
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        LegOwner(long).allowSigned(a, _sig(OwnerMessages.hash(a)));
        a = _allowFor(short, Domains.HYPEREVM);
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        LegOwner(short).allowSigned(a, _sig(OwnerMessages.hash(a)));
        _assertLeg(long, Domains.ARBITRUM, 1, 3, false, false);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, false, false);

        _rerun(hub, 2_000e6, 4);
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(2), uint64(4), true));
        _assertLeg(long, Domains.ARBITRUM, 2, 4, false, false);
        _assertLeg(short, Domains.HYPEREVM, 2, 4, false, false);
        _open(address(hub), 1_000e6, 1_000e6);
        on(Domains.ARBITRUM);
        assertEq(_usdcA().balanceOf(long), 1_000e6, "run 2's key sent the long its money");
        on(Domains.ETHEREUM);
        assertFalse(_revoked(address(hub)) || _unwinding(address(hub)));
    }

    /// Circle down: the owner's one Stop, relayed to the hub on Ethereum and straight to the long on
    /// Arbitrum and the short on HyperEVM, stops all three in run 1, each by the owner. Once Circle is back
    /// the hub's stops reach legs already stopped and change nothing; the unwind pays the owner whole.
    function test_drill_owner_stop_direct_to_remote_legs() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));

        blockCircle(true);
        (KernelMessages.Stop memory em, bytes memory sig) = _stopAll(hub);
        _relayStop(em, sig);
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)), "the hub stopped");
        _assertLeg(long, Domains.ARBITRUM, 1, 3, true, true);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, true, true);
        on(Domains.HYPEREVM);
        vm.prank(GROUP_KEY(3));
        vm.expectRevert(MemberState.Unwinding.selector);
        HyperliquidLegMargin(payable(short)).toMargin(1e6);

        blockCircle(false);
        on(Domains.ETHEREUM);
        vm.startPrank(STRANGER);
        IHubUnwind(address(hub)).tellStop(0);
        IHubUnwind(address(hub)).tellStop(1);
        vm.stopPrank();
        vm.recordLogs();
        _relay();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == long || logs[i].emitter == short) {
                assertTrue(logs[i].topics[0] != MemberState.Stopped.selector, "no second stop at a leg");
            }
        }
        _assertLeg(long, Domains.ARBITRUM, 1, 3, true, true);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, true, true);

        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());
        assertEq(_usdc().balanceOf(OWNER), 10_000e6, "every dollar to the owner's wallet");
    }

    /// The owner's Stop for run 1, used at every member; the strategy settles, the owner allows it (the
    /// hub by call, each remote leg by its signed Allow) and runs again. The same Stop relayed to each
    /// remote leg in run 2 is refused (it names run 1), and run 2 goes on.
    function test_drill_old_stop_at_remote_leg() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        _open(address(hub), 4_000e6, 4_000e6);
        (address long, address short) = _legs(address(hub));
        (KernelMessages.Stop memory em, bytes memory sig) = _stopAll(hub);
        _relayStop(em, sig);
        _unwindAndSettle(address(hub));
        assertTrue(hub.settled());

        _allowHere(address(hub));
        _ownerAllow(long, Domains.ARBITRUM);
        _ownerAllow(short, Domains.HYPEREVM);
        _rerun(hub, 2_000e6, 4);
        _assertLeg(long, Domains.ARBITRUM, 2, 4, false, false);
        _assertLeg(short, Domains.HYPEREVM, 2, 4, false, false);

        uint32[2] memory ds = [Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i = 1; i < 3; ++i) {
            on(ds[i - 1]);
            vm.prank(STRANGER);
            vm.expectRevert(Kernel.WrongRun.selector);
            _k(em.items[i].member).ownerStopSigned(em, sig);
        }
        _assertLeg(long, Domains.ARBITRUM, 2, 4, false, false);
        _assertLeg(short, Domains.HYPEREVM, 2, 4, false, false);
        _open(address(hub), 1_000e6, 1_000e6);
        on(Domains.ARBITRUM);
        assertEq(_usdcA().balanceOf(long), 1_000e6, "run 2's key acts at the long");
        on(Domains.ETHEREUM);
    }

    /// A broken bridge delivers what the hub never sent, tagged as a run: no message carries a run, so
    /// the short refuses it and keeps the owner's run 1 in group 3, whose key acts there; another group's
    /// key does not.
    function test_drill_forged_run_refused() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        (, address short) = _legs(address(hub));
        _assertLeg(short, Domains.HYPEREVM, 1, 3, false, false);
        on(Domains.HYPEREVM);
        bytes memory forged = abi.encode(keccak256("dltx.strategy.run"), uint32(1), uint64(2), FORGED_G);
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        MemberBase(short).handleReceiveFinalizedMessage(
            Domains.ETHEREUM, bytes32(uint256(uint160(address(hub)))), 2000, forged
        );
        _assertLeg(short, Domains.HYPEREVM, 1, 3, false, false);
        on(Domains.ETHEREUM);
        vm.prank(GROUP_KEY(3));
        hub.send(1, 1_000e6, false, 0);
        _relay();
        on(Domains.HYPEREVM);
        vm.prank(GROUP_KEY(FORGED_G));
        vm.expectRevert(MemberState.NotExecution.selector);
        HyperliquidLegMargin(payable(short)).toMargin(1_000e6);
        vm.prank(GROUP_KEY(3));
        HyperliquidLegMargin(payable(short)).toMargin(1_000e6);
        assertEq(_usdcH().balanceOf(short), 0, "the run's key moved the leg's money to its margin");
        on(Domains.ETHEREUM);
    }

    /// The owner's signed Run 2 reaches the short during the hub's run 1, while the leg holds only cash
    /// (the leg ahead: relayed before the hub's Add): its key acts there. The owner then stops the
    /// strategy at its hub: the hub's STOP(1), below the run the leg records, still stops it, and the key
    /// is refused.
    function test_drill_leg_ahead_then_hub_stop() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        (, address short) = _legs(address(hub));
        _assertLeg(short, Domains.HYPEREVM, 1, 3, false, false);
        on(Domains.ETHEREUM);
        vm.prank(GROUP_KEY(3));
        hub.send(1, 1_000e6, false, 0);
        _relay();
        _runAtLink(address(hub), 1, 2, 4);
        _assertLeg(short, Domains.HYPEREVM, 2, 4, false, false);
        on(Domains.HYPEREVM);
        vm.prank(GROUP_KEY(4));
        HyperliquidLegMargin(payable(short)).toMargin(500e6);

        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relay();
        _assertLeg(short, Domains.HYPEREVM, 2, 4, true, true);
        vm.prank(GROUP_KEY(4));
        vm.expectRevert(MemberState.Unwinding.selector);
        HyperliquidLegMargin(payable(short)).toMargin(500e6);
        on(Domains.ETHEREUM);
    }

    /// A narrower order bound set at the Hyperliquid leg is in force at once. The hub stops the run: the
    /// unwind's band is that bound, and its first close is priced at it.
    function test_drill_narrow_order_bound_at_once() public {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-400_000, EQUITY);
        vm.prank(OWNER);
        LegOwner(address(legH)).setSetting(Settings.HL_ORDER_BOUND, bytes32(uint256(30)));
        (uint16 order,,,,,,) = legH.limits();
        assertEq(order, 30, "the narrower bound in force");

        core.setL1Block(core.l1Block() + 1);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        assertEq(IHyperliquidLegUnwind(address(legH)).unwindBandBp(), 30, "the unwind's band: the bound set");
        uint256 n = _count();
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(address(legH)).unwindStep();
        (uint24 id, bytes memory body) = _action(n);
        assertEq(id, 1, "an order");
        (, bool isBuy, uint64 px,,,,) = abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
        assertTrue(isBuy, "the short closed");
        assertEq(px, RouteMath.limitFor(PX, PX, 30, true, 4), "priced at the bound set");
        on(Domains.ETHEREUM);
    }

    /// A signature made for one member acts there only: the short's Stop relayed to the long, to another
    /// strategy's short on the same chain, and to the hub, each refused by its kernel; the long's Allow relayed to the short; the
    /// hub's setting relayed to a leg. Each is refused and uses no nonce; the right relay acts.
    function test_drill_signature_relayed_to_other_leg() public {
        Hub hub = _create(K_ARBITRUM, 10_000e6, 3);
        _createRemote(address(hub));
        _relay();
        Hub other = _create(K_ARBITRUM, 1_000e6, 3);
        _createRemote(address(other));
        _relay();
        (address long, address short) = _legs(address(hub));
        (, address otherShort) = _legs(address(other));
        address[] memory one = new address[](1);
        one[0] = short;
        uint256[] memory chain = new uint256[](1);
        chain[0] = _chainOf(Domains.HYPEREVM);
        (KernelMessages.Stop memory st, bytes memory stSig) = _signStop(one, chain);

        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.NotNamed.selector);
        _k(long).ownerStopSigned(st, stSig);
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.NotNamed.selector);
        _k(otherShort).ownerStopSigned(st, stSig);
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.NotNamed.selector);
        _k(address(hub)).ownerStopSigned(st, stSig);

        OwnerMessages.Allow memory al = _allowFor(long, Domains.ARBITRUM);
        bytes memory alSig = _sig(OwnerMessages.hash(al));
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        LegOwner(short).allowSigned(al, alSig);

        OwnerMessages.SetSetting memory ps = OwnerMessages.SetSetting(
            1, address(hub), Settings.HUB_FAST_FEE_CAP, bytes32(uint256(5)), 0, 1, _deadline()
        );
        bytes memory psSig = _sig(OwnerMessages.hash(ps));
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        LegOwner(long).setSettingSigned(ps, psSig);

        assertEq(LegOwner(long).lastOwnerNonce(), 0, "nothing used at the long");
        on(Domains.HYPEREVM);
        assertEq(LegOwner(short).lastOwnerNonce(), 0, "nothing used at the short");
        assertEq(LegOwner(otherShort).lastOwnerNonce(), 0, "nothing used at the other short");
        _assertLeg(long, Domains.ARBITRUM, 1, 3, false, false);
        _assertLeg(otherShort, Domains.HYPEREVM, 1, 3, false, false);

        // the right relays act
        vm.prank(STRANGER);
        _k(short).ownerStopSigned(st, stSig);
        _assertLeg(short, Domains.HYPEREVM, 1, 3, true, true);
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        IHubOwner(address(hub)).setSettingSigned(ps, psSig);
        assertEq(IHubOwner(address(hub)).lastOwnerNonce(), 1, "the hub's message acts at the hub");
    }

    function _usdcA() internal pure returns (MockPermitLike) {
        return MockPermitLike(USDC_ARBITRUM);
    }
}

interface MockPermitLike {
    function balanceOf(address) external view returns (uint256);
}
