// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, WorldLeg} from "./fixtures/HubWorld.sol";
import {Kernel2} from "./kernel/mocks/NextKernels.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberTypes} from "../src/Types.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {KernelLine} from "../src/lib/KernelLine.sol";

/*
 * A strategy half switched: its Hyperliquid leg on kernel 2, the hub and the other legs on kernel 1. The
 * owner's Stop, the ownership transfer and the signed upgrade act across both kernels, and the switched
 * leg's escape hatch still stops the strategy.
 */
contract KernelSwitchMembersTest is HubWorld {
    uint256 internal constant NEW_PK = 0x4E57;

    Kernel2 internal k2;

    function setUp() public virtual override {
        super.setUp();
        on(Domains.HYPEREVM);
        k2 = new Kernel2();
        bytes32 id = _list(registryOf[Domains.HYPEREVM], 2, KernelLine.LINE, abi.encode(uint32(2), address(k2), address(k2).codehash));
        vm.prank(OWNER);
        _k(address(leg19)).switchKernel(id);
        assertEq(_k(address(leg19)).kernelNumber(), 2);
        on(Domains.ETHEREUM);
        assertEq(_k(address(hub)).kernelNumber(), 1);
    }

    function _k(address m) internal pure returns (Kernel) {
        return Kernel(payable(m));
    }

    function _sig(uint256 pk, bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    function _stops(address m) internal view returns (uint64 stops) {
        (,,,,,, stops) = MemberBase(m).control();
    }

    /// One signed Stop naming the hub (kernel 1) and the switched leg (kernel 2), relayed to each.
    function test_owner_stop_across_kernels() public {
        _fund(10e6, 3);
        _relayMessages();
        on(Domains.HYPEREVM);
        (uint64 e19,,,,,, uint64 s19) = MemberBase(address(leg19)).control();
        on(Domains.ETHEREUM);
        (uint64 eh,,,,,, uint64 sh) = MemberBase(address(hub)).control();
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](2);
        s.items[0] = KernelMessages.StopItem(chainIdOf(Domains.ETHEREUM), address(hub), eh, sh, 0);
        s.items[1] = KernelMessages.StopItem(chainIdOf(Domains.HYPEREVM), address(leg19), e19, s19, 0);
        s.deadline = vm.getBlockTimestamp() + 1 hours;
        bytes memory sig = _sig(OWNER_PK, KernelMessages.hash(s));
        vm.prank(STRANGER);
        _k(address(hub)).ownerStopSigned(s, sig);
        assertEq(_stops(address(hub)), sh + 1);
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        _k(address(leg19)).ownerStopSigned(s, sig);
        assertEq(_stops(address(leg19)), s19 + 1);
        on(Domains.ETHEREUM);
    }

    /// One Transfer signed for the whole strategy, taken by every member on either kernel.
    function test_transfer_across_kernels() public {
        address next = vm.addr(NEW_PK);
        address[4] memory ms = [address(hub), address(leg3), address(leg19), address(leg0)];
        uint32[4] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM, Domains.ETHEREUM];
        KernelMessages.Transfer memory t;
        t.members = new KernelMessages.TransferMember[](4);
        for (uint256 i; i < 4; ++i) {
            t.members[i] = KernelMessages.TransferMember(chainIdOf(ds[i]), ms[i], 0);
        }
        t.newOwner = next;
        t.deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 h = KernelMessages.hash(t);
        (bytes memory a, bytes memory c) = (_sig(OWNER_PK, h), _sig(NEW_PK, h));
        for (uint256 i; i < 4; ++i) {
            on(ds[i]);
            vm.prank(STRANGER);
            _k(ms[i]).transferOwner(t, a, c);
            assertEq(_k(ms[i]).owner(), next);
            assertEq(_k(ms[i]).generation(), 1);
        }
        on(Domains.HYPEREVM);
        assertEq(_k(address(leg19)).kernelNumber(), 2, "the switched leg keeps its kernel");
        on(Domains.ETHEREUM);
    }

    /// One signed Upgrade moving the switched leg and a leg on kernel 1 to their release 2.
    function test_signed_upgrade_across_kernels() public {
        on(Domains.HYPEREVM);
        WorldLeg next19 = new WorldLeg(USDC_HYPEREVM, MemberTypes.HYPERCORE);
        bytes32 r19 = _listRelease(config, 2, Domains.HYPEREVM, 2, address(next19));
        uint64 n19 = _k(address(leg19)).nonce();
        assertEq(n19, 1, "the switch consumed a nonce");
        on(Domains.ETHEREUM);
        WorldLeg next0 = new WorldLeg(USDC_ETHEREUM, MemberTypes.AAVE_V3_ETHEREUM);
        bytes32 r0 = _listRelease(config, 3, Domains.ETHEREUM, 2, address(next0));
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](2);
        u.items[0] = KernelMessages.UpgradeItem(chainIdOf(Domains.HYPEREVM), address(leg19), 1, r19, 0, n19);
        u.items[1] = KernelMessages.UpgradeItem(chainIdOf(Domains.ETHEREUM), address(leg0), 1, r0, 0, 0);
        u.deadline = vm.getBlockTimestamp() + 1 hours;
        bytes memory sig = _sig(OWNER_PK, KernelMessages.hash(u));
        vm.prank(STRANGER);
        _k(address(leg0)).upgradeSigned(u, sig);
        assertEq(_k(address(leg0)).logic(), address(next0));
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        _k(address(leg19)).upgradeSigned(u, sig);
        assertEq(_k(address(leg19)).logic(), address(next19));
        assertEq(_k(address(leg19)).number(), 2);
        on(Domains.ETHEREUM);
    }

    /// The switched leg's escape hatch: a stopped group stops the leg, which stops the hub.
    function test_escape_hatch_on_the_switched_leg() public {
        _fund(10e6, 3);
        _relayMessages();
        reg.setStopped(3, true);
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        leg19.stopStopped();
        on(Domains.ETHEREUM);
        assertTrue(_unwinding(address(leg19)));
        _relayMessages();
        assertTrue(_revoked(address(hub)));
        assertTrue(_unwinding(address(hub)));
    }
}
