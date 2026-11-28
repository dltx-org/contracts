// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberStore} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {Settings} from "../src/Types.sol";

/*
 * The owner's own call takes the next owner nonce, so the message the owner signed at it and nobody
 * relayed yet never lands after the call and undoes it, at the hub and at a leg; and a leg beside its hub
 * takes no run from its owner (its hub starts and stops its runs).
 */
contract OwnerCallsVoidSignedTest is HyperCoreWorld {
    function _signed(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    function _deadline() internal view returns (uint256) {
        return vm.getBlockTimestamp() + 1 hours;
    }

    function test_theHubsCallVoidsTheWithdrawRequestSignedBeforeIt() public {
        on(Domains.ETHEREUM);
        HubOwner o = HubOwner(address(hubE));
        uint64 next = o.lastOwnerNonce() + 1;
        OwnerMessages.RequestWithdraw memory m =
            OwnerMessages.RequestWithdraw(block.chainid, address(hubE), type(uint256).max, 0, next, _deadline());
        bytes memory sig = _signed(OwnerMessages.hash(m));
        vm.prank(OWNER);
        o.requestWithdraw(0);
        assertEq(o.lastOwnerNonce(), next, "the call took the nonce");
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        o.requestWithdrawSigned(m, sig);
    }

    function test_theHubsCallVoidsTheSettingSignedBeforeIt() public {
        on(Domains.ETHEREUM);
        HubOwner o = HubOwner(address(hubE));
        uint64 next = o.lastOwnerNonce() + 1;
        OwnerMessages.SetSetting memory m = OwnerMessages.SetSetting(
            block.chainid, address(hubE), Settings.HUB_FAST_FEE_CAP, bytes32(uint256(40)), 0, next, _deadline()
        );
        bytes memory sig = _signed(OwnerMessages.hash(m));
        vm.prank(OWNER);
        o.setSetting(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(20)));
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        o.setSettingSigned(m, sig);
        (uint16 fast,) = o.limits();
        assertEq(fast, 20, "the call's value stands");
    }

    function test_aLegsCallVoidsTheSettingSignedBeforeIt() public {
        on(Domains.HYPEREVM);
        LegOwner o = LegOwner(address(legH));
        uint64 next = o.lastOwnerNonce() + 1;
        OwnerMessages.SetSetting memory m = OwnerMessages.SetSetting(
            block.chainid, address(legH), Settings.HL_FAST_FEE_CAP, bytes32(uint256(40)), 0, next, _deadline()
        );
        bytes memory sig = _signed(OwnerMessages.hash(m));
        vm.prank(OWNER);
        o.setSetting(Settings.HL_FAST_FEE_CAP, bytes32(uint256(20)));
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        o.setSettingSigned(m, sig);
        (, uint16 fast,,,,,) = legH.limits();
        assertEq(fast, 20);
    }

    /// The owner's run by its call, at a leg beside its hub as at any other, takes no owner nonce: the
    /// run number is its own stream, so the call voids no signed message.
    function test_theOwnersRunByCallUsesNoNonce() public {
        _run(hubE);
        on(Domains.ETHEREUM);
        LegOwner o = LegOwner(address(legE));
        (uint64 e,,,,,,) = legE.control();
        uint64 nonce = o.lastOwnerNonce();
        vm.prank(OWNER);
        o.recordRunByOwner(e + 1, GROUP);
        (uint64 now_,,,,,,) = legE.control();
        assertEq(now_, e + 1, "the run recorded");
        assertEq(o.lastOwnerNonce(), nonce, "no nonce used");
    }
}
