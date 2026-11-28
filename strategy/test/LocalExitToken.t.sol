// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockERC20, MockToken} from "./mocks/Mocks.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

/*
 * The local exit of one named token, `localExitToken`, at every leg type through the shared owner module:
 * anyone, under the local exit's gate (the leg revoked, its group stopped at the registry, the leg flat by
 * its type's `exitReady()`, read by a bounded call to itself), the leg's whole balance of any ERC-20 on
 * its chain to the owner, best-effort, one transfer per call; from then on the unwind sends nothing home.
 */
contract LocalExitTokenTest is HyperCoreWorld {
    MockToken internal gift;

    function setUp() public override {
        super.setUp();
        gift = new MockToken(18);
    }

    function _ops(address l) internal view returns (uint64) {
        return uint64(uint256(vm.load(l, bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    function _sentHome(address l) internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = legE.counters();
        if (l == address(legH)) (sentTo,,) = legH.counters();
        return sentTo[0];
    }

    /// legE running, then stopped by its owner, flat, its group stopped at the registry.
    function _stoppedE() internal {
        _run(hubE);
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        reg.setStopped(GROUP, true);
    }

    function _exitToken(address leg, address token) internal {
        vm.prank(STRANGER);
        LegOwner(leg).localExitToken(token);
    }

    function test_aStrangersTokenGoesToTheOwner() public {
        _stoppedE();
        gift.mint(address(legE), 5e18);
        MockERC20(USDC_ETHEREUM).mint(address(legE), 9e6);
        uint64 ops = _ops(address(legE));
        vm.expectEmit(address(legE));
        emit MemberState.LocalExitPaid(address(gift), 5e18);
        _exitToken(address(legE), address(gift));
        assertEq(gift.balanceOf(OWNER), 5e18);
        assertEq(gift.balanceOf(address(legE)), 0);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(legE)), 9e6, "one token per call");
        assertEq(_ops(address(legE)), ops + 1, "counted");
        // the unwind sends nothing home from now on
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(address(legE)).sendHome();
        assertEq(_sentHome(address(legE)), 0, "nothing home");
        _exitToken(address(legE), USDC_ETHEREUM);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(OWNER), 9e6, "USDC by name too");
    }

    function test_theGate() public {
        _run(hubE);
        gift.mint(address(legE), 1e18);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        LegOwner(address(legE)).localExitToken(address(gift));
        vm.prank(OWNER);
        _ownerStop(address(hubE));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        LegOwner(address(legE)).localExitToken(address(gift));
        reg.setStopped(GROUP, true);
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 1e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        LegOwner(address(legE)).localExitToken(address(gift));
        eth.aave.setDebt(address(legE), USDC_ETHEREUM, 0);
        _exitToken(address(legE), address(gift));
        assertEq(gift.balanceOf(OWNER), 1e18);
    }

    /// The leg's `exitReady()` read failing is not ready.
    function test_aFailedExitReadyReadIsNotReady() public {
        _stoppedE();
        gift.mint(address(legE), 1e18);
        vm.mockCallRevert(address(legE), abi.encodeWithSignature("exitReady()"), "down");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        LegOwner(address(legE)).localExitToken(address(gift));
    }

    function test_aStarvedCallIsLowGas() public {
        _stoppedE();
        gift.mint(address(legE), 1e18);
        uint256 low;
        for (uint256 g = 20_000; g < 250_000; g += 1_000) {
            vm.prank(STRANGER);
            (bool ok, bytes memory out) =
                address(legE).call{gas: g}(abi.encodeCall(LegOwner.localExitToken, (address(gift))));
            if (ok) break;
            if (out.length == 4 && bytes4(out) == RegistryReads.LowGas.selector) ++low;
            else assertEq(out.length, 0, "starved: LowGas or out of gas, never a refusal");
        }
        assertGt(low, 0, "starved: LowGas");
    }

    /// A token that refuses the transfer, or has no code, pays nothing and never reverts.
    function test_aRefusedOrCodelessTokenPaysNothing() public {
        _stoppedE();
        gift.mint(address(legE), 1e18);
        vm.mockCall(address(gift), abi.encodeWithSelector(IERC20.transfer.selector), abi.encode(false));
        uint64 ops = _ops(address(legE));
        _exitToken(address(legE), address(gift));
        vm.clearMockedCalls();
        assertEq(gift.balanceOf(address(legE)), 1e18, "refused: it stays");
        _exitToken(address(legE), address(0xdead));
        assertEq(_ops(address(legE)), ops, "nothing paid, nothing counted");
    }

    /// At the Hyperliquid leg, gated by its own `exitReady()`: a move of money in its window holds it.
    function test_atTheHyperliquidLeg() public {
        _run(hubH);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        core.setMargin(0, address(legH), 0, 0, 0);
        vm.roll(vm.getBlockNumber() + 10);
        reg.setStopped(GROUP, true);
        gift.mint(address(legH), 2e18);
        vm.store(address(legH), bytes32(uint256(TransferStore.SLOT) + 13), bytes32(uint256(vm.getBlockNumber()) << 128));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        LegOwner(address(legH)).localExitToken(address(gift));
        vm.roll(vm.getBlockNumber() + 3);
        _exitToken(address(legH), address(gift));
        assertEq(gift.balanceOf(OWNER), 2e18);
    }
}
