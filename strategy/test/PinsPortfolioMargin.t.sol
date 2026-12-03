// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Chains} from "../script/Chains.sol";
import {DeployPortfolioMargin} from "../script/DeployPortfolioMargin.s.sol";
import {List} from "../script/List.s.sol";
import {ListPortfolioMargin} from "../script/ListPortfolioMargin.s.sol";
import {Listing} from "../script/Listing.sol";
import {Pinning} from "../script/Pinning.sol";
import {PortfolioMarginListing} from "../script/PortfolioMarginListing.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {KernelLine} from "../src/lib/KernelLine.sol";
import {Registry} from "../src/registry/Registry.sol";
import {KindMember, MemberTypes, HyperliquidPortfolioMarginSection, Profile, Profiles, Section} from "../src/Types.sol";

/// The portfolio-margin deploy script with its rehearsal switch and its pins held in memory.
contract EditedDeployPortfolioMargin is DeployPortfolioMargin {
    bool public rehearsal;
    string public pinsJson;

    function setRehearsal(bool r) external {
        rehearsal = r;
    }

    function setPins(string calldata pins) external {
        pinsJson = pins;
    }

    function _rehearsal() internal view override returns (bool) {
        return rehearsal;
    }

    function _pinsJson() internal view override returns (string memory) {
        return bytes(pinsJson).length != 0 ? pinsJson : super._pinsJson();
    }
}

/// The portfolio-margin listing reading the leg's pin from a set of pins held in memory: the real ones
/// with the leg's pin the test computed.
contract PinnedListPortfolioMargin is ListPortfolioMargin {
    string public pinsJson;

    function setPins(string calldata pins) external {
        pinsJson = pins;
    }

    function _pins() internal view override returns (string memory) {
        return bytes(pinsJson).length != 0 ? pinsJson : super._pins();
    }
}

/// The hub's own profile check, reachable.
contract ProfileCheck is HubState {
    constructor(address usdc) MemberState(usdc, MemberTypes.HUB) {}

    function check(Profile calldata p) external view {
        _checkProfile(p);
    }
}

/*
 * The portfolio-margin leg's deployment pieces, its HYPE profile and its separate listing: the pieces
 * land at their computed addresses with working code; the first release's pieces, pins, profiles and
 * entries are what they were; the profile file is the one in the chain facts and passes the hub's check
 * with its one pin; the listing's ids, data and the registry's state after it.
 */
contract PinsPortfolioMarginTest is Test {
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    PinnedListPortfolioMargin l;
    string pins;
    string portfolioMarginPins;

    function setUp() public {
        vm.warp(1_800_000_000);
        if (DEPLOYER.code.length == 0) vm.etch(DEPLOYER, Chains.DEPLOYER_RUNTIME);
        l = new PinnedListPortfolioMargin();
        pins = vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
        _place("Kernel", vm.getCode("Kernel.sol:Kernel"));
        address registry =
            _place("Registry", abi.encodePacked(vm.getCode("Registry.sol:Registry"), abi.encode(l.ADMIN())));
        _place(
            "Builder",
            abi.encodePacked(
                vm.getCode("Builder.sol:Builder"), abi.encode(registry)
            )
        );
    }

    function _place(string memory name, bytes memory init) internal returns (address deployed) {
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(l.saltOf(name), init));
        require(ok && ret.length == 20, "deployer failed");
        deployed = address(bytes20(ret));
    }

    // ── the pieces ──────────────────────────────────────────────────────────────────────────────────

    /// The leg's pieces: its three modules, then the leg; each at its computed address, deployed here with
    /// the code hash computed, the leg after the modules and the first release's owner module.
    function test_thePortfolioMarginPiecesLandWhereComputed() public {
        Pinning.Piece[] memory p = l.portfolioMarginPieces(999);
        string[4] memory names = ["HyperliquidPortfolioMarginLegRoute", "HyperliquidPortfolioMarginLegUnwind", "HyperliquidPortfolioMarginLegMargin", "HyperliquidPortfolioMarginLeg"];
        assertEq(p.length, 4);
        vm.chainId(999);
        // the owner module is a piece of the first release, already on the chain
        Pinning.Piece memory owner = _owner();
        assertEq(_place("LegOwner", owner.init), owner.deployed);
        for (uint256 i; i < 4; ++i) {
            assertEq(p[i].name, names[i]);
            assertEq(p[i].deployed.code.length, 0, "measured in a state thrown away");
            address made = _place(p[i].name, p[i].init);
            assertEq(made, p[i].deployed, p[i].name);
            assertEq(made.codehash, p[i].codeHash, p[i].name);
            assertTrue(p[i].codeHash != keccak256(""));
        }
        assertEq(l.logicOf(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 999), "HyperliquidPortfolioMarginLeg");
    }

    function _owner() internal returns (Pinning.Piece memory) {
        Pinning.Piece[] memory first = l.pieces(1, 999);
        return first[3];
    }

    /// The leg's pieces exist on HyperEVM only, and its logic only there.
    function test_thePortfolioMarginLegIsHyperEvmOnly() public {
        vm.expectRevert(bytes("the portfolio-margin leg is built on HyperEVM only"));
        l.portfolioMarginPieces(1);
        vm.expectRevert(bytes("the portfolio-margin leg is built on HyperEVM only"));
        l.portfolioMarginPieces(42161);
        vm.expectRevert(bytes("this member type has no logic on this chain"));
        l.logicOf(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 1);
        vm.expectRevert(bytes("this member type has no logic on this chain"));
        l.logicOf(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 42161);
        vm.expectRevert(bytes("no such member type"));
        l.logicOf(7, 999);
    }

    /// The first release is as it was: its HyperEVM pieces are the same eight, none of them the leg's, its
    /// pins hold no portfolio-margin piece, and its profiles are the six files of the top directory.
    function test_theFirstReleaseIsUntouched() public {
        Pinning.Piece[] memory p = l.pieces(1, 999);
        assertEq(p.length, 8);
        for (uint256 i; i < p.length; ++i) {
            bytes memory n = bytes(p[i].name);
            assertFalse(n.length >= 2 && n[0] == "P" && n[1] == "m", p[i].name);
        }
        assertFalse(vm.keyExistsJson(pins, ".HYPEREVM.HyperliquidPortfolioMarginLeg"));
        assertFalse(vm.keyExistsJson(pins, ".HYPEREVM.HyperliquidPortfolioMarginLegRoute"));
        (Profile[] memory g, bytes32[] memory ids) = l.profileFiles();
        assertEq(g.length, Chains.LAUNCH_PROFILES);
        assertEq(vm.parseJsonBytes32Array(pins, ".PROFILES").length, ids.length);
        // the launch listing names no portfolio-margin kind
        bytes32 portfolioMarginKind = l.kindId(l.portfolioMarginKind());
        for (uint256 c; c < 3; ++c) {
            uint256 chainId = c == 0 ? 1 : c == 1 ? 42161 : 999;
            Listing.Entry[] memory e = new List().entriesOn(chainId);
            for (uint256 i; i < e.length; ++i) {
                assertTrue(e[i].id != portfolioMarginKind);
            }
        }
    }

    // ── the deploy script ───────────────────────────────────────────────────────────────────────────

    /// A rehearsal deploys the leg's pieces at their computed addresses once, then nothing; with no pin
    /// for them it refuses; elsewhere than HyperEVM it refuses.
    function test_theDeployScriptRuns() public {
        EditedDeployPortfolioMargin d = new EditedDeployPortfolioMargin();
        vm.chainId(999);
        _place("LegOwner", _owner().init);
        vm.expectRevert();
        d.runPortfolioMargin();
        d.setRehearsal(true);
        d.runPortfolioMargin();
        Pinning.Piece[] memory p = d.portfolioMarginPieces(999);
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].deployed.codehash, p[i].codeHash, p[i].name);
        }
        vm.recordLogs();
        d.runPortfolioMargin();
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].deployed.codehash, p[i].codeHash, p[i].name);
        }
        vm.chainId(42161);
        vm.expectRevert(bytes("the portfolio-margin leg is deployed on HyperEVM only"));
        d.runPortfolioMargin();
    }

    /// With the pins written the run compares them: the right ones pass, another code hash is refused.
    function test_theDeployScriptComparesItsPins() public {
        EditedDeployPortfolioMargin d = new EditedDeployPortfolioMargin();
        vm.chainId(999);
        _place("LegOwner", _owner().init);
        Pinning.Piece[] memory p = d.portfolioMarginPieces(999);
        string memory body = "";
        for (uint256 i; i < p.length; ++i) {
            body = string.concat(
                body,
                i == 0 ? "" : ",",
                '"',
                p[i].name,
                '":{"address":"',
                vm.toString(p[i].deployed),
                '","codeHash":"',
                vm.toString(p[i].codeHash),
                '"}'
            );
        }
        string memory admin = vm.toString(d.ADMIN());
        d.setPins(string.concat('{"ADMIN":"', admin, '","HYPEREVM":{', body, "}}"));
        d.runPortfolioMargin();
        assertEq(p[3].deployed.codehash, p[3].codeHash);
        string memory h = vm.toString(p[3].codeHash);
        d.setPins(
            string.concat('{"ADMIN":"', admin, '","HYPEREVM":{', vm.replace(body, h, vm.toString(keccak256("x"))), "}}")
        );
        vm.expectRevert(bytes("HyperliquidPortfolioMarginLeg's code is not its pin"));
        d.runPortfolioMargin();
    }

    // ── the profile ─────────────────────────────────────────────────────────────────────────────────

    /// The file in `profiles/portfolio-margin/` is named by its profile's id and is the profile of the chain facts.
    function test_theHypeProfileFileIsTheChainFactsProfile() public view {
        (Profile[] memory g, bytes32[] memory ids) = l.portfolioMarginProfileFiles();
        assertEq(g.length, 1);
        assertEq(ids[0], Profiles.entryId(abi.encode(g[0])));
        assertEq(keccak256(abi.encode(g[0])), keccak256(abi.encode(Chains.hypePortfolioMargin())));
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/profiles/portfolio-margin/", vm.toString(ids[0]), ".json"));
        assertEq(vm.parseJsonBytes32(json, ".id"), ids[0]);
        // the profile's values
        assertEq(g[0].underlying, bytes32("HYPE"));
        assertEq(g[0].pins[0].asset, Profiles.assetOf("HYPE"));
        assertEq(g[0].pins[0].kind, 1);
        assertEq(g[0].pins[0].feed, 0xf9ce4fE2F0EcE0362cb416844AE179a49591D567);
        assertEq(g[0].pins[0].baseFeed, address(0));
        assertEq(g[0].pins[0].maxAge, 90_000);
        assertEq(g[0].pins[1].asset, bytes32(0));
        assertEq(g[0].sections.length, 1);
        Section memory s = g[0].sections[0];
        assertEq(s.memberType, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN);
        assertEq(s.holding, Profiles.assetOf("HYPE"));
        HyperliquidPortfolioMarginSection memory a = abi.decode(s.data, (HyperliquidPortfolioMarginSection));
        assertEq(a.perp, 159);
        assertEq(a.perpCoin, bytes32("HYPE"));
        assertEq(a.perpSzDecimals, 2);
        assertEq(a.spotPair, 107);
        assertEq(a.spotToken, 150);
        assertEq(a.spotSzDecimals, 2);
        assertEq(a.maxOrderSz, 8000);
        assertEq(a.maxShortNtlCeil, 10_000_000e6);
    }

    /// The hub accepts the profile with its one pin (the feed having code), and refuses it with no feed.
    function test_theHubTakesTheProfileWithOnePin() public {
        ProfileCheck h = new ProfileCheck(Chains.USDC_ARBITRUM);
        Profile memory p = Chains.hypePortfolioMargin();
        vm.etch(p.pins[0].feed, hex"00");
        h.check(p);
        vm.etch(p.pins[0].feed, "");
        vm.expectRevert(MemberState.BadProfile.selector);
        h.check(p);
    }

    // ── the listing ─────────────────────────────────────────────────────────────────────────────────

    /// The kind is the hub on Arbitrum and the leg on HyperEVM with their Circle domains.
    function test_theKind() public view {
        KindMember[] memory km = l.portfolioMarginKind();
        assertEq(km.length, 2);
        assertEq(km[0].memberType, MemberTypes.HUB);
        assertEq(km[0].chainId, 42161);
        assertEq(km[0].cctpDomain, 3);
        assertEq(km[1].memberType, MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN);
        assertEq(km[1].chainId, 999);
        assertEq(km[1].cctpDomain, 19);
        assertEq(l.kindId(km), keccak256(abi.encode(uint8(1), bytes32(0), abi.encode(km))));
    }

    /// The pins as the listing reads them once the leg is pinned: the real ones, and the leg's computed.
    function _pinLeg() internal {
        Pinning.Piece[] memory p = l.portfolioMarginPieces(999);
        string memory arb = string.concat(
            '"ARBITRUM":{"Kernel":{"codeHash":"',
            vm.toString(vm.parseJsonBytes32(pins, ".ARBITRUM.Kernel.codeHash")),
            '"},"Registry":{"codeHash":"',
            vm.toString(vm.parseJsonBytes32(pins, ".ARBITRUM.Registry.codeHash")),
            '"},"Builder":{"codeHash":"',
            vm.toString(vm.parseJsonBytes32(pins, ".ARBITRUM.Builder.codeHash")),
            '"},"releases":{"1":{"Hub":{"address":"',
            vm.toString(vm.parseJsonAddress(pins, ".ARBITRUM.releases.1.Hub.address")),
            '","codeHash":"',
            vm.toString(vm.parseJsonBytes32(pins, ".ARBITRUM.releases.1.Hub.codeHash")),
            '"}}}}'
        );
        l.setPins(
            string.concat(
                '{"KERNEL":"',
                vm.toString(vm.parseJsonAddress(pins, ".KERNEL")),
                '","REGISTRY":"',
                vm.toString(vm.parseJsonAddress(pins, ".REGISTRY")),
                '","BUILDER":"',
                vm.toString(vm.parseJsonAddress(pins, ".BUILDER")),
                '",',
                arb,
                ',"HYPEREVM":{"Kernel":{"codeHash":"',
                vm.toString(vm.parseJsonBytes32(pins, ".HYPEREVM.Kernel.codeHash")),
                '"},"Registry":{"codeHash":"',
                vm.toString(vm.parseJsonBytes32(pins, ".HYPEREVM.Registry.codeHash")),
                '"},"Builder":{"codeHash":"',
                vm.toString(vm.parseJsonBytes32(pins, ".HYPEREVM.Builder.codeHash")),
                '"},"HyperliquidPortfolioMarginLeg":{"address":"',
                vm.toString(p[3].deployed),
                '","codeHash":"',
                vm.toString(p[3].codeHash),
                '"}}}'
            )
        );
    }

    /// Ethereum has none; Arbitrum the kind, the profile and the hub's release 1 on line 0; HyperEVM the
    /// kind, the profile and the leg's release 1 on line 1; ids as the registry computes them.
    function test_theEntries() public {
        _pinLeg();
        assertEq(l.portfolioMarginEntriesOn(1).length, 0);
        KindMember[] memory km = l.portfolioMarginKind();
        bytes32 kind = l.kindId(km);
        (Profile[] memory g, bytes32[] memory ids) = l.portfolioMarginProfileFiles();
        uint256[2] memory chains = [uint256(42161), 999];
        for (uint256 c; c < 2; ++c) {
            Listing.Entry[] memory e = l.portfolioMarginEntriesOn(chains[c]);
            assertEq(e.length, 3);
            assertEq(e[0].category, 1);
            assertEq(e[0].id, kind);
            assertEq(e[0].data, abi.encode(km));
            assertEq(e[1].category, 3);
            assertEq(e[1].id, ids[0]);
            assertEq(e[1].data, abi.encode(g[0]));
            assertEq(e[2].category, 2);
            bytes32 line = keccak256(abi.encode(kind, c));
            assertEq(e[2].line, line);
            assertEq(e[2].id, keccak256(abi.encode(uint8(2), line, e[2].data)));
            for (uint256 i; i < 3; ++i) {
                assertEq(e[i].id, keccak256(abi.encode(e[i].category, e[i].line, e[i].data)));
            }
        }
        (uint32 n, address logic, bytes32 hash) =
            abi.decode(l.portfolioMarginReleaseData(MemberTypes.HUB, 42161), (uint32, address, bytes32));
        assertEq(n, 1);
        assertEq(logic, vm.parseJsonAddress(pins, ".ARBITRUM.releases.1.Hub.address"));
        assertEq(hash, vm.parseJsonBytes32(pins, ".ARBITRUM.releases.1.Hub.codeHash"));
        Pinning.Piece[] memory p = l.portfolioMarginPieces(999);
        (n, logic, hash) = abi.decode(l.portfolioMarginReleaseData(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 999), (uint32, address, bytes32));
        assertEq(n, 1);
        assertEq(logic, p[3].deployed);
        assertEq(hash, p[3].codeHash);
        vm.expectRevert(bytes("no such portfolio-margin member"));
        l.portfolioMarginReleaseData(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, 42161);
    }

    /// Before the leg is pinned the listing cannot be built on HyperEVM: no entry names a logic unpinned.
    function test_theListingNeedsTheLegsPin() public {
        ListPortfolioMargin bare = new ListPortfolioMargin();
        vm.expectRevert();
        bare.portfolioMarginEntriesOn(999);
    }

    /// The logics the portfolio-margin kind lists on `chainId`, deployed (the listing refuses a release
    /// whose logic is missing): on Arbitrum the hub after the owner module and its own four, on HyperEVM
    /// the leg after the owner module and its own three.
    function _deployListed(uint256 chainId) internal {
        Pinning.Piece[] memory p = chainId == 999 ? l.portfolioMarginPieces(999) : l.pieces(1, chainId);
        _place("LegOwner", _owner().init);
        for (uint256 i = chainId == 999 ? 0 : 4; i < (chainId == 999 ? p.length : 9); ++i) {
            assertEq(_place(p[i].name, p[i].init), p[i].deployed, p[i].name);
        }
    }

    /// The listing's dry run on Arbitrum and HyperEVM lists the three entries, the registry then holds each
    /// open, each release its line's newest, and a second run lists nothing.
    function test_theDryRunListsTheEntries() public {
        _pinLeg();
        uint256[2] memory chains = [uint256(42161), 999];
        Registry r = Registry(vm.parseJsonAddress(pins, ".REGISTRY"));
        for (uint256 c; c < 2; ++c) {
            uint256 snap = vm.snapshotState();
            vm.chainId(chains[c]);
            _deployListed(chains[c]);
            // the launch listing ran first: kernel release 1 is on the kernel line
            address admin = r.admin();
            uint8 version = r.VERSION();
            bytes memory kernel = l.kernelData(chains[c]);
            vm.prank(admin);
            r.list(version, KernelLine.LINE, kernel);
            List.Call[] memory calls = l.dryRun();
            Listing.Entry[] memory e = l.portfolioMarginEntriesOn(chains[c]);
            assertEq(calls.length, 3);
            for (uint256 i; i < e.length; ++i) {
                assertTrue(r.isOpen(e[i].id), e[i].label);
                assertEq(r.entry(e[i].id).data, e[i].data);
                assertEq(calls[i].data, abi.encodeCall(Registry.list, (e[i].category, e[i].line, e[i].data)));
            }
            assertEq(r.newest(e[2].line), e[2].id);
            assertEq(l.dryRun().length, 0);
            vm.revertToState(snap);
        }
    }
}
