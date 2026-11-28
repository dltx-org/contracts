// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld, WorldLeg} from "./fixtures/HubWorld.sol";
import {Hub} from "../src/Hub.sol";
import {IHubFee, IHubOwner} from "../src/interfaces/IHub.sol";
import {MemberState} from "../src/MemberState.sol";
import {MAX_MEMBERS, MemberTypes, StrategyConfig} from "../src/Types.sol";

/*
 * A hub's shapes on its own chain: any number of legs beside the hub, within the one limit of five
 * members (the hub and up to 4 legs). Each such strategy is created, funded, its run recorded at every
 * leg by the owner's signed run, and each leg paid by the key and settled back; a kind of six members is
 * refused at its creation.
 */
contract HubLocalLegsTest is HubWorld {
    /// The hub and `legs` legs, every one on Ethereum.
    function _localKind(uint256 legs) internal view returns (Part[] memory parts) {
        parts = new Part[](legs + 1);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), hubParams());
        for (uint256 i = 1; i <= legs; ++i) {
            parts[i] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl0), "");
        }
    }

    /// A strategy of `legs` legs beside its hub: created, every leg settled, then run 2 funded in group 3,
    /// recorded at every leg, and 1 USDC sent by the key to each leg on the hub's chain.
    function _createdAndRun(uint256 legs) internal returns (Hub h, address[] memory m) {
        Part[] memory parts = _localKind(legs);
        StrategyConfig memory c = _list(parts, profile(ETH_MAX_AGE), bytes32(legs), RELEASE);
        m = _create(parts, c);
        h = Hub(m[0]);
        for (uint256 i = 1; i <= legs; ++i) {
            WorldLeg(m[i]).setStatus(true, false, 0);
        }
        h.endRun();
        usdc().mint(OWNER, 10e6);
        vm.prank(OWNER);
        usdc().approve(address(h), 10e6);
        vm.prank(OWNER);
        IHubOwner(address(h)).addCapital(10e6, 3);
        _relayRun(address(h));
        assertEq(h.members().length, legs + 1, "every member");
        for (uint8 k; k < legs; ++k) {
            (uint64 e,,,,,,) = WorldLeg(m[k + 1]).control();
            assertEq(e, 2, "the run recorded at the leg");
            vm.prank(GROUP_KEY(3));
            h.send(k, 1e6, false, 0);
            assertEq(usdc().balanceOf(m[k + 1]), 1e6, "the leg beside the hub paid");
        }
    }

    function test_two_legs_beside_the_hub() public {
        _createdAndRun(2);
    }

    function test_three_legs_beside_the_hub() public {
        _createdAndRun(3);
    }

    /// Four legs beside the hub, the most: each sends its money back, the key pays the owner, and the
    /// strategy settles.
    function test_four_legs_beside_the_hub() public {
        (Hub h, address[] memory m) = _createdAndRun(4);
        assertFalse(h.settled(), "money at the legs");
        for (uint256 i = 1; i <= 4; ++i) {
            vm.prank(GROUP_KEY(3));
            WorldLeg(m[i]).send(0, 1e6, false, 0);
        }
        vm.prank(GROUP_KEY(3));
        IHubFee(address(h)).payout(10e6);
        assertTrue(h.settled(), "every pair of counts agrees, the owner paid");
    }

    /// A kind of the hub and five legs is refused at its creation by the first member this release
    /// initialises (`BadLinks`): the builder sets no limit, the logics keep theirs.
    function test_six_members_refused() public {
        Part[] memory parts = _localKind(MAX_MEMBERS);
        StrategyConfig memory c = _list(parts, profile(ETH_MAX_AGE), "six", RELEASE);
        vm.expectRevert(MemberState.BadLinks.selector);
        this.createHome(c);
    }

    function createHome(StrategyConfig memory c) external returns (address) {
        return _createHome(c);
    }
}
