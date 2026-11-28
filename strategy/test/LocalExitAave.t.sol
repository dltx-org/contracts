// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {AaveLegUnwindTest} from "./AaveLegUnwind.t.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {KernelStore} from "../src/kernel/KernelStore.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/// A registry whose every read reverts.
contract RevertingRegistry {
    fallback() external {
        revert("down");
    }
}

/*
 * The AAVE V3 leg's local exit: once DLTX is gone (the registry stopped the leg's group, or failed to say
 * it did not), the leg revoked and no debt left, anyone has the leg pay its current owner everything it
 * holds on its chain, each token whole and best-effort; from then on its unwind sends nothing home, a late
 * arrival goes by the next call, and the hub settles only on a fresh report.
 */
contract LocalExitAaveTest is AaveLegUnwindTest {
    function _exit(AaveV3Leg l) internal pure returns (AaveV3LegUnwindResidue) {
        return AaveV3LegUnwindResidue(address(l));
    }

    /// legE quarantined: its supplied asset and its aUSDC stuck in reserves without liquidity for a day
    /// of attempts, the unwind over.
    function _quarantinedE() internal {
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
        assertTrue(s.settled && s.quarantined, "quarantined");
    }

    function _groupStopped() internal {
        reg.setStopped(GROUP, true);
    }

    function _localExited(address l) internal view returns (bool) {
        return uint256(vm.load(l, bytes32(uint256(TransferStore.SLOT) + 15))) & 0xff != 0;
    }

    // ── the gate ─────────────────────────────────────────────────────────────────────────────────────

    function test_theLocalExitPaysEverythingOnceTheGroupIsStopped() public {
        _quarantinedE();
        _groupStopped();
        usdcE().mint(address(legE), 7e6);
        eth.weth.mint(address(legE), 2e17);
        uint256 aWeth = eth.aWeth.balanceOf(address(legE));
        assertGt(aWeth, 0);
        assertTrue(_exit(legE).exitReady(), "no debt");
        uint64 ops = _ops(address(legE));
        vm.expectEmit(address(legE));
        emit MemberState.LocalExitPaid(USDC_ETHEREUM, 7e6);
        vm.expectEmit(address(legE));
        emit MemberState.LocalExitPaid(address(eth.aUsdc), 50e6);
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(usdcE().balanceOf(OWNER), 7e6, "the USDC");
        assertEq(eth.aUsdc.balanceOf(OWNER), 50e6, "the aUSDC");
        assertEq(eth.weth.balanceOf(OWNER), 2e17, "the idle asset");
        assertEq(eth.aWeth.balanceOf(OWNER), aWeth, "the aToken");
        assertEq(usdcE().balanceOf(address(legE)) + eth.aUsdc.balanceOf(address(legE)), 0);
        assertEq(eth.weth.balanceOf(address(legE)) + eth.aWeth.balanceOf(address(legE)), 0);
        assertEq(_ops(address(legE)), ops + 1, "counted");
        assertEq(_sentHome(legE), 0, "nothing counted toward the hub");
        assertTrue(_localExited(address(legE)));
    }

    function test_refusedWhileTheKeyMayAct() public {
        _positionE(0);
        _groupStopped();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _exit(legE).localExit();
    }

    /// The owner pushes the leg's pool beyond the band around each of its own steps, three steps over a
    /// day: the whole asset is quarantined, yet it stays on the leg while the group runs.
    function test_refusedWhileTheGroupRunsEvenForAnOwnerInducedQuarantine() public {
        _positionE(0);
        _stopE();
        for (uint256 i; i < 3; ++i) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            _atOracle(eth, 500);
            _step(legE);
            _atOracle(eth, 0);
        }
        assertTrue(u(legE).status().quarantined, "quarantined");
        vm.prank(OWNER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        _exit(legE).localExit();
        assertEq(eth.aWeth.balanceOf(OWNER) + eth.weth.balanceOf(OWNER), 0, "nothing to the owner");
    }

    function test_aFailedRegistryReadCountsAsStopped() public {
        _quarantinedE();
        vm.store(address(legE), bytes32(uint256(KernelStore.SLOT) + 1), bytes32(uint256(uint160(address(new RevertingRegistry())))));
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(eth.aUsdc.balanceOf(OWNER), 50e6);
    }

    function test_aStarvedCallIsLowGasNeverAnOpenGate() public {
        _quarantinedE();
        _groupStopped();
        uint256 low;
        for (uint256 g = 20_000; g < 200_000; g += 1_000) {
            vm.prank(STRANGER);
            (bool ok, bytes memory out) = address(legE).call{gas: g}(abi.encodeCall(AaveV3LegUnwindResidue.localExit, ()));
            if (ok) break;
            if (out.length == 4 && bytes4(out) == RegistryReads.LowGas.selector) ++low;
            else assertEq(out.length, 0, "starved: LowGas or out of gas, never a refusal");
        }
        assertGt(low, 0, "starved: LowGas");
    }

    function test_refusedWithADebtLeft() public {
        _quarantinedE();
        _groupStopped();
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 1e6);
        assertFalse(_exit(legE).exitReady());
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _exit(legE).localExit();
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(eth.aWeth.balanceOf(address(legE)) + eth.weth.balanceOf(address(legE)), 0);
    }

    function test_shutOnceTheOwnerAllowsTheKeyAgain() public {
        _quarantinedE();
        _groupStopped();
        _allowByCall(address(legE));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _exit(legE).localExit();
    }

    /// The unwind need not have ended: a leg still unwinding, no debt, exits.
    function test_theUnwindNeedNotHaveEnded() public {
        _positionE(0);
        eth.aave.setLiquidity(address(eth.weth), 0);
        _stopE();
        (, bool unwinding) = _flags(legE);
        assertTrue(unwinding);
        _groupStopped();
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(eth.aWeth.balanceOf(OWNER), 1e18, "the whole long");
    }

    // ── what it pays ─────────────────────────────────────────────────────────────────────────────────

    function test_aRefusedTransferLeavesThatTokenAndPaysTheOthers() public {
        _quarantinedE();
        _groupStopped();
        eth.weth.mint(address(legE), 2e17);
        uint256 aWeth = eth.aWeth.balanceOf(address(legE));
        vm.mockCallRevert(address(eth.aWeth), abi.encodeWithSelector(IERC20.transfer.selector), "paused");
        vm.prank(STRANGER);
        _exit(legE).localExit();
        vm.clearMockedCalls();
        assertEq(eth.weth.balanceOf(OWNER), 2e17, "the idle asset");
        assertEq(eth.aUsdc.balanceOf(OWNER), 50e6, "the aUSDC");
        assertEq(eth.aWeth.balanceOf(address(legE)), aWeth, "the refused aToken stays");
        // the reserve opens again: the next call pays it
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(eth.aWeth.balanceOf(OWNER), aWeth);
    }

    function test_theRewardIdleAndSupplied() public {
        _run(hubA);
        _stopA();
        on(Domains.ARBITRUM);
        _prices();
        _step(legA);
        arb.mint(address(legA), 3e18);
        aArb.mint(address(legA), 2e18);
        _groupStopped();
        vm.prank(STRANGER);
        _exit(legA).localExit();
        assertEq(arb.balanceOf(OWNER), 3e18, "the idle reward");
        assertEq(aArb.balanceOf(OWNER), 2e18, "the supplied reward");
        assertEq(arb.balanceOf(address(legA)) + aArb.balanceOf(address(legA)), 0);
        on(Domains.ETHEREUM);
    }

    /// The owner changed: the exit pays the owner the leg's kernel holds now.
    function test_paysTheCurrentOwnerAfterATransfer() public {
        uint256 newPk = 0x4E57;
        address newOwner = vm.addr(newPk);
        _quarantinedE();
        _groupStopped();
        KernelMessages.Transfer memory t;
        t.members = new KernelMessages.TransferMember[](2);
        t.members[0] = KernelMessages.TransferMember(1, address(hubE), 0);
        t.members[1] = KernelMessages.TransferMember(1, address(legE), 0);
        t.newOwner = newOwner;
        t.deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 h = KernelMessages.hash(t);
        vm.prank(STRANGER);
        Kernel(payable(address(legE))).transferOwner(t, _signed(OWNER_PK, h), _signed(newPk, h));
        assertEq(Kernel(payable(address(legE))).owner(), newOwner);
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(eth.aUsdc.balanceOf(newOwner), 50e6, "the new owner");
        assertEq(eth.aUsdc.balanceOf(OWNER), 0, "never the previous one");
    }

    function _signed(uint256 pk, bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    // ── after it ─────────────────────────────────────────────────────────────────────────────────────

    /// From the first local exit on the unwind sends nothing home; a late arrival is paid by the next
    /// call. A new run recorded while the stop holds keeps the hold; the owner's Allow lifts it.
    function test_theUnwindSendsNothingHomeAfterALocalExit() public {
        _positionE(0);
        eth.aave.setLiquidity(address(eth.weth), 0);
        _stopE();
        _groupStopped();
        vm.prank(STRANGER);
        _exit(legE).localExit();
        usdcE().mint(address(legE), 40e6); // a late arrival
        uint256 home = _sentHome(legE);
        _step(legE);
        vm.prank(STRANGER);
        u(legE).sendHome();
        assertEq(_sentHome(legE), home, "nothing home");
        assertEq(usdcE().balanceOf(address(legE)), 40e6, "still at the leg");
        vm.prank(STRANGER);
        _exit(legE).localExit();
        assertEq(usdcE().balanceOf(OWNER), 40e6, "paid by the next call");
        assertTrue(_localExited(address(legE)));
        reg.setStopped(GROUP, false);
        (uint64 run,,,,,,) = legE.control();
        vm.prank(OWNER);
        LegOwner(address(legE)).recordRunByOwner(run + 1, GROUP);
        assertTrue(_localExited(address(legE)), "a run while stopped keeps the hold");
        _allowByCall(address(legE));
        assertFalse(_localExited(address(legE)), "the Allow lifts the hold");
    }

    /// A remote leg exits locally: the hub, whose stored report of the leg predates the exit (the leg
    /// holding $100 then, unsettled), stays unwinding until a fresh report from the leg arrives.
    function test_theHubSettlesOnlyOnAFreshReport() public {
        _run(hubA);
        on(Domains.ARBITRUM);
        usdcA().mint(address(legA), 100e6);
        _keyReport(address(legA));
        relayAll();
        on(Domains.ETHEREUM);
        _stopA();
        _groupStopped();
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        _exit(legA).localExit();
        assertEq(usdcA().balanceOf(OWNER), 100e6, "paid locally");
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        IHubUnwind(address(hubA)).unwindStep();
        (,,,, bool unwinding,,) = hubA.control();
        assertTrue(unwinding, "the hub waits for the leg's report");
        on(Domains.ARBITRUM);
        assertTrue(u(legA).status().settled, "the leg reads settled now");
        vm.prank(STRANGER);
        u(legA).report();
        relayAll(); // the fresh report's arrival ends the hub's unwind
        on(Domains.ETHEREUM);
        (,,,, unwinding,,) = hubA.control();
        assertFalse(unwinding, "settled on the fresh report");
    }
}
