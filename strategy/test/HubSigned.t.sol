// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockWallet1271} from "./kernel/mocks/MockLogics.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {HubState} from "../src/HubState.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {Settings} from "../src/Types.sol";

/*
 * The owner's signed actions at the hub on Ethereum (`hubE`, its AAVE V3 leg `legE` beside it, the leg
 * the kind's member 1): a withdraw request and a setting for the hub or for the leg, each relayed by
 * anyone, named to the hub on chain 1, within its deadline, under the hub's own nonce. An ERC-1271 owner's
 * signature counts here. A message named to the hub is refused at a leg.
 */
contract HubSignedTest is AaveWorld {
    uint256 internal constant OTHER_PK = 0xBAD0;
    uint8 internal constant LEG = 1;

    function _o() internal view returns (HubOwner) {
        return HubOwner(address(hubE));
    }

    function _deadline() internal view returns (uint256) {
        return vm.getBlockTimestamp() + 1 hours;
    }

    function _signed(uint256 pk, bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    function _withdrawMsg(uint256 amount, uint64 nonce) internal view returns (OwnerMessages.RequestWithdraw memory) {
        return OwnerMessages.RequestWithdraw(block.chainid, address(hubE), amount, 0, nonce, _deadline());
    }

    function _setMsg(uint8 key, uint256 value, uint64 nonce)
        internal
        view
        returns (OwnerMessages.SetSetting memory)
    {
        return OwnerMessages.SetSetting(
            block.chainid, address(hubE), key, bytes32(value), 0, nonce, _deadline()
        );
    }

    /// The slot the owner's withdraw request is stored in, learnt from the owner's own call.
    function _requestSlot() internal returns (bytes32 slot) {
        vm.record();
        vm.prank(OWNER);
        _o().requestWithdraw(1);
        (, bytes32[] memory writes) = vm.accesses(address(hubE));
        assertEq(writes.length, 2, "the request and the owner nonce the call used");
        slot = writes[0] == OwnerStore.SLOT ? writes[1] : writes[0];
    }

    function test_request_withdraw_signed() public {
        assertEq(block.chainid, 1, "on Ethereum");
        bytes32 slot = _requestSlot();
        OwnerMessages.RequestWithdraw memory m = _withdrawMsg(5e6, 2); // the call used nonce 1
        // a stranger's signature is refused, and changes nothing
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotOwner.selector);
        _o().requestWithdrawSigned(m, _signed(OTHER_PK, OwnerMessages.hash(m)));
        assertEq(uint256(vm.load(address(hubE), slot)), 1);
        // the owner's, relayed by a stranger: recorded as the owner's call records it
        bytes memory sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.expectEmit(address(hubE));
        emit HubState.WithdrawRequested(5e6);
        vm.prank(STRANGER);
        _o().requestWithdrawSigned(m, sig);
        assertEq(uint256(vm.load(address(hubE), slot)), 5e6, "the request recorded");
        assertEq(_o().lastOwnerNonce(), 2);
        // replayed: refused
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o().requestWithdrawSigned(m, sig);
        // a newer one (a gap allowed) voids every older one not yet used
        OwnerMessages.RequestWithdraw memory older = _withdrawMsg(7e6, 3);
        bytes memory olderSig = _signed(OWNER_PK, OwnerMessages.hash(older));
        OwnerMessages.RequestWithdraw memory newer = _withdrawMsg(type(uint256).max, 4);
        _o().requestWithdrawSigned(newer, _signed(OWNER_PK, OwnerMessages.hash(newer)));
        assertEq(uint256(vm.load(address(hubE), slot)), type(uint256).max, "everything");
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o().requestWithdrawSigned(older, olderSig);
        // the deadline rules
        OwnerMessages.RequestWithdraw memory late = _withdrawMsg(1e6, 5);
        late.deadline = vm.getBlockTimestamp() - 1;
        vm.expectRevert(OwnerStore.Expired.selector);
        _o().requestWithdrawSigned(late, _signed(OWNER_PK, OwnerMessages.hash(late)));
        // a message for another chain, or another member, is refused
        late.deadline = _deadline();
        late.chainId = 42161;
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o().requestWithdrawSigned(late, _signed(OWNER_PK, OwnerMessages.hash(late)));
        late.chainId = 1;
        late.member = address(hubA);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o().requestWithdrawSigned(late, _signed(OWNER_PK, OwnerMessages.hash(late)));
        assertEq(_o().lastOwnerNonce(), 4, "no refusal used a nonce");
        // the owner's call takes the next nonce
        vm.prank(OWNER);
        _o().requestWithdraw(2e6);
        assertEq(_o().lastOwnerNonce(), 5);
    }

    function test_set_setting_signed() public {
        // for the hub: in force as by the owner's call
        OwnerMessages.SetSetting memory m = _setMsg(Settings.HUB_FAST_FEE_CAP, 20, 1);
        bytes memory sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.expectEmit(address(hubE));
        emit HubOwner.SettingApplied(Settings.HUB_FAST_FEE_CAP, bytes32(uint256(20)));
        vm.prank(STRANGER);
        _o().setSettingSigned(m, sig);
        (uint16 cap,) = _o().limits();
        assertEq(cap, 20, "in force");
        // replayed: refused
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o().setSettingSigned(m, sig);
        // the call form's rules: a leg's key, or a value out of bounds, refused
        m = _setMsg(Settings.AAVE_HEALTH_FLOOR, 1.5e18, 2);
        vm.expectRevert(HubOwner.UnknownSetting.selector);
        _o().setSettingSigned(m, _signed(OWNER_PK, OwnerMessages.hash(m)));
        m = _setMsg(Settings.HUB_FAST_FEE_CAP, 10_001, 2);
        vm.expectRevert(HubState.BadParams.selector);
        _o().setSettingSigned(m, _signed(OWNER_PK, OwnerMessages.hash(m)));
        assertEq(_o().lastOwnerNonce(), 1, "a refused setting uses no nonce");
    }

    function test_erc1271_owner_at_hub() public {
        // the owner a contract wallet that accepts every signature: its answer counts on chain 1
        vm.etch(OWNER, type(MockWallet1271).runtimeCode);
        bytes memory junk = _signed(OTHER_PK, keccak256("anything"));
        OwnerMessages.RequestWithdraw memory m = _withdrawMsg(9e6, 1);
        vm.expectEmit(address(hubE));
        emit HubState.WithdrawRequested(9e6);
        vm.prank(STRANGER);
        _o().requestWithdrawSigned(m, junk);
        OwnerMessages.SetSetting memory s = _setMsg(Settings.HUB_FAST_FEE_CAP, 20, 2);
        vm.prank(STRANGER);
        _o().setSettingSigned(s, junk);
        assertEq(_o().lastOwnerNonce(), 2);
    }

    function test_hub_signature_at_leg_refused() public {
        // a setting named to the hub, relayed to the leg beside it: not the leg's
        OwnerMessages.SetSetting memory m = _setMsg(Settings.HUB_FAST_FEE_CAP, 20, 1);
        bytes memory sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        LegOwner(address(legE)).setSettingSigned(m, sig);
        assertEq(LegOwner(address(legE)).lastOwnerNonce(), 0);
        // and the hub's message still acts at the hub
        vm.prank(STRANGER);
        _o().setSettingSigned(m, sig);
        // the converse: one named to the leg is refused at the hub
        m.member = address(legE);
        m.nonce = 2;
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o().setSettingSigned(m, _signed(OWNER_PK, OwnerMessages.hash(m)));
        // a selector the hub's modules do not hold is refused
        (bool ok, bytes memory ret) = address(hubE).call(abi.encodeWithSignature("nothingHere()"));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.Unsupported.selector);
    }
}
