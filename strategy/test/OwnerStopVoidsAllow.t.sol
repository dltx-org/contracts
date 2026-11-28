// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";

/*
 * The owner's Stop and an Allow at a leg, through the kernel: a Stop raises the leg's count of stops, so
 * an Allow signed before it is refused `StaleStop` and the owner's latest instruction holds. A Stop at a
 * leg already revoked is refused (`AlreadyStopped`), signed or called, and changes nothing: no relayed
 * Stop is a no-op. An Allow signed while the leg is revoked stays usable until its deadline or a later
 * owner nonce, and once it lands the next Stop acts. The Hyperliquid leg on HyperEVM and the AAVE V3 leg
 * on Arbitrum.
 */
contract OwnerStopVoidsAllowTest is HyperCoreWorld {
    function setUp() public override {
        super.setUp();
        _run(hubH);
        _run(hubA);
    }

    function _sig(bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r_, bytes32 s) = vm.sign(OWNER_PK, digest);
        return abi.encodePacked(r_, s, v);
    }

    function _control(address leg) internal view returns (uint64 run, bool revoked, uint64 stops) {
        (run,,, revoked,,, stops) = MemberBase(leg).control();
    }

    function _allow(address leg, uint64 nonce) internal view returns (OwnerMessages.Allow memory a, bytes memory sig) {
        (uint64 run,, uint64 stops) = _control(leg);
        a = OwnerMessages.Allow(block.chainid, leg, run, stops, 0, nonce, vm.getBlockTimestamp() + 1 hours);
        sig = _sig(OwnerSig.digest(OwnerMessages.hash(a)));
    }

    /// The leg on chain `d`: an Allow signed at its count of stops, then the owner's Stop (`signed`, or
    /// by call): the Allow refused `StaleStop`; a second Stop refused `AlreadyStopped`, signed and called,
    /// the count unmoved; an Allow signed now lands, and the next Stop acts again.
    function _stopVoidsAllow(address leg, uint32 d, bool signed) internal {
        on(d);
        (uint64 run,, uint64 stops) = _control(leg);
        (OwnerMessages.Allow memory early, bytes memory earlySig) = _allow(leg, 1);
        if (signed) {
            _ownerStopSigned(leg, d);
        } else {
            vm.prank(OWNER);
            _ownerStop(leg);
        }
        (uint64 runAfter, bool revoked, uint64 stopsAfter) = _control(leg);
        assertTrue(revoked, "stopped");
        assertEq(stopsAfter, stops + 1, "the count raised");
        assertEq(runAfter, run, "the run unmoved");
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.StaleStop.selector);
        LegOwner(leg).allowSigned(early, earlySig);

        // a Stop at the leg already revoked: refused, by signature and by call, nothing changed
        KernelMessages.Stop memory again = _stopFor(leg, d);
        bytes memory againSig = _stopSig(again, OWNER_PK);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(leg)).ownerStopSigned(again, againSig);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.AlreadyStopped.selector);
        Kernel(payable(leg)).ownerStop();
        (,, uint64 still) = _control(leg);
        assertEq(still, stopsAfter, "the count unmoved");

        // an Allow signed while revoked lands; the next Stop acts, and the one refused above is stale
        (OwnerMessages.Allow memory a, bytes memory aSig) = _allow(leg, 2);
        vm.prank(STRANGER);
        LegOwner(leg).allowSigned(a, aSig);
        (, revoked,) = _control(leg);
        assertFalse(revoked, "allowed");
        vm.prank(STRANGER);
        Kernel(payable(leg)).ownerStopSigned(again, againSig);
        (, revoked, stopsAfter) = _control(leg);
        assertTrue(revoked, "stopped again: the Stop signed at this count acts once the leg is allowed");
        assertEq(stopsAfter, still + 1);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.StaleStop.selector);
        Kernel(payable(leg)).ownerStopSigned(again, againSig);
    }

    function test_signed_stop_voids_an_allow() public {
        _stopVoidsAllow(address(legH), Domains.HYPEREVM, true);
        _stopVoidsAllow(address(legA), Domains.ARBITRUM, true);
    }

    function test_stop_by_call_voids_an_allow() public {
        _stopVoidsAllow(address(legH), Domains.HYPEREVM, false);
        _stopVoidsAllow(address(legA), Domains.ARBITRUM, false);
    }
}
