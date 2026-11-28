// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, WorldLeg} from "./fixtures/HubWorld.sol";
import {Hub} from "../src/Hub.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {MemberTypes, Permit, StrategyConfig} from "../src/Types.sol";

/*
 * The hub's owner seam: the creation funds the hub (exactly its amount booked as capital, the first run
 * started in the creation's group, each leg recording the owner's signed run), the owner's wallet adds
 * money under the group rule, and the owner asks to withdraw.
 */
contract HubOwnerSeamTest is HubWorld {
    /// The hub's fee namespace word holding the owner's request to withdraw.
    uint256 internal constant WITHDRAW_WORD = 8;

    /// The world's kind on a new salt, listed; its members' addresses in the kind's order.
    function _listed(bytes32 salt) internal returns (StrategyConfig memory c, address[] memory members) {
        c = _list(_parts(), profile(ETH_MAX_AGE), salt, RELEASE);
        members = _addresses(c, 4);
    }

    /// A hub and one leg on Ethereum, listed; their addresses.
    function _listedPair(bytes32 salt) internal returns (StrategyConfig memory c, Hub h, WorldLeg l) {
        Part[] memory parts = new Part[](2);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), hubParams());
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl0), "");
        c = _list(parts, profile(ETH_MAX_AGE), salt, RELEASE);
        address[] memory members = _addresses(c, 2);
        (h, l) = (Hub(members[0]), WorldLeg(members[1]));
    }

    function _booksOf(Hub h) internal view returns (int256 mark, uint256 booked) {
        (mark, booked,) = h.books();
    }

    // ── the creation funds the hub ───────────────────────────────────────────────────────────────────

    /// The creation books exactly its amount as capital (no fee) and starts run 1 in its group, telling
    /// no leg: the builder relays the owner's signed creation run to the leg beside the hub, and each leg
    /// on another chain records the same run and signature relayed to it.
    function test_create_books_amount_and_starts_run() public {
        (StrategyConfig memory c, address[] memory members) = _listed("funded");
        _createOn(Domains.ARBITRUM, c);
        _createOn(Domains.HYPEREVM, c);
        on(Domains.ETHEREUM);
        usdc().mint(OWNER, 1_000e6);
        vm.prank(OWNER);
        usdc().approve(address(builder), 1_000e6);
        OwnerMessages.Run memory r = _createRun(c, OWNER, 3);
        bytes memory sig = _createSig(c, r, OWNER_PK);
        vm.expectEmit(members[0]);
        emit HubState.RunStarted(1, 3);
        vm.expectEmit(members[0]);
        emit HubState.CapitalAdded(1_000e6, 3, 1);
        vm.prank(OWNER);
        Hub h = Hub(builder.create(c, 1_000e6, r, Permit(0, 0, 0, 0), sig));
        assertEq(address(h), members[0]);
        (int256 mark, uint256 booked) = _booksOf(h);
        assertEq(mark, 1_000e6, "the mark: the capital");
        assertEq(booked, 1_000e6);
        assertEq(usdc().balanceOf(address(h)), 1_000e6);
        assertEq(usdc().balanceOf(OWNER), 0);
        (uint64 e, uint64 g, bool active) = h.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(1), uint64(3), true));
        assertEq(abi.encode(_epoch(members[3]), _group(members[3])), abi.encode(uint64(1), uint64(3)), "the leg beside");
        assertEq(_epoch(members[1]), 0, "a leg on another chain waits for its relay");
        _recordCreateRunAt(members[1], Domains.ARBITRUM, r, keccak256(abi.encode(c)), sig);
        _recordCreateRunAt(members[2], Domains.HYPEREVM, r, keccak256(abi.encode(c)), sig);
        assertEq(abi.encode(_epoch(members[1]), _group(members[1])), abi.encode(uint64(1), uint64(3)));
        assertEq(abi.encode(_epoch(members[2]), _group(members[2])), abi.encode(uint64(1), uint64(3)));
        // the run's key acts at once
        vm.prank(GROUP_KEY(3));
        h.send(2, 100e6, false, 0);
        assertEq(usdc().balanceOf(members[3]), 100e6);
    }

    /// USDC sent to the hub's address before its creation: only the creation's amount is booked, and
    /// the stray balance is the owner's capital at the next sync (`CapitalIn`), never profit.
    function test_create_with_stray_usdc() public {
        (StrategyConfig memory c, Hub h, WorldLeg l) = _listedPair("stray");
        on(Domains.ETHEREUM);
        usdc().mint(address(h), 5e6);
        _createHomeWith(c, 1_000e6, 3);
        (int256 mark, uint256 booked) = _booksOf(h);
        assertEq(booked, 1_000e6, "the amount only");
        assertEq(mark, 1_000e6);
        assertEq(usdc().balanceOf(address(h)), 1_005e6);
        // the next sync takes the 5 in as the owner's capital: the mark rises with it
        l.setStatus(true, false, 0);
        vm.expectEmit(address(h));
        emit HubState.CapitalIn(5e6);
        vm.prank(GROUP_KEY(3));
        h.send(0, 1_005e6, false, 0);
        (mark, booked) = _booksOf(h);
        assertEq(mark, 1_005e6, "capital, so no profit above the mark");
        assertEq(booked, 0);
        assertEq(int256(usdc().balanceOf(address(l))), mark, "the value is the mark");
    }

    // ── adding money ─────────────────────────────────────────────────────────────────────────────────

    /// The owner's wallet adds money; anyone else is refused, the builder that created the hub too.
    function test_add_capital_owner_wallet() public {
        address[3] memory others = [STRANGER, GROUP_KEY(3), address(builder)];
        for (uint256 i; i < others.length; ++i) {
            usdc().mint(others[i], 1e6);
            vm.prank(others[i]);
            usdc().approve(address(hub), 1e6);
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotOwner.selector);
            IHubOwner(address(hub)).addCapital(1e6, 3);
        }
        assertEq(_mark(), 0);
        _fund(100e6, 3);
        assertEq(_mark(), 100e6);
        assertEq(_booked(), 100e6);
        assertEq(usdc().balanceOf(address(hub)), 100e6);
    }

    /// While a run holds money another group is refused and the same one keeps the run; once settled,
    /// a new group starts the next run.
    function test_add_capital_group_rule() public {
        (StrategyConfig memory c, Hub h, WorldLeg l) = _listedPair("groups");
        _createHomeWith(c, 10e6, 3);
        usdc().mint(OWNER, 2e6);
        vm.startPrank(OWNER);
        usdc().approve(address(h), 2e6);
        vm.expectRevert(HubState.WrongGroup.selector);
        IHubOwner(address(h)).addCapital(1e6, 4);
        IHubOwner(address(h)).addCapital(1e6, 3);
        vm.stopPrank();
        (uint64 e, uint64 g, bool active) = h.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(1), uint64(3), true), "the same run");
        // the money gone to the settled leg: the strategy is empty
        l.setStatus(true, false, 0);
        vm.prank(GROUP_KEY(3));
        h.send(0, 11e6, false, 0);
        assertTrue(h.settled());
        vm.expectEmit(address(h));
        emit HubState.RunEnded(1);
        vm.expectEmit(address(h));
        emit HubState.RunStarted(2, 5);
        vm.prank(OWNER);
        IHubOwner(address(h)).addCapital(1e6, 5);
        (e, g, active) = h.runState();
        assertEq(abi.encode(e, g, active), abi.encode(uint64(2), uint64(5), true));
        assertEq(_epoch(address(l)), 1, "the leg on its run until the owner's run reaches it");
        _relayRun(address(h));
        assertEq(abi.encode(_epoch(address(l)), _group(address(l))), abi.encode(uint64(2), uint64(5)));
    }

    // ── asking to withdraw ───────────────────────────────────────────────────────────────────────────

    /// The owner's request is stored and announced; a new one replaces it; everything is the maximum;
    /// anyone else is refused.
    function test_request_withdraw() public {
        _fund(100e6, 3);
        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(40e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(40e6);
        assertEq(uint256(_feeWord(WITHDRAW_WORD)), 40e6);
        vm.expectEmit(address(hub));
        emit HubState.WithdrawRequested(type(uint256).max);
        vm.prank(OWNER);
        IHubOwner(address(hub)).requestWithdraw(type(uint256).max);
        assertEq(uint256(_feeWord(WITHDRAW_WORD)), type(uint256).max, "everything");
        address[2] memory others = [STRANGER, GROUP_KEY(3)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotOwner.selector);
            IHubOwner(address(hub)).requestWithdraw(1);
        }
        assertEq(uint256(_feeWord(WITHDRAW_WORD)), type(uint256).max);
        // a request moves no money
        assertEq(usdc().balanceOf(address(hub)), 100e6);
        assertEq(_mark(), 100e6);
    }
}
