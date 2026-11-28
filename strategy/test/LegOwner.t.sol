// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, WorldLeg} from "./fixtures/HubWorld.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockWallet1271} from "./kernel/mocks/MockLogics.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState, MemberStore} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";

/*
 * The owner's Allow at a leg, in the hub's world (the real hub on Ethereum; test legs leg3 on Arbitrum,
 * leg19 on HyperEVM and leg0 on Ethereum, each routing the legs' owner module): by the owner's call on
 * the leg's chain, or by the owner's signature relayed by anyone, named to the leg on its chain at its
 * owner generation, within its deadline, and under the nonce rule. An Allow lets the key act again, at
 * the leg's count of stops. The owner's Stop is the kernel's: the legs are stopped through it here. The
 * run's group is 3.
 */
contract LegOwnerTest is HubWorld {
    uint256 internal constant OTHER_PK = 0xBAD0;
    uint64 internal constant G = 3;

    function setUp() public virtual override {
        super.setUp();
        _fund(10e6, G);
        _relayMessages();
    }

    function _o(WorldLeg l) internal pure returns (LegOwner) {
        return LegOwner(address(l));
    }

    function _deadline() internal view returns (uint256) {
        return vm.getBlockTimestamp() + 1 hours;
    }

    function _signed(uint256 pk, bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    function _allowMsg(uint256 chainId, WorldLeg l, uint64 nonce) internal view returns (OwnerMessages.Allow memory) {
        return OwnerMessages.Allow(chainId, address(l), _epoch(address(l)), _stops(address(l)), 0, nonce, _deadline());
    }

    function _relayAllow(uint32 d, WorldLeg l, OwnerMessages.Allow memory m, bytes memory sig) internal {
        if (domain != d) on(d);
        vm.prank(STRANGER);
        _o(l).allowSigned(m, sig);
    }

    function _stops(address l) internal view returns (uint64 q) {
        (,,,,,, q) = WorldLeg(l).control();
    }

    function test_signed_allow_at_remote_leg() public {
        uint64 e = _epoch(address(leg19));
        _ownerStopSigned(address(leg19), Domains.HYPEREVM);
        _relayMessages();
        on(Domains.HYPEREVM);
        vm.prank(GROUP_KEY(G));
        vm.expectRevert(MemberState.Unwinding.selector);
        leg19.work();
        // an Allow while the unwind is under way: the key no longer revoked, the unwind left to clear
        OwnerMessages.Allow memory a = _allowMsg(999, leg19, 1);
        vm.expectEmit(address(leg19));
        emit MemberState.ExecutionAllowed(e);
        _relayAllow(Domains.HYPEREVM, leg19, a, _signed(OWNER_PK, OwnerMessages.hash(a)));
        assertFalse(_revoked(address(leg19)));
        assertTrue(_unwinding(address(leg19)), "the unwind clears itself");
        assertEq(_o(leg19).lastOwnerNonce(), 1, "the Stop took no nonce");
        // the unwind ends: the key acts again
        leg19.setUnwinding(false);
        vm.prank(GROUP_KEY(G));
        leg19.work();
        // a stranger's Allow is refused (leg3 stopped by its hub)
        assertTrue(_revoked(address(leg3)));
        on(Domains.ARBITRUM);
        OwnerMessages.Allow memory a3 = _allowMsg(42161, leg3, 1);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.NotOwner.selector);
        _o(leg3).allowSigned(a3, _signed(OTHER_PK, OwnerMessages.hash(a3)));
        assertTrue(_revoked(address(leg3)));
    }

    function test_call_forms() public {
        uint64 e = _epoch(address(leg3));
        on(Domains.ARBITRUM);
        vm.prank(OWNER);
        _ownerStop(address(leg3));
        assertTrue(_revoked(address(leg3)) && _unwinding(address(leg3)));
        assertEq(_epoch(address(leg3)), e);
        _relayMessages();
        assertTrue(_revoked(address(hub)), "the hub told");
        // the owner's call allows again, using the next nonce
        on(Domains.ARBITRUM);
        uint64 stops = _stops(address(leg3));
        address[3] memory others = [STRANGER, GROUP_KEY(G), address(hub)];
        for (uint256 i; i < 3; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotOwner.selector);
            _o(leg3).allow(e, stops);
        }
        vm.prank(OWNER);
        vm.expectRevert(MemberState.WrongRun.selector);
        _o(leg3).allow(e + 1, stops);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.StaleStop.selector);
        _o(leg3).allow(e, stops - 1);
        vm.prank(OWNER);
        _o(leg3).allow(e, stops);
        assertFalse(_revoked(address(leg3)));
        assertEq(_o(leg3).lastOwnerNonce(), 1, "the call took the next nonce");
        // stopped again, a message signed at nonce 1 is void; one above it acts
        _ownerStopSigned(address(leg3), Domains.ARBITRUM);
        on(Domains.ARBITRUM);
        OwnerMessages.Allow memory m = _allowMsg(42161, leg3, 1);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o(leg3).allowSigned(m, _signed(OWNER_PK, OwnerMessages.hash(m)));
        m = _allowMsg(42161, leg3, 2);
        _relayAllow(Domains.ARBITRUM, leg3, m, _signed(OWNER_PK, OwnerMessages.hash(m)));
        assertEq(_o(leg3).lastOwnerNonce(), 2);
    }

    function test_signature_for_another_member_refused() public {
        // an Allow signed for leg3 relayed to leg19
        OwnerMessages.Allow memory m = _allowMsg(42161, leg3, 1);
        m.runEpoch = _epoch(address(leg19));
        bytes memory sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        on(Domains.HYPEREVM);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o(leg19).allowSigned(m, sig);
        // an Allow for leg19 that names Arbitrum, relayed at leg19 on HyperEVM
        m = _allowMsg(42161, leg19, 1);
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o(leg19).allowSigned(m, sig);
        // the same leg type's member on another chain: leg19's message relayed to leg0 on Ethereum
        m = _allowMsg(999, leg19, 1);
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        on(Domains.ETHEREUM);
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o(leg0).allowSigned(m, sig);
        // a hub-named message at a leg
        m = OwnerMessages.Allow(1, address(hub), _epoch(address(leg0)), 0, 0, 1, _deadline());
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.expectRevert(OwnerStore.NotNamed.selector);
        _o(leg0).allowSigned(m, sig);
        // a signature over other fields is not the owner's
        m = _allowMsg(999, leg19, 1);
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        m.nonce = 2;
        on(Domains.HYPEREVM);
        vm.expectRevert(OwnerStore.NotOwner.selector);
        _o(leg19).allowSigned(m, sig);
        assertEq(_o(leg19).lastOwnerNonce() + _o(leg3).lastOwnerNonce() + _o(leg0).lastOwnerNonce(), 0);
    }

    function test_older_nonce_void_after_newer() public {
        OwnerMessages.Allow memory a = _allowMsg(999, leg19, 5);
        _relayAllow(Domains.HYPEREVM, leg19, a, _signed(OWNER_PK, OwnerMessages.hash(a)));
        assertEq(_o(leg19).lastOwnerNonce(), 5);
        // the same message again, and an older one signed before, are void
        bytes memory again = _signed(OWNER_PK, OwnerMessages.hash(a));
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o(leg19).allowSigned(a, again);
        OwnerMessages.Allow memory old = _allowMsg(999, leg19, 3);
        bytes memory oldSig = _signed(OWNER_PK, OwnerMessages.hash(old));
        vm.expectRevert(OwnerStore.StaleNonce.selector);
        _o(leg19).allowSigned(old, oldSig);
        // a newer one, past a gap, acts
        OwnerMessages.Allow memory s = _allowMsg(999, leg19, 9);
        _relayAllow(Domains.HYPEREVM, leg19, s, _signed(OWNER_PK, OwnerMessages.hash(s)));
        assertEq(_o(leg19).lastOwnerNonce(), 9);
        // nonces are each member's own: leg3 still takes nonce 1
        OwnerMessages.Allow memory s3 = _allowMsg(42161, leg3, 1);
        _relayAllow(Domains.ARBITRUM, leg3, s3, _signed(OWNER_PK, OwnerMessages.hash(s3)));
        assertEq(_o(leg3).lastOwnerNonce(), 1);
    }

    function test_deadline_rules() public {
        _ownerStopSigned(address(leg19), Domains.HYPEREVM);
        on(Domains.HYPEREVM);
        uint256 t = vm.getBlockTimestamp();
        OwnerMessages.Allow memory m = _allowMsg(999, leg19, 1);
        m.deadline = t - 1;
        bytes memory sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.expectRevert(OwnerStore.Expired.selector);
        _o(leg19).allowSigned(m, sig);
        // a signature made for later expires
        m.deadline = t + 1 hours;
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        vm.warp(t + 1 hours + 1);
        vm.expectRevert(OwnerStore.Expired.selector);
        _o(leg19).allowSigned(m, sig);
        assertTrue(_revoked(address(leg19)));
        // no limit on how far ahead a deadline lies: only the deadline, the nonce and the count end it
        vm.warp(t);
        m.deadline = t + 365 days;
        sig = _signed(OWNER_PK, OwnerMessages.hash(m));
        _o(leg19).allowSigned(m, sig);
        assertFalse(_revoked(address(leg19)));
        // at its deadline it holds
        _ownerStopSigned(address(leg19), Domains.HYPEREVM);
        on(Domains.HYPEREVM);
        OwnerMessages.Allow memory a = _allowMsg(999, leg19, 2);
        a.deadline = t;
        _o(leg19).allowSigned(a, _signed(OWNER_PK, OwnerMessages.hash(a)));
        assertFalse(_revoked(address(leg19)));
    }

    /// An Allow is bound to the leg's count of stops when it was signed: a later stop of the same run
    /// (the hub's bridged Stop, the owner's Stop through the kernel, the hatch) voids it; an Allow signed
    /// after the last stop acts.
    function test_allow_voided_by_a_later_stop() public {
        uint64 e = _epoch(address(leg19));
        // signed before the hub's bridged Stop of the same run
        OwnerMessages.Allow memory early = _allowMsg(999, leg19, 1);
        bytes memory earlySig = _signed(OWNER_PK, OwnerMessages.hash(early));
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relayMessages();
        assertTrue(_revoked(address(leg19)));
        assertEq(_epoch(address(leg19)), e, "the same run");
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.StaleStop.selector);
        _o(leg19).allowSigned(early, earlySig);
        // one signed now acts; then the owner's Stop stops again, and an Allow signed before it is void
        leg19.setUnwinding(false);
        OwnerMessages.Allow memory a = _allowMsg(999, leg19, 2);
        _relayAllow(Domains.HYPEREVM, leg19, a, _signed(OWNER_PK, OwnerMessages.hash(a)));
        assertFalse(_revoked(address(leg19)));
        OwnerMessages.Allow memory b = _allowMsg(999, leg19, 3);
        bytes memory bSig = _signed(OWNER_PK, OwnerMessages.hash(b));
        vm.prank(OWNER);
        _ownerStop(address(leg19));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.StaleStop.selector);
        _o(leg19).allowSigned(b, bSig);
        // the hatch: an Allow signed before it is void too
        leg19.setUnwinding(false);
        OwnerMessages.Allow memory c = _allowMsg(999, leg19, 4);
        _relayAllow(Domains.HYPEREVM, leg19, c, _signed(OWNER_PK, OwnerMessages.hash(c)));
        OwnerMessages.Allow memory d = _allowMsg(999, leg19, 5);
        bytes memory dSig = _signed(OWNER_PK, OwnerMessages.hash(d));
        reg.setStopped(G, true);
        vm.prank(STRANGER);
        leg19.stopStopped();
        assertTrue(_revoked(address(leg19)));
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.StaleStop.selector);
        _o(leg19).allowSigned(d, dSig);
        assertTrue(_revoked(address(leg19)), "the later stop holds");
    }

    /// A contract owner's ERC-1271 answer counts on whatever chain it has code: a wallet exists only where
    /// it is deployed.
    function test_erc1271_on_every_chain() public {
        // the owner a contract wallet that accepts every signature
        vm.etch(OWNER, type(MockWallet1271).runtimeCode);
        bytes memory junk = _signed(OTHER_PK, keccak256("anything"));
        WorldLeg[3] memory legs = [leg19, leg3, leg0];
        uint32[3] memory ds = [Domains.HYPEREVM, Domains.ARBITRUM, Domains.ETHEREUM];
        for (uint256 i; i < 3; ++i) {
            on(ds[i]);
            OwnerMessages.Allow memory m = _allowMsg(chainIdOf(ds[i]), legs[i], 1);
            _o(legs[i]).allowSigned(m, junk);
            assertEq(_o(legs[i]).lastOwnerNonce(), 1);
        }
    }
}

/*
 * The legs' owner module on the real legs: the Hyperliquid leg on HyperEVM and the AAVE V3 leg on
 * Arbitrum route it; the owner stops each through its kernel and allows it there.
 */
contract LegOwnerRealLegsTest is HyperCoreWorld {
    function setUp() public virtual override {
        super.setUp();
        reg.setFeeAddress(FEES);
    }

    function _signed(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    /// The owner stops and allows the Hyperliquid leg and the Arbitrum AAVE leg, each on its chain.
    function test_real_legs_route_the_owner_module() public {
        _run(hubH);
        _run(hubA);
        address[2] memory legs = [address(legH), address(legA)];
        uint32[2] memory ds = [Domains.HYPEREVM, Domains.ARBITRUM];
        for (uint256 i; i < 2; ++i) {
            on(ds[i]);
            (uint64 e,,, bool revoked,,,) = legH.control();
            if (i == 1) (e,,, revoked,,,) = legA.control();
            assertGt(e, 0);
            vm.prank(OWNER);
            _ownerStop(legs[i]);
            (,,, revoked,,,) = i == 0 ? legH.control() : legA.control();
            assertTrue(revoked, "stopped");
            (,,,,,, uint64 stops) = i == 0 ? legH.control() : legA.control();
            OwnerMessages.Allow memory a =
                OwnerMessages.Allow(chainIdOf(ds[i]), legs[i], e, stops, 0, 2, vm.getBlockTimestamp() + 1 hours);
            vm.prank(STRANGER);
            LegOwner(legs[i]).allowSigned(a, _signed(OwnerMessages.hash(a)));
            (,,, revoked,,,) = i == 0 ? legH.control() : legA.control();
            assertFalse(revoked, "allowed");
            assertEq(LegOwner(legs[i]).lastOwnerNonce(), 2, "the Stop took no nonce");
        }
    }
}
