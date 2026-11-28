// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {HubWorld} from "./fixtures/HubWorld.sol";
import {Hub} from "../src/Hub.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubFee, IHubUnwind} from "../src/interfaces/IHub.sol";
import {Assets, HubParams, MemberInit, MemberTypes, PricePin, Profile, Section, StrategyConfig} from "../src/Types.sol";

/*
 * The hub's creation by the builder: its shape (1 to 4 legs, any number on its own chain), its
 * parameters within their bounds, the profile's pins and sections as the hub reads them, and its modules
 * refusing to run outside an initialised hub.
 */
contract HubCreationTest is HubWorld {
    /// A one-leg hub lists two members, none zero.
    function test_aOneLegHubListsTwoMembers() public {
        address[] memory made = make(_onEthereum(hubParams()), profile(ETH_MAX_AGE), "small");
        Hub small = Hub(made[0]);
        address[] memory all = small.members();
        assertEq(all.length, 2);
        assertEq(all[0], address(small));
        assertEq(all[1], made[1]);
    }

    /// The hub's parameters are four words; a fifth (what the management fee was) is refused.
    function test_aCreationNamingAManagementFeeIsRefused() public {
        bytes memory five = abi.encode(uint16(10), uint16(50), uint16(5_000), uint16(100), false);
        StrategyConfig memory c = _list(_onEthereum(five), profile(ETH_MAX_AGE), "mgmt", RELEASE);
        vm.expectRevert(HubState.BadParams.selector);
        this.createHome(c);
    }

    /// `HubParams` within the hub's bounds create a hub; anything else reverts the creation.
    function test_validateParamsWithinTheBounds() public {
        this.createHome(_list(_onEthereum(abi.encode(HubParams(50, 500, 5_000, true))), profile(ETH_MAX_AGE), "max", RELEASE));
        HubParams[4] memory bad = [
            HubParams(51, 50, 0, false),
            HubParams(10, 0, 0, false),
            HubParams(10, 501, 0, false),
            HubParams(10, 50, 5_001, false)
        ];
        for (uint256 i; i < bad.length; ++i) {
            StrategyConfig memory c = _list(_onEthereum(abi.encode(bad[i])), profile(ETH_MAX_AGE), bytes32(i), RELEASE);
            vm.expectRevert(HubState.BadParams.selector);
            this.createHome(c);
        }
        StrategyConfig memory longer =
            _list(_onEthereum(abi.encodePacked(hubParams(), bytes32(0))), profile(ETH_MAX_AGE), "longer", RELEASE);
        vm.expectRevert(HubState.BadParams.selector);
        this.createHome(longer);
        // the parameters as stored, the profile by the fee module
        assertEq(_feeWord(4), PROFILE);
        uint256 w0 = uint256(_feeWord(0));
        assertEq(uint16(w0), 10, "fastFeeCapBp");
        assertEq(uint16(w0 >> 16), 50, "feeBudgetBp");
        assertEq(uint16(w0 >> 32), 2_000, "feeRateBp");
        assertEq(uint64(w0 >> 48), block.timestamp, "lastFeeAt");
        // the logic itself is never a hub
        MemberInit memory mi;
        vm.expectRevert(MemberState.NotAllowed.selector);
        hubImpl.kernelInit(abi.encode(mi));
    }

    /// A section whose holding no pin prices, two sections of one member type, a pin that is not one
    /// the hub can read: the hub's creation reverts.
    function test_profile_holding_unpriced() public {
        Profile memory p = profile(ETH_MAX_AGE);
        p.sections[2].holding = Assets.BTC;
        StrategyConfig memory c = _list(_onEthereum(hubParams()), p, "unpriced", RELEASE);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.createHome(c);
        p = profile(ETH_MAX_AGE);
        p.sections[1].memberType = MemberTypes.AAVE_V3_ETHEREUM;
        c = _list(_onEthereum(hubParams()), p, "twice", RELEASE);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.createHome(c);
        // the second pin, each case a fresh pin breaking one rule beside a good first pin (ETH, which
        // prices every section): a USD pin, an unknown kind, a feed without code, the first pin's asset
        // again, a composite without its base, no age, an unused pin not all zero
        address feed = address(ethUsd);
        PricePin[7] memory bad = [
            PricePin(Assets.USD, 1, feed, address(0), 1 hours),
            PricePin(Assets.BTC, 3, feed, address(0), 1 hours),
            PricePin(Assets.BTC, 1, address(0xF00D), address(0), 1 hours),
            PricePin(Assets.ETH, 1, feed, address(0), 1 hours),
            PricePin(Assets.BTC, 2, feed, address(0), 1 hours),
            PricePin(Assets.BTC, 1, feed, address(0), 0),
            PricePin(0, 1, address(0), address(0), 0)
        ];
        for (uint256 i; i < bad.length; ++i) {
            p = profile(ETH_MAX_AGE);
            p.pins[1] = bad[i];
            c = _list(_onEthereum(hubParams()), p, bytes32(100 + i), RELEASE);
            vm.expectRevert(MemberState.BadProfile.selector);
            this.createHome(c);
        }
        // the same shape with a good second pin is accepted, a plain feed and a composite alike
        PricePin[2] memory good = [
            PricePin(Assets.BTC, 1, feed, address(0), 1 hours), PricePin(Assets.BTC, 2, feed, feed, 1 hours)
        ];
        for (uint256 i; i < good.length; ++i) {
            p = profile(ETH_MAX_AGE);
            p.pins[1] = good[i];
            this.createHome(_list(_onEthereum(hubParams()), p, bytes32(200 + i), RELEASE));
        }
        // no pin at all
        p = profile(ETH_MAX_AGE);
        p.pins[0] = PricePin(0, 0, address(0), address(0), 0);
        p.sections = new Section[](0);
        c = _list(_onEthereum(hubParams()), p, "no pin", RELEASE);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.createHome(c);
    }

    /// A module's function on the logic's own address, or on a module's, refuses: no kernel owner there.
    function test_module_refuses_uninitialised() public {
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHubFee(address(hubImpl)).claimFee();
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHubUnwind(address(hubImpl)).payHome();
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.claimFee();
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.initProfile(abi.encode(profile(ETH_MAX_AGE)));
        // the profile's pins are written once: the fee module's entry is not routed at a hub
        vm.expectRevert(MemberState.Unsupported.selector);
        IHubFee(address(hub)).initProfile(abi.encode(profile(ETH_MAX_AGE)));
    }

    function createHome(StrategyConfig memory c) external returns (address) {
        return _createHome(c);
    }

    /// The hub with `params` and one leg on Ethereum.
    function _onEthereum(bytes memory params) internal view returns (Part[] memory parts) {
        parts = new Part[](2);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), params);
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl0), "");
    }

}
