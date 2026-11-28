// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockERC20} from "./mocks/Mocks.sol";
import {MemberState, TransferStore} from "../src/MemberState.sol";
import {MemberTransport} from "../src/MemberTransport.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {Domains} from "./Helpers.sol";

/*
 * The unwind's close when its cash cannot go home: USDC refusing the leg's approval (a pause, an address
 * blocked) fails only the move home, never the reduce-only order sent in the same step, and leaves no
 * allowance; the cash goes at a later step.
 */
contract HyperliquidLegUnwindCashBlockedTest is HyperCoreWorld {
    function _ops() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(legH), bytes32(uint256(TransferStore.SLOT) + 13))) >> 64);
    }

    function _sentHome() internal view returns (uint256) {
        (uint256[4] memory sentTo,,) = legH.counters();
        return sentTo[0];
    }

    /// A short open on HyperCore, 2 USDC on the leg's HyperEVM side, the strategy stopped by its owner.
    function _stoppedWithCash() internal {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-400_000, EQUITY);
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        MockERC20(USDC_HYPEREVM).mint(address(legH), 2e6);
    }

    function _step() internal {
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(address(legH)).unwindStep();
    }

    /// The step's close stands, its cash stays, no allowance is left; once USDC accepts the approval,
    /// the next step sends the cash home.
    function _closesThenSends(address blocked) internal {
        _stoppedWithCash();
        MockERC20 usdc = MockERC20(USDC_HYPEREVM);
        usdc.setFrozen(blocked, true);
        uint256 n = _count();
        uint64 ops = _ops();
        _step();
        assertEq(_count(), n + 1, "the close order went");
        (uint24 id,) = _action(n);
        assertEq(id, 1, "an order");
        assertEq(_ops(), ops + 1, "the step counted");
        assertEq(usdc.balanceOf(address(legH)), 2e6, "the cash waits on the leg");
        assertEq(usdc.allowance(address(legH), MESSENGER), 0, "no allowance left");
        assertEq(_sentHome(), 0, "nothing counted as sent");

        usdc.setFrozen(blocked, false);
        vm.roll(vm.getBlockNumber() + 20);
        _step();
        assertEq(usdc.balanceOf(address(legH)), 0, "the cash left");
        assertEq(_sentHome(), 2e6, "counted as sent home");
        assertEq(usdc.allowance(address(legH), MESSENGER), 0, "the burn took the allowance");
    }

    /// USDC refusing every approval of the messenger, as a pause refuses every approval.
    function test_closeStandsWhileApprovalsRefused() public {
        _closesThenSends(MESSENGER);
    }

    /// USDC blocking the leg itself.
    function test_closeStandsWhileLegBlocked() public {
        _closesThenSends(address(legH));
    }

    /// The cross-chain half is the leg's own call only.
    function test_remoteToHubIsTheLegsOwnCall() public {
        _stoppedWithCash();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        MemberTransport(address(legH)).remoteToHub(2e6, 0);
    }
}
