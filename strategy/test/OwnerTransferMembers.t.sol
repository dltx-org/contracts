// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {DrillWorld} from "./fixtures/DrillWorld.sol";
import {HubWorld, IHubOwner} from "./fixtures/HubWorld.sol";
import {MockWallet1271} from "./kernel/mocks/MockLogics.sol";
import {Hub} from "../src/Hub.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerStore} from "../src/OwnerStore.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";

/*
 * The transfer of a real strategy's ownership (the hub on Ethereum, leg3 on Arbitrum, leg19 on HyperEVM,
 * leg0 beside the hub): one `Transfer` naming the hub and every member, signed by the owner and the new
 * wallet, relayed at each member on its chain. Each member switches on its own, one generation higher;
 * the hub drops the withdraw request; every message signed at an earlier generation is refused there,
 * a transfer back included; the owner nonce goes on.
 */
contract OwnerTransferMembersTest is HubWorld {
    uint256 internal constant NEW_PK = 0x4E57;
    address internal NEW;

    function setUp() public virtual override {
        super.setUp();
        NEW = vm.addr(NEW_PK);
    }

    function _k(address m) internal pure returns (Kernel) {
        return Kernel(payable(m));
    }

    function _members() internal view returns (address[4] memory ms, uint32[4] memory ds) {
        ms = [address(hub), address(leg3), address(leg19), address(leg0)];
        ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM, Domains.ETHEREUM];
    }

    /// The whole strategy to `to`, each member at its owner generation now.
    function _transfer(address to) internal view returns (KernelMessages.Transfer memory t) {
        (address[4] memory ms, uint32[4] memory ds) = _members();
        t.members = new KernelMessages.TransferMember[](4);
        for (uint256 i; i < 4; ++i) {
            t.members[i] = KernelMessages.TransferMember(chainIdOf(ds[i]), ms[i], _k(ms[i]).generation());
        }
        t.newOwner = to;
        t.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    function _sig(uint256 pk, bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    /// `t` signed by `fromPk` and `toPk`, relayed by a stranger at member `i` on its chain; `err` its
    /// expected refusal, or none. The world returns to Ethereum.
    function _relayAt(uint256 i, KernelMessages.Transfer memory t, uint256 fromPk, uint256 toPk, bytes4 err) internal {
        (address[4] memory ms, uint32[4] memory ds) = _members();
        bytes32 h = KernelMessages.hash(t);
        on(ds[i]);
        if (err != bytes4(0)) vm.expectRevert(err);
        vm.prank(STRANGER);
        _k(ms[i]).transferOwner(t, _sig(fromPk, h), _sig(toPk, h));
        on(Domains.ETHEREUM);
    }

    function _withdrawMsg(uint64 g, uint64 nonce) internal view returns (OwnerMessages.RequestWithdraw memory) {
        return OwnerMessages.RequestWithdraw(1, address(hub), 5e6, g, nonce, vm.getBlockTimestamp() + 1 hours);
    }

    function test_whole_transfer_at_every_member() public {
        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(5e6);
        uint64 nonce = IHubOwner(address(hub)).lastOwnerNonce();
        KernelMessages.Transfer memory t = _transfer(NEW);
        bytes32 h = KernelMessages.hash(t);
        (bytes memory a, bytes memory c) = (_sig(OWNER_PK, h), _sig(NEW_PK, h));
        vm.expectEmit(address(hub));
        emit Kernel.OwnerTransferred(OWNER, NEW, 1);
        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(0);
        vm.prank(STRANGER);
        _k(address(hub)).transferOwner(t, a, c);
        for (uint256 i = 1; i < 4; ++i) {
            _relayAt(i, t, OWNER_PK, NEW_PK, bytes4(0));
        }
        (address[4] memory ms,) = _members();
        for (uint256 i; i < 4; ++i) {
            assertEq(_k(ms[i]).owner(), NEW, "the new owner");
            assertEq(_k(ms[i]).generation(), 1);
        }
        assertEq(IHubOwner(address(hub)).lastOwnerNonce(), nonce, "the owner nonce goes on");
        // the new owner's call acts, the previous owner's does not
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotOwner.selector);
        IHubOwner(address(hub)).requestWithdraw(1);
        vm.prank(NEW);
        IHubOwner(address(hub)).requestWithdraw(1);
        // the new owner's message at its generation, past the nonce used before the transfer, acts
        OwnerMessages.RequestWithdraw memory m = _withdrawMsg(1, nonce + 2);
        vm.prank(STRANGER);
        IHubOwner(address(hub)).requestWithdrawSigned(m, _sig(NEW_PK, OwnerMessages.hash(m)));
    }

    /// The transfer reaches the hub and the leg beside it only: those obey the new owner, the remote legs
    /// still the previous one, each at its own generation. The rest switch once it reaches them; a new
    /// transfer signed at the first generation is refused where the members already switched.
    function test_partial_completion() public {
        KernelMessages.Transfer memory t = _transfer(NEW);
        _relayAt(0, t, OWNER_PK, NEW_PK, bytes4(0));
        _relayAt(3, t, OWNER_PK, NEW_PK, bytes4(0));
        assertEq(_k(address(hub)).owner(), NEW);
        on(Domains.ARBITRUM);
        assertEq(_k(address(leg3)).owner(), OWNER, "not reached yet");
        assertEq(_k(address(leg3)).generation(), 0);
        // the previous owner's message: still good at leg3, stale at the hub
        _ownerAllow(address(leg3), Domains.ARBITRUM);
        on(Domains.ETHEREUM);
        OwnerMessages.RequestWithdraw memory old = _withdrawMsg(0, 1);
        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleGeneration.selector);
        IHubOwner(address(hub)).requestWithdrawSigned(old, _sig(OWNER_PK, OwnerMessages.hash(old)));
        // a fresh transfer to a third wallet, signed at the first generation everywhere
        KernelMessages.Transfer memory again = _transfer(address(0x7E1));
        for (uint256 i; i < 4; ++i) {
            again.members[i].generation = 0;
        }
        _relayAt(0, again, OWNER_PK, NEW_PK, Kernel.StaleGeneration.selector);
        // the first transfer reaches the others
        _relayAt(1, t, OWNER_PK, NEW_PK, bytes4(0));
        _relayAt(2, t, OWNER_PK, NEW_PK, bytes4(0));
        on(Domains.HYPEREVM);
        assertEq(_k(address(leg19)).owner(), NEW);
        on(Domains.ARBITRUM);
        assertEq(_k(address(leg3)).owner(), NEW);
        on(Domains.ETHEREUM);
    }

    /// A → B → A: the hub back at its first owner two generations on; the messages that owner signed
    /// before (a withdraw request, a Stop) and the first transfer are all refused.
    function test_transfer_back_revives_nothing() public {
        OwnerMessages.RequestWithdraw memory old = _withdrawMsg(0, 1);
        bytes memory oldSig = _sig(OWNER_PK, OwnerMessages.hash(old));
        _fund(10e6, 3);
        _relayMessages();
        KernelMessages.Stop memory st = _stopFor(address(hub), Domains.ETHEREUM);
        bytes memory stSig = _stopSig(st, OWNER_PK);

        KernelMessages.Transfer memory first = _transfer(NEW);
        _relayAt(0, first, OWNER_PK, NEW_PK, bytes4(0));
        _relayAt(0, _transfer(OWNER), NEW_PK, OWNER_PK, bytes4(0));
        assertEq(_k(address(hub)).owner(), OWNER);
        assertEq(_k(address(hub)).generation(), 2);

        vm.prank(STRANGER);
        vm.expectRevert(OwnerStore.StaleGeneration.selector);
        IHubOwner(address(hub)).requestWithdrawSigned(old, oldSig);
        vm.prank(STRANGER);
        vm.expectRevert(Kernel.StaleGeneration.selector);
        _k(address(hub)).ownerStopSigned(st, stSig);
        _relayAt(0, first, OWNER_PK, NEW_PK, Kernel.StaleGeneration.selector);
        assertEq(_k(address(hub)).owner(), OWNER);
        assertFalse(_revoked(address(hub)));
    }

    /// The message names exactly the strategy's members: a member left out is refused at each member.
    function test_not_whole_refused() public {
        KernelMessages.Transfer memory t = _transfer(NEW);
        KernelMessages.TransferMember[] memory three = new KernelMessages.TransferMember[](3);
        (three[0], three[1], three[2]) = (t.members[0], t.members[1], t.members[2]);
        t.members = three;
        _relayAt(0, t, OWNER_PK, NEW_PK, Kernel.NotWhole.selector);
        _relayAt(1, t, OWNER_PK, NEW_PK, Kernel.NotWhole.selector);
        assertEq(_k(address(hub)).owner(), OWNER);
    }

    /// The strategy lives on three chains: a contract wallet can sign there only where it is deployed, so
    /// it is refused as the new owner.
    function test_contract_wallet_refused_for_a_strategy_on_several_chains() public {
        MockWallet1271 wallet = new MockWallet1271();
        KernelMessages.Transfer memory t = _transfer(address(wallet));
        bytes memory ownerSig = _sig(OWNER_PK, KernelMessages.hash(t));
        vm.expectRevert(Kernel.NotNewOwner.selector);
        _k(address(hub)).transferOwner(t, ownerSig, hex"01");
        assertEq(_k(address(hub)).owner(), OWNER);
    }
}

/*
 * A strategy on one chain (the hub and an AAVE long beside it on Ethereum) may be transferred to a
 * contract wallet, which signs by ERC-1271 there.
 */
contract OwnerTransferOneChainTest is DrillWorld {
    function test_contract_wallet_takes_a_strategy_on_one_chain() public {
        Hub hub = _create(K_HOME, 1_000e6, 3);
        (address long,) = _legs(address(hub));
        MockWallet1271 wallet = new MockWallet1271();
        KernelMessages.Transfer memory t;
        t.members = new KernelMessages.TransferMember[](2);
        t.members[0] = KernelMessages.TransferMember(1, address(hub), 0);
        t.members[1] = KernelMessages.TransferMember(1, long, 0);
        t.newOwner = address(wallet);
        t.deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(KernelMessages.hash(t)));
        address[2] memory ms = [address(hub), long];
        for (uint256 i; i < 2; ++i) {
            vm.prank(STRANGER);
            _k(ms[i]).transferOwner(t, abi.encodePacked(r, s, v), hex"01");
            assertEq(_k(ms[i]).owner(), address(wallet));
        }
        // the wallet is the owner: its own Stop acts
        vm.prank(address(wallet));
        _k(address(hub)).ownerStop();
        assertTrue(_revoked(address(hub)));
    }
}
