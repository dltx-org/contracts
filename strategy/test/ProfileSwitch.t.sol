// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {Domains} from "./Helpers.sol";
import {MockToken} from "./mocks/Mocks.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {Hub} from "../src/Hub.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {Registry} from "../src/registry/Registry.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {PriceSource, PriceSourcePin} from "../src/lib/PriceSource.sol";
import {
    AaveSection,
    Assets,
    HyperliquidSection,
    MemberTypes,
    PricePin,
    Profile,
    Profiles,
    Section,
    Settings
} from "../src/Types.sol";

/*
 * The profile switch: the hub's setting PROFILE (the new profile's entry id), the one change that reaches
 * several members at once: the hub's price pins and the section of the AAVE leg beside it on Ethereum in
 * the owner's one call. The leg beside its hub refuses its own PROFILE.
 * The new profile must be an open PROFILE entry, and must keep what the strategy holds: the underlying, each section's holding and identity (AAVE: the asset, its aToken, its decimals;
 * Hyperliquid: the perp, its coin, its size decimals).
 */
contract ProfileSwitchTest is AaveWorld {
    function _o(Hub h) internal pure returns (IHubOwner) {
        return IHubOwner(address(h));
    }

    function _setProfile(Hub h, bytes32 id) internal {
        vm.prank(OWNER);
        _o(h).setSetting(Settings.PROFILE, id);
    }

    function _refused(Hub h, Profile memory p) internal {
        bytes32 id = _listProfile(p);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.BadProfile.selector);
        _o(h).setSetting(Settings.PROFILE, id);
    }

    /// Ethereum's WETH profile with section `s` (its holding ETH) and the hub's ETH / USD pin `feed`.
    function _withSection(AaveSection memory s, address feed) internal view returns (Profile memory p) {
        p = profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, Assets.ETH);
        p.pins[0].feed = feed;
    }

    /// A new open profile, its hub pin a new ETH / USD feed and the leg's bound floor 50: the hub's pins
    /// and the leg's section switch in the owner's one call.
    function test_profile_switch_applies_everywhere() public {
        MockAggregator ethUsd2 = new MockAggregator(8);
        Profile memory p = _withSection(sectionOf(eth, 50), address(ethUsd2));
        p.pins[0].maxAge = 2 hours;
        bytes32 id = _listProfile(p);
        vm.expectEmit(address(legE));
        emit AaveV3LegMarket.ProfileSwitched(id);
        vm.expectEmit(address(hubE));
        emit HubOwner.SettingApplied(Settings.PROFILE, id);
        _setProfile(hubE, id);

        (bytes32 hubProfile, PriceSourcePin[] memory pins) = _o(hubE).pricePins();
        assertEq(hubProfile, id, "the hub's profile");
        assertEq(pins.length, 1);
        assertEq(abi.encode(pins[0]), abi.encode(PriceSourcePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd2), address(0), 2 hours)));
        (bytes32 legProfile, address asset,, address aAsset,,, uint16 minBound,,) =
            AaveV3LegReadings(address(legE)).assetProfile();
        assertEq(legProfile, id, "the leg's profile");
        assertEq(minBound, 50, "the leg's section");
        assertEq(abi.encode(asset, aAsset), abi.encode(address(eth.weth), address(eth.aWeth)), "the same holding");
        // the switched pin values the strategy: the snapshot reads the new feed's freshness
        _run(hubE);
        vm.prank(_key());
        vm.expectRevert();
        IHubFeeSnapshot(address(hubE)).snapshot();
        ethUsd2.push(ethUsd2.id(1, 1), int256(ETH_PRICE), vm.getBlockTimestamp());
        _prices();
        vm.prank(_key());
        IHubFeeSnapshot(address(hubE)).snapshot();
    }

    /// After the hub migrates to a successor registry listing only the new profile, the switch still reads
    /// the profile in use where it was listed, and the next switch reads it from the successor.
    function test_profile_switch_after_a_migration() public {
        on(Domains.ETHEREUM);
        (, uint64 g,,,,,) = MemberBase(address(hubE)).control();
        Registry next = new Registry(ADMIN);
        vm.prank(ADMIN);
        next.setExecutionKey(g, GROUP_KEY(g));
        _list(registryOf[Domains.ETHEREUM], 4, bytes32(0), abi.encode(address(next), address(next).codehash));
        vm.prank(OWNER);
        Kernel(payable(address(hubE))).migrate(address(next));
        bytes32 id = _list(next, 3, bytes32(0), abi.encode(_withSection(sectionOf(eth, 50), address(ethUsd))));
        _setProfile(hubE, id);
        (bytes32 hubProfile,) = _o(hubE).pricePins();
        assertEq(hubProfile, id, "switched, the old profile read where it was listed");
        bytes32 id2 = _list(next, 3, bytes32(0), abi.encode(_withSection(sectionOf(eth, 60), address(ethUsd))));
        _setProfile(hubE, id2);
        (hubProfile,) = _o(hubE).pricePins();
        assertEq(hubProfile, id2, "and again, the old one now the successor's");
    }

    /// Another asset, aToken, decimals, holding, underlying, perp or size decimals: refused by the hub,
    /// and by the leg, which keeps its own section's identity.
    function test_profile_switch_refuses_identity_change() public {
        AaveSection memory s = sectionOf(eth, 30);
        MockToken other = new MockToken(18);
        s.asset = address(other);
        _refused(hubE, _withSection(s, address(ethUsd)));
        s = sectionOf(eth, 30);
        s.aAsset = address(other);
        _refused(hubE, _withSection(s, address(ethUsd)));
        s = sectionOf(eth, 30);
        s.assetDecimals = 8;
        _refused(hubE, _withSection(s, address(ethUsd)));
        Profile memory p = profileOf(eth, 30);
        p.underlying = bytes32("BTC");
        _refused(hubE, p);
        p = profileOf(eth, 30);
        p.pins[1] = PricePin(Assets.WBTC, PriceSource.KIND_FEED, address(ethUsd), address(0), ETH_MAX_AGE);
        p.sections[0].holding = Assets.WBTC;
        _refused(hubE, p);

        // a strategy whose profile also has a Hyperliquid section: its perp and size decimals are fixed,
        // and no section may be dropped
        Profile memory withPerp = _withPerp(HyperliquidSection(1, bytes32("ETH"), 4));
        (Hub hubP,) = _pair(eth, withPerp, legParams(eth));
        _refused(hubP, _withPerp(HyperliquidSection(2, bytes32("ETH"), 4)));
        _refused(hubP, _withPerp(HyperliquidSection(1, bytes32("ETH"), 5)));
        _refused(hubP, profileOf(eth, 30));
        // the same identities with a new bound floor: accepted
        Profile memory ok = _withPerp(HyperliquidSection(1, bytes32("ETH"), 4));
        ok.sections[0].data = abi.encode(sectionOf(eth, 40));
        _setProfile(hubP, _listProfile(ok));

        // the leg refuses another asset from its own hub, and any caller but its hub
        s = sectionOf(eth, 30);
        s.asset = address(other);
        bytes memory moved = abi.encode(_withSection(s, address(ethUsd)));
        vm.prank(address(hubE));
        vm.expectRevert(MemberState.BadProfile.selector);
        AaveV3LegMarket(address(legE)).switchProfile(moved);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegMarket(address(legE)).switchProfile(abi.encode(profileOf(eth, 50)));
    }

    /// The leg beside its hub refuses its own profile, by call or signature (`NotHere`): the hub's switch
    /// alone moves it, so the hub's pins and the leg's section never part.
    function test_leg_beside_hub_refuses_its_own_profile() public {
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(OWNER);
        vm.expectRevert(LegOwner.NotHere.selector);
        LegOwner(address(legE)).setSetting(Settings.PROFILE, id);
        OwnerMessages.SetSetting memory m = OwnerMessages.SetSetting(
            block.chainid, address(legE), Settings.PROFILE, id, 0, 1, vm.getBlockTimestamp() + 1 hours
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(OwnerMessages.hash(m)));
        vm.prank(STRANGER);
        vm.expectRevert(LegOwner.NotHere.selector);
        LegOwner(address(legE)).setSettingSigned(m, abi.encodePacked(r, s, v));
        (bytes32 legProfile,,,,,,,,) = AaveV3LegReadings(address(legE)).assetProfile();
        assertEq(legProfile, eth.profile, "the leg's profile stays");
    }

    /// A retired profile or an unlisted id is refused, and the profile stays.
    function test_profile_switch_refuses_closed_profile() public {
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(ADMIN);
        registryOf[Domains.ETHEREUM].retire(id);
        vm.startPrank(OWNER);
        vm.expectRevert(MemberState.BadProfile.selector);
        _o(hubE).setSetting(Settings.PROFILE, id);
        vm.expectRevert(MemberState.BadProfile.selector);
        _o(hubE).setSetting(Settings.PROFILE, keccak256("not listed"));
        vm.stopPrank();
        (bytes32 hubProfile,) = _o(hubE).pricePins();
        assertEq(hubProfile, eth.profile, "the profile stays");
    }

    /// The leg re-runs its creation's section check at the switch: a section naming pegged feeds for a
    /// source with rounds of its own is refused there, and nothing switches.
    function test_profile_switch_leg_rechecks_section() public {
        AaveSection memory s = sectionOf(eth, 30);
        (s.assetToPeg, s.pegToBase) = (address(new MockAggregator(8)), address(new MockAggregator(8)));
        bytes32 id = _listProfile(_withSection(s, address(ethUsd)));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.BadProfile.selector);
        _o(hubE).setSetting(Settings.PROFILE, id);
        (bytes32 hubProfile,) = _o(hubE).pricePins();
        assertEq(hubProfile, eth.profile, "the hub's pins stay");
    }

    function _withPerp(HyperliquidSection memory h) internal view returns (Profile memory p) {
        p = profileOf(eth, 30);
        Section[] memory two = new Section[](2);
        two[0] = p.sections[0];
        two[1] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(h.perpCoin), abi.encode(h));
        p.sections = two;
    }
}

interface IHubFeeSnapshot {
    function snapshot() external;
}
