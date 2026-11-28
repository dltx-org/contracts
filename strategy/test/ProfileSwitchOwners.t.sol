// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {Domains} from "./Helpers.sol";
import {MockERC20} from "./mocks/Mocks.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {Hub} from "../src/Hub.sol";
import {HubFee} from "../src/HubFee.sol";
import {HubOwner} from "../src/HubOwner.sol";
import {HubUnwind} from "../src/HubUnwind.sol";
import {HubValue} from "../src/HubValue.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner} from "../src/interfaces/IHub.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {MemberProxy} from "../src/kernel/MemberProxy.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {KindMember, MemberInit, MemberTypes, Profile, Sides, Settings} from "../src/Types.sol";

/// Deploys member proxies pointing at the kernel, as the builder does, at addresses of its own.
contract ProxyMaker {
    address internal immutable KERNEL;

    constructor(address kernel_) {
        KERNEL = kernel_;
    }

    function proxyImplementation() external view returns (address) {
        return KERNEL;
    }

    function make() external returns (address) {
        return address(new MemberProxy());
    }
}

/*
 * The profile switch reaches every AAVE V3 family leg on the hub's chain, whatever that chain: the two
 * AAVE legs beside a hub on Ethereum, and the AAVE leg on Arbitrum beside a hub on Arbitrum. Members
 * change owners one by one, so the switch is authenticated at every target: the hub takes it only when
 * every leg it reaches has the hub's owner and owner generation, and each leg checks its hub's in turn
 * (`OwnersDiffer`); one transaction, so all switch or none.
 */
contract ProfileSwitchOwnersTest is AaveWorld {
    uint256 internal constant NEW_PK = 0x4E57;

    function _profileOfLeg(address leg) internal view returns (bytes32 id, uint16 minBound) {
        (id,,,,,, minBound,,) = AaveV3LegReadings(leg).assetProfile();
    }

    function _hubProfile(address hub) internal view returns (bytes32 id) {
        (id,) = IHubOwner(hub).pricePins();
    }

    // ── which legs a switch reaches ──────────────────────────────────────────────────────────────────

    /// Two AAVE legs beside a hub on Ethereum: one switch moves the hub's pins and both legs' sections.
    function test_switch_reaches_two_legs_beside_an_ethereum_hub() public {
        Part[] memory parts = new Part[](3);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), _hubParams());
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(eth.impl), legParams(eth));
        parts[2] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(eth.impl), legParams(eth));
        address[] memory m = _create(parts, _list(parts, profileOf(eth, 30), "two here", RELEASE));
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(OWNER);
        IHubOwner(m[0]).setSetting(Settings.PROFILE, id);
        assertEq(_hubProfile(m[0]), id, "the hub's pins");
        for (uint256 i = 1; i < 3; ++i) {
            (bytes32 legId, uint16 minBound) = _profileOfLeg(m[i]);
            assertEq(legId, id, "each leg's profile");
            assertEq(minBound, 50, "each leg's section");
        }
    }

    /// A hub on Arbitrum with the Arbitrum AAVE leg beside it: the switch reaches that leg.
    function test_switch_reaches_an_arbitrum_leg_beside_an_arbitrum_hub() public {
        (address hub, address leg) = _arbitrumPair();
        Profile memory next = profileOf(arbm, 50);
        bytes32 id = _list(registryOf[Domains.ARBITRUM], 3, bytes32(0), abi.encode(next));
        vm.prank(OWNER);
        IHubOwner(hub).setSetting(Settings.PROFILE, id);
        assertEq(_hubProfile(hub), id, "the hub's pins");
        (bytes32 legId, uint16 minBound) = _profileOfLeg(leg);
        assertEq(legId, id, "the leg beside it switched");
        assertEq(minBound, 50);
        on(Domains.ETHEREUM);
    }

    // ── authenticated at every target ────────────────────────────────────────────────────────────────

    /// The leg alone moved to a new wallet: the hub refuses the switch (`OwnersDiffer`), nothing moves.
    function test_leg_transferred_alone_hub_refuses() public {
        _transferAt(address(legE), vm.addr(NEW_PK), OWNER_PK);
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.OwnersDiffer.selector);
        IHubOwner(address(hubE)).setSetting(Settings.PROFILE, id);
        assertEq(_hubProfile(address(hubE)), eth.profile, "the hub's pins stay");
        (bytes32 legId,) = _profileOfLeg(address(legE));
        assertEq(legId, eth.profile, "the leg's section stays");
    }

    /// The hub alone moved: its new owner's switch is refused at the hub (the leg's owner differs), and
    /// the leg refuses the hub's call itself (the hub's kernel answers another owner).
    function test_hub_transferred_alone_refused_both_ways() public {
        address next = vm.addr(NEW_PK);
        _transferAt(address(hubE), next, OWNER_PK);
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(next);
        vm.expectRevert(MemberState.OwnersDiffer.selector);
        IHubOwner(address(hubE)).setSetting(Settings.PROFILE, id);
        bytes memory data = abi.encode(profileOf(eth, 50));
        vm.prank(address(hubE));
        vm.expectRevert(MemberState.OwnersDiffer.selector);
        AaveV3LegMarket(address(legE)).switchProfile(data);
    }

    /// A leg moved away and back has its hub's owner but not its generation: still refused both ways;
    /// once the hub follows to the same generation, the switch goes through.
    function test_generation_must_match() public {
        address next = vm.addr(NEW_PK);
        _transferAt(address(legE), next, OWNER_PK);
        _transferAt(address(legE), OWNER, NEW_PK);
        assertEq(Kernel(payable(address(legE))).owner(), OWNER);
        bytes32 id = _listProfile(profileOf(eth, 50));
        vm.prank(OWNER);
        vm.expectRevert(MemberState.OwnersDiffer.selector);
        IHubOwner(address(hubE)).setSetting(Settings.PROFILE, id);
        vm.prank(address(hubE));
        vm.expectRevert(MemberState.OwnersDiffer.selector);
        AaveV3LegMarket(address(legE)).switchProfile(abi.encode(profileOf(eth, 50)));
        // the hub moved the same way: owner and generation agree again
        _transferAt(address(hubE), next, OWNER_PK);
        _transferAt(address(hubE), OWNER, NEW_PK);
        vm.prank(OWNER);
        IHubOwner(address(hubE)).setSetting(Settings.PROFILE, id);
        (bytes32 legId,) = _profileOfLeg(address(legE));
        assertEq(legId, id, "switched");
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The owner (`fromPk`) moves `member` of the strategy hubE / legE alone to `to`, relayed at it.
    function _transferAt(address member, address to, uint256 fromPk) internal {
        KernelMessages.Transfer memory t;
        t.members = new KernelMessages.TransferMember[](2);
        address[2] memory ms = [address(hubE), address(legE)];
        for (uint256 i; i < 2; ++i) {
            t.members[i] = KernelMessages.TransferMember(block.chainid, ms[i], Kernel(payable(ms[i])).generation());
        }
        t.newOwner = to;
        t.deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 d = OwnerSig.digest(KernelMessages.hash(t));
        uint256 toPk = to == OWNER ? OWNER_PK : NEW_PK;
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(fromPk, d);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(toPk, d);
        vm.prank(STRANGER);
        Kernel(payable(member)).transferOwner(t, abi.encodePacked(r1, s1, v1), abi.encodePacked(r2, s2, v2));
    }

    /// A hub on Arbitrum and the Arbitrum AAVE leg beside it, each a member proxy initialised by the
    /// kernel on releases listed on Arbitrum's registry, the hub funded with its creation's USDC.
    function _arbitrumPair() internal returns (address hub, address leg) {
        on(Domains.ARBITRUM);
        Hub arbHub = _arbitrumHubLogic();
        ProxyMaker deployer = new ProxyMaker(address(kernel));
        hub = deployer.make();
        leg = deployer.make();
        KindMember[] memory km = new KindMember[](2);
        km[0] = KindMember(MemberTypes.HUB, uint64(block.chainid), Domains.ARBITRUM);
        km[1] = KindMember(MemberTypes.AAVE_V3_ARBITRUM, uint64(block.chainid), Domains.ARBITRUM);
        address[] memory legs = new address[](2);
        (legs[0], legs[1]) = (hub, leg);
        Profile memory p = profileOf(arbm, 30);
        bytes memory profileData = abi.encode(p);
        _list(registryOf[Domains.ARBITRUM], 3, bytes32(0), profileData);
        bytes32 kind = keccak256("an Arbitrum hub");
        MemberInit memory init = MemberInit(kind, km, legs, 1, profileData, legParams(arbm), 0, 0);
        _initAt(leg, address(arbm.impl), kind, 1, init);
        MockERC20(USDC_ARBITRUM).mint(hub, 100e6);
        init = MemberInit(kind, km, legs, 0, profileData, _hubParams(), 100e6, 0);
        _initAt(hub, address(arbHub), kind, 0, init);
    }

    /// `member` initialised by the kernel on a release of `logic` on its line in `kind`.
    function _initAt(address member, address logic, bytes32 kind, uint256 index, MemberInit memory init) internal {
        bytes32 line = keccak256(abi.encode(kind, index));
        bytes32 release =
            _list(registryOf[Domains.ARBITRUM], 2, line, abi.encode(RELEASE, logic, logic.codehash));
        Kernel(payable(member)).initialize(OWNER, address(reg), line, release, abi.encode(init));
    }

    /// The hub's logic and modules built for Arbitrum, with Arbitrum's USDC and sequencer feed.
    function _arbitrumHubLogic() internal returns (Hub) {
        HubFee f = new HubFee(USDC_ARBITRUM);
        HubUnwind u = new HubUnwind(USDC_ARBITRUM);
        HubOwner o = new HubOwner(USDC_ARBITRUM);
        HubValue v = new HubValue(USDC_ARBITRUM, address(seqFeed));
        return new Hub(
            USDC_ARBITRUM,
            address(f),
            address(f).codehash,
            address(u),
            address(u).codehash,
            address(o),
            address(o).codehash,
            address(v),
            address(v).codehash
        );
    }
}
