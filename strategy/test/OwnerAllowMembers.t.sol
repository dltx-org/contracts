// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {Domains} from "./Helpers.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {Settings} from "../src/Types.sol";

/*
 * One owner rule at every member: the hub takes the same Allow as a leg, by the owner's call (`allow`,
 * the next owner nonce used) or its signed message (`allowSigned`, relayed by anyone), on the run the
 * member records (`WrongRun`), at its count of stops now (`StaleStop`), at its owner generation
 * (`StaleGeneration`), with a nonce above its last (`StaleNonce`), before its deadline (`Expired`). Each
 * Allow lifts its own member's stop only. A leg beside its hub takes its own Allow and its own settings,
 * by call or signature, as a leg on another chain does.
 */
contract OwnerAllowMembersTest is AaveWorld {
    function setUp() public override {
        super.setUp();
        _run(hubE);
    }

    /// The owner's Stop at the hub, every leg told.
    function _stopHub() internal {
        vm.prank(OWNER);
        _ownerStop(address(hubE));
    }

    function _sig(OwnerMessages.Allow memory a) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(OwnerMessages.hash(a)));
        return abi.encodePacked(r, s, v);
    }

    function _revokedOf(address m) internal view returns (bool r) {
        (,,, r,,,) = MemberBase(m).control();
    }

    /// The owner's call at the hub: the hub's run at its count of stops, else `WrongRun` or `StaleStop`;
    /// a stranger refused; the hub lifted, the leg beside it still stopped, the next nonce used.
    function test_hub_allow_by_call() public {
        _stopHub();
        (uint64 e,,,,,, uint64 stops) = hubE.control();
        IHubOwner h = IHubOwner(address(hubE));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        h.allow(e, stops);
        vm.startPrank(OWNER);
        vm.expectRevert(MemberState.WrongRun.selector);
        h.allow(e + 1, stops);
        vm.expectRevert(MemberState.StaleStop.selector);
        h.allow(e, stops - 1);
        vm.expectEmit(address(hubE));
        emit MemberState.ExecutionAllowed(e);
        h.allow(e, stops);
        vm.stopPrank();
        assertFalse(_revokedOf(address(hubE)), "the hub allowed");
        assertTrue(_revokedOf(address(legE)), "the leg beside it takes its own");
        assertEq(h.lastOwnerNonce(), 1, "the call used the next nonce");
    }

    /// The owner's signed Allow at the hub, relayed by a stranger, refused for another run, a stale count
    /// of stops, another generation, a past deadline, another member; once used, its replay is stale. The
    /// owner's call voids a signed Allow at the nonce it takes.
    function test_hub_allow_signed() public {
        _stopHub();
        IHubOwner h = IHubOwner(address(hubE));
        OwnerMessages.Allow memory a = _allowNow(address(hubE));
        // the call takes nonce 1: the message signed at it never lands after the call
        vm.prank(OWNER);
        h.allow(a.runEpoch, a.stopCount);
        _stopHub();
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        h.allowSigned(a, _sig(a));

        a = _allowNow(address(hubE));
        OwnerMessages.Allow memory bad = _allowNow(address(hubE));
        bad.runEpoch += 1;
        vm.expectRevert(MemberState.WrongRun.selector);
        h.allowSigned(bad, _sig(bad));
        bad = _allowNow(address(hubE));
        bad.stopCount -= 1;
        vm.expectRevert(MemberState.StaleStop.selector);
        h.allowSigned(bad, _sig(bad));
        bad = _allowNow(address(hubE));
        bad.generation = 1;
        vm.expectRevert(OwnerStore.StaleGeneration.selector);
        h.allowSigned(bad, _sig(bad));
        bad = _allowNow(address(hubE));
        bad.deadline = vm.getBlockTimestamp() - 1;
        vm.expectRevert(OwnerStore.Expired.selector);
        h.allowSigned(bad, _sig(bad));
        bad = _allowNow(address(hubE));
        bad.member = address(legE);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        h.allowSigned(bad, _sig(bad));
        assertTrue(_revokedOf(address(hubE)), "no refusal allowed");

        bytes memory sig = _sig(a);
        vm.prank(STRANGER);
        h.allowSigned(a, sig);
        assertFalse(_revokedOf(address(hubE)), "allowed");
        assertTrue(_revokedOf(address(legE)), "the leg beside it takes its own");
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        h.allowSigned(a, sig);
    }

    /// The leg beside its hub takes its own Allow, by the owner's call and by its signed message, as a
    /// leg on another chain does; a message named to the hub is not the leg's.
    function test_leg_beside_hub_allows_itself() public {
        _stopHub();
        OwnerMessages.Allow memory toHub = _allowNow(address(hubE));
        vm.expectRevert(OwnerStore.NotNamed.selector);
        LegOwner(address(legE)).allowSigned(toHub, _sig(toHub));
        // by call
        (uint64 e,,,,,, uint64 stops) = legE.control();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.StaleStop.selector);
        LegOwner(address(legE)).allow(e, stops + 1);
        vm.prank(OWNER);
        LegOwner(address(legE)).allow(e, stops);
        assertFalse(_revokedOf(address(legE)));
        assertTrue(_revokedOf(address(hubE)), "the hub takes its own");
        // signed, after another stop at the leg
        vm.prank(OWNER);
        _ownerStop(address(legE));
        OwnerMessages.Allow memory a = _allowNow(address(legE));
        vm.prank(STRANGER);
        LegOwner(address(legE)).allowSigned(a, _sig(a));
        assertFalse(_revokedOf(address(legE)));
        assertEq(LegOwner(address(legE)).lastOwnerNonce(), 2);
    }

    /// The leg beside its hub takes its own setting by the owner's signed message, relayed by anyone,
    /// named to the leg.
    function test_leg_beside_hub_signed_setting() public {
        OwnerMessages.SetSetting memory m = OwnerMessages.SetSetting(
            block.chainid,
            address(legE),
            Settings.AAVE_HEALTH_FLOOR,
            bytes32(uint256(1.5e18)),
            0,
            1,
            vm.getBlockTimestamp() + 1 hours
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(OwnerMessages.hash(m)));
        vm.prank(STRANGER);
        LegOwner(address(legE)).setSettingSigned(m, abi.encodePacked(r, s, v));
        (uint64 floor,,,,) = legE.limits();
        assertEq(floor, 1.5e18, "in force at the leg");
        on(Domains.ETHEREUM);
        assertEq(IHubOwner(address(hubE)).lastOwnerNonce(), 0, "the hub's nonces untouched");
    }
}
