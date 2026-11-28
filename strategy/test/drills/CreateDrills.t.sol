// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {DrillWorld} from "../fixtures/DrillWorld.sol";
import {MockWallet} from "../builder/BuilderMocks.sol";
import {Builder} from "../../src/builder/Builder.sol";
import {IBuilder} from "../../src/builder/IBuilder.sol";
import {Hub} from "../../src/Hub.sol";
import {IHubOwner} from "../../src/interfaces/IHub.sol";
import {MemberState} from "../../src/MemberState.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {RegistryReads} from "../../src/lib/RegistryReads.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {Permit, StopBy, StrategyConfig} from "../../src/Types.sol";

/*
 * The drills of a strategy's creation, end to end on the builder: a wallet holding only USDC creates and
 * funds a three-chain strategy in one transaction with a permit, the legs on the other chains made by
 * anyone, announced, the first run reaching them; the permit front-run by a third party; a contract
 * wallet as the owner, its ERC-1271 signature of the creation's run checked by the leg beside the hub;
 * a creation whose run could not start, refused by the hub and the leg beside it.
 */
contract CreateDrillsTest is DrillWorld {
    uint256 internal constant AMOUNT = 10_000e6;

    /// A wallet holding only USDC, no approval ever: one `create` with a permit creates the hub and funds
    /// it; anyone then creates the legs on Arbitrum and HyperEVM; each announces itself to the hub, and
    /// run 1 reaches both, so the key moves money to each at once.
    function test_drill_create_from_fresh_wallet() public {
        StrategyConfig memory c = _listed(K_ARBITRUM);
        on(Domains.ETHEREUM);
        _usdc().mint(OWNER, AMOUNT);
        assertEq(_usdc().allowance(OWNER, address(builder)), 0, "no approval");
        Permit memory p = _permit(AMOUNT);
        Hub hub = _createFrom(K_ARBITRUM, c, AMOUNT, 3, p);
        assertEq(address(hub), _addresses(c, 3)[0]);
        assertEq(_usdc().balanceOf(OWNER), 0);
        assertEq(_usdc().balanceOf(address(hub)), AMOUNT);
        assertEq(_usdc().allowance(OWNER, address(builder)), 0, "the permit's allowance spent");
        assertEq(_usdc().nonces(OWNER), 1, "the permit used");
        (int256 mark, uint256 booked,) = hub.books();
        assertEq(abi.encode(mark, booked), abi.encode(int256(AMOUNT), AMOUNT), "booked as capital");
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(1), uint64(3), true), "run 1 in group 3");
        (address long, address short) = _legs(address(hub));
        assertEq(long.code.length + short.code.length, 0, "the legs wait for their chains");
        assertFalse(hub.ready(0) || hub.ready(1));

        _createRemote(address(hub));
        _relay();
        assertTrue(hub.ready(0) && hub.ready(1), "both legs announced");
        (uint64 run, uint64 group, bool revoked, bool unwinding) = _control(long, Domains.ARBITRUM);
        assertEq(abi.encode(run, group, revoked, unwinding), abi.encode(uint64(1), uint64(3), false, false));
        (run, group, revoked, unwinding) = _control(short, Domains.HYPEREVM);
        assertEq(abi.encode(run, group, revoked, unwinding), abi.encode(uint64(1), uint64(3), false, false));
        assertEq(_k(long).owner(), OWNER);

        _open(address(hub), 4_000e6, 4_000e6);
        assertEq(_usdc().balanceOf(address(hub)), 2_000e6);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(long), 4_000e6, "the long holds its money");
        assertEq(core.withdrawableOf(short), 4_000e6, "the short's margin on HyperCore");
    }

    /// A third party submits the owner's permit first: the builder's own try fails, ignored, and the
    /// creation goes through on the allowance the permit set.
    function test_drill_permit_frontrun() public {
        StrategyConfig memory c = _listed(K_ARBITRUM);
        on(Domains.ETHEREUM);
        _usdc().mint(OWNER, AMOUNT);
        Permit memory p = _permit(AMOUNT);
        vm.prank(STRANGER);
        _usdc().permit(OWNER, address(builder), AMOUNT, p.deadline, p.v, p.r, p.s);
        assertEq(_usdc().allowance(OWNER, address(builder)), AMOUNT);
        Hub hub = _createFrom(K_ARBITRUM, c, AMOUNT, 3, p);
        assertEq(_usdc().balanceOf(address(hub)), AMOUNT);
        assertEq(_usdc().allowance(OWNER, address(builder)), 0);
        (uint64 e,, bool active) = hub.runState();
        assertTrue(e == 1 && active);
        _createRemote(address(hub));
        _relay();
        assertTrue(hub.ready(0) && hub.ready(1));
        // the same permit again, with nothing left of it: a creation without allowance reverts cleanly
        StrategyConfig memory c2 = _listed(K_ARBITRUM);
        _usdc().mint(OWNER, AMOUNT);
        OwnerMessages.Run memory r = _createRun(c2, OWNER, 3);
        bytes memory sig = _createSig(c2, r, OWNER_PK);
        vm.prank(OWNER);
        vm.expectRevert();
        builder.create(c2, AMOUNT, r, p, sig);
    }

    /// A creation whose first run could not start: an amount of 0, a group without an execution key, a
    /// group the registry stopped. The hub and the leg beside it refuse each as they take the run (the
    /// all-Ethereum kind's leg first, the hub alone where every leg is on another chain), and the whole
    /// creation reverts: nothing is made.
    function test_drill_create_refuses_a_run_that_cannot_start() public {
        uint8[2] memory kinds = [K_HOME, K_ARBITRUM];
        for (uint256 i; i < 2; ++i) {
            StrategyConfig memory c = _listed(kinds[i]);
            on(Domains.ETHEREUM);
            _usdc().mint(OWNER, AMOUNT);
            vm.prank(OWNER);
            _usdc().approve(address(builder), AMOUNT);
            _refusedCreate(c, 0, MemberState.ZeroAmount.selector);
            reg.setKey(3, address(0));
            _refusedCreate(c, AMOUNT, RegistryReads.NoKey.selector);
            reg.setKey(3, GROUP_KEY(3));
            reg.setStopped(3, true);
            _refusedCreate(c, AMOUNT, RegistryReads.GroupStopped.selector);
            reg.setStopped(3, false);
            assertEq(builder.memberAddress(OWNER, keccak256(abi.encode(c)), 0).code.length, 0, "nothing made");
            assertEq(_usdc().balanceOf(OWNER), AMOUNT * (i + 1), "nothing paid");
        }
    }

    function _refusedCreate(StrategyConfig memory c, uint256 amount, bytes4 err) internal {
        OwnerMessages.Run memory r = _createRun(c, OWNER, 3);
        bytes memory sig = _createSig(c, r, OWNER_PK);
        vm.prank(OWNER);
        vm.expectRevert(err);
        builder.create(c, amount, r, Permit(0, 0, 0, 0), sig);
    }

    /// A contract wallet owns a strategy of the all-Ethereum kind: it creates and funds it, adds money
    /// and may stop it, every call its own; the kind with legs on other chains is refused to it, whatever
    /// signature it brings (its ERC-1271 answer accepts everything, and counts for nothing there).
    function test_drill_safe_owner() public {
        MockWallet wallet = new MockWallet();
        StrategyConfig memory c = _listed(K_HOME);
        on(Domains.ETHEREUM);
        _usdc().mint(address(wallet), 1_500e6);
        wallet.exec(address(_usdc()), abi.encodeCall(_usdc().approve, (address(builder), 1_000e6)));
        Permit memory none;
        OwnerMessages.Run memory r = _createRun(c, address(wallet), 3);
        bytes memory ret =
            wallet.exec(address(builder), abi.encodeCall(Builder.create, (c, 1_000e6, r, none, bytes(""))));
        Hub hub = Hub(abi.decode(ret, (address)));
        assertEq(address(hub), builder.memberAddress(address(wallet), keccak256(abi.encode(c)), 0));
        (address long,) = _legs(address(hub));
        assertEq(_k(address(hub)).owner(), address(wallet));
        assertEq(_k(long).owner(), address(wallet));
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(1), uint64(3), true));
        (uint64 run, uint64 group,,) = _control(long, Domains.ETHEREUM);
        assertEq(abi.encode(run, group), abi.encode(uint64(1), uint64(3)), "the long records run 1");

        // money added from the wallet; never from the key that made it in the world
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotOwner.selector);
        IHubOwner(address(hub)).addCapital(1, 3);
        wallet.exec(address(_usdc()), abi.encodeCall(_usdc().approve, (address(hub), 500e6)));
        wallet.exec(address(hub), abi.encodeCall(IHubOwner.addCapital, (500e6, 3)));
        (, uint256 booked,) = hub.books();
        assertEq(booked, 1_500e6);
        assertEq(_usdc().balanceOf(address(wallet)), 0);

        // the remote kind: refused at Create, unsigned or signed by the wallet's ERC-1271
        StrategyConfig memory c0 = _listed(K_ARBITRUM);
        on(Domains.ETHEREUM);
        _usdc().mint(address(wallet), 1_000e6);
        wallet.exec(address(_usdc()), abi.encodeCall(_usdc().approve, (address(builder), 1_000e6)));
        r = _createRun(c0, address(wallet), 3);
        bytes[2] memory sigs = [bytes(""), _createSig(c0, r, OWNER_PK)];
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(IBuilder.BadSignature.selector);
            wallet.exec(address(builder), abi.encodeCall(Builder.create, (c0, 1_000e6, r, none, sigs[i])));
        }
        assertEq(builder.memberAddress(address(wallet), keccak256(abi.encode(c0)), 0).code.length, 0);

        // the wallet's own Stop stops its run
        vm.expectEmit(address(hub));
        emit HubUnwind.HubStopped(1, StopBy.OWNER);
        wallet.exec(address(hub), abi.encodeCall(_k(address(hub)).ownerStop, ()));
        assertTrue(_revoked(address(hub)) && _unwinding(address(hub)));
    }
}
