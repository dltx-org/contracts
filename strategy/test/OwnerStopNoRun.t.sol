// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {FeeRaiseHelpers} from "./FeeIncreases.t.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {MemberState} from "../src/MemberState.sol";
import {Settings} from "../src/Types.sol";

/*
 * The owner's Stop at a hub with no run active (the creation's run closed by the world): the hub stops as
 * at any time (revoked, its unwind begun with nothing to unwind) and drops the performance raise not yet
 * applied, as every stop does; the rate in force stays, and a setting the owner set before it stays in
 * force. A second Stop of the hub, now revoked, is refused and changes nothing.
 */
contract OwnerStopNoRunTest is FeeRaiseHelpers {
    function test_owner_stop_with_no_run_drops_the_raise() public {
        (,, bool active) = hub.runState();
        assertFalse(active, "no run active");
        vm.prank(OWNER);
        _owner().setSetting(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(20)));
        _setRate(3_000);
        assertEq(_pending(), 3_000, "the performance raise waits for its charge");

        vm.prank(OWNER);
        _ownerStop(address(hub));
        assertTrue(_revoked(address(hub)), "the hub stopped");

        assertEq(_pending(), 0, "the performance raise dropped");
        assertEq(_rate(), 1_500, "the old rate stays");
        (uint16 cap,) = _owner().limits();
        assertEq(cap, 20, "the setting stays in force");

        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(address(hub))).ownerStop();
    }
}
