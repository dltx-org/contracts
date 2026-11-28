// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {HubFeeWorld} from "./HubFee.t.sol";
import {Hub} from "../src/Hub.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubFee, IHubValue} from "../src/interfaces/IHub.sol";

/*
 * The hub's family fits 20,480 bytes of runtime code each, read from the compiler's own output.
 */
contract HubSizesTest is Test {
    uint256 internal constant LIMIT = 20_480;

    function _runtime(string memory name) internal view returns (uint256) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        return vm.parseJsonBytes(json, ".deployedBytecode.object").length;
    }

    function test_hub_family_sizes() public view {
        string[5] memory family = ["Hub", "HubFee", "HubUnwind", "HubOwner", "HubValue"];
        for (uint256 i; i < family.length; ++i) {
            uint256 size = _runtime(family[i]);
            assertGt(size, 0, family[i]);
            assertLe(size, LIMIT, family[i]);
        }
    }
}

/*
 * What moved keeps its guards: `send` (the hub's, now the fee module's) and `snapshot` (the fee module's,
 * now the value module's) refuse a stranger as before; the hub's views and the valuation answer through
 * the hub as before; each module refuses a call at its own address and at the hub's logic.
 */
contract HubSplitTest is HubFeeWorld {

    function test_moved_selectors_keep_their_guards() public {
        _fundHub(1_000e6);
        vm.startPrank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        hub.send(2, 1e6, false, 0);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.snapshot();
        vm.stopPrank();
        // the run's key still acts through the hub
        vm.prank(KEY);
        hub.send(2, 1e6, false, 0);
        _instant();
        // at a module's own address, and at the hub's logic, nothing reads a hub
        vm.startPrank(KEY);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHubFee(address(feeModule)).send(2, 1e6, false, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHubValue(address(valueModule)).snapshot();
        vm.expectRevert(MemberState.NotAllowed.selector);
        Hub(address(valueModule)).books();
        vm.expectRevert(MemberState.NotAllowed.selector);
        hubImpl.send(2, 1e6, false, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hubImpl.settled();
        vm.stopPrank();
    }

    /// Every selector of the value module is reached through the hub (none falls to the owner module's
    /// refusal), and the charges' valuation is the value as `value` gives it.
    function test_value_selectors_reach_the_value_module() public {
        _fundHub(1_000e6);
        _instant();
        (bool ok, int256 v, bytes32 why) = _valueAt(_r());
        (bool ok2, int256 v2, bytes4 why2, uint64[4] memory seqs) = IHubValue(address(hub)).valuation(_r());
        assertTrue(ok);
        assertEq(ok2, ok);
        assertEq(v2, v);
        assertEq(bytes32(why2), why);
        assertEq(seqs[0], hub.reportOf(0).seq);
        assertEq(seqs[1], hub.reportOf(1).seq);
        (bool okp,, int256 vp,,,,,) = fee.preview(_r());
        assertTrue(okp);
        assertEq(vp, v);
        assertEq(hub.free(), 1_000e6);
        (, uint256 booked,) = hub.books();
        assertEq(booked, 1_000e6);
        (uint64 e,, bool active) = hub.runState();
        assertEq(e, 2);
        assertTrue(active);
        assertEq(hub.members().length, 4);
        assertFalse(hub.settled());
        // a hub logic takes only the value module whose code it pins
        vm.expectRevert(MemberBase.BadModule.selector);
        new Hub(
            USDC_ETHEREUM,
            address(feeModule),
            address(feeModule).codehash,
            address(unwindModule),
            address(unwindModule).codehash,
            address(ownerModule),
            address(ownerModule).codehash,
            address(valueModule),
            bytes32(uint256(1))
        );
    }
}
