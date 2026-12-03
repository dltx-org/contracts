// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Chains} from "../script/Chains.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {List} from "../script/List.s.sol";
import {Listing} from "../script/Listing.sol";
import {Pinning} from "../script/Pinning.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {Registry} from "../src/registry/Registry.sol";
import {KindMember, MemberTypes} from "../src/Types.sol";

/// The deploy script with its rehearsal switch and its pins held in memory (empty: the file).
contract EditedDeploy is Deploy {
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

/*
 * The releases after the first, in the unit world on HyperEVM's chain id, release 2 of the Hyperliquid leg
 * first among them: its pieces where the deterministic deployer puts release 2's code, at their pins under
 * `.HYPEREVM.releases.2`, the route, margin and owner modules release 1's at release 1's addresses and the
 * unwind module and the leg new; the deploy script's run placing only what is missing; and the listing:
 * release 2 on each launch kind's Hyperliquid line, numbered 2, each its line's newest, nothing of it on
 * Ethereum or Arbitrum, where release 2 changes nothing.
 */
contract PinsReleasesTest is Test {
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    EditedDeploy d;
    string pins;

    function setUp() public {
        vm.warp(1_800_000_000);
        if (DEPLOYER.code.length == 0) vm.etch(DEPLOYER, Chains.DEPLOYER_RUNTIME);
        vm.chainId(999);
        d = new EditedDeploy();
        pins = vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
    }

    function _named(Pinning.Piece[] memory p, string memory name) internal pure returns (Pinning.Piece memory) {
        for (uint256 i; i < p.length; ++i) {
            if (keccak256(bytes(p[i].name)) == keccak256(bytes(name))) return p[i];
        }
        revert(name);
    }

    /// Piece `p` through the deterministic deployer, at its computed address with its computed code.
    function _place(Pinning.Piece memory p) internal {
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(d.saltOf(p.name), p.init));
        require(ok && ret.length == 20 && address(bytes20(ret)) == p.deployed, p.name);
        assertEq(p.deployed.codehash, p.codeHash, p.name);
    }

    // ── the pieces ──────────────────────────────────────────────────────────────────────────────────

    function test_twoReleases() public {
        assertEq(d.releaseCount(), 2);
    }

    /// Release 2 on HyperEVM: the unwind module and the leg new, each at its pin; the leg naming the new
    /// unwind module and release 1's route, margin and owner modules, at release 1's addresses.
    function test_release2sLegNamesItsModules() public {
        Pinning.Piece[] memory one = d.pieces(1, 999);
        Pinning.Piece[] memory two = d.pieces(2, 999);
        string[3] memory reused = ["HyperliquidLegRoute", "HyperliquidLegMargin", "LegOwner"];
        for (uint256 i; i < 3; ++i) {
            assertEq(_named(two, reused[i]).deployed, _named(one, reused[i]).deployed, reused[i]);
        }
        string[2] memory replaced = ["HyperliquidLegUnwind", "HyperliquidLeg"];
        for (uint256 i; i < 2; ++i) {
            Pinning.Piece memory p = _named(two, replaced[i]);
            assertTrue(p.deployed != _named(one, replaced[i]).deployed, replaced[i]);
            string memory path = string.concat(".HYPEREVM.releases.2.", replaced[i]);
            assertEq(p.deployed, vm.parseJsonAddress(pins, string.concat(path, ".address")), replaced[i]);
            assertEq(p.codeHash, vm.parseJsonBytes32(pins, string.concat(path, ".codeHash")), replaced[i]);
        }
        // release 2's owner module and three Hyperliquid modules, then its leg
        for (uint256 i = 3; i < 8; ++i) {
            _place(two[i]);
        }
        HyperliquidLeg leg = HyperliquidLeg(payable(_named(two, "HyperliquidLeg").deployed));
        assertEq(leg.UNWIND(), _named(two, "HyperliquidLegUnwind").deployed);
        assertEq(leg.ROUTE(), _named(one, "HyperliquidLegRoute").deployed);
        assertEq(leg.MARGIN(), _named(one, "HyperliquidLegMargin").deployed);
        assertEq(leg.LEG_OWNER(), _named(one, "LegOwner").deployed);
    }

    /// Release 1's pieces are release 1's code, `releases/1/`, whatever this build is; release 2 keeps
    /// three of the Hyperliquid leg's byte for byte and replaces two.
    function test_release1StaysRelease1() public view {
        string[3] memory reused = ["HyperliquidLegRoute", "HyperliquidLegMargin", "LegOwner"];
        for (uint256 i; i < 3; ++i) {
            assertEq(keccak256(d.released(1, reused[i])), keccak256(d.released(2, reused[i])), reused[i]);
        }
        string[2] memory replaced = ["HyperliquidLegUnwind", "HyperliquidLeg"];
        for (uint256 i; i < 2; ++i) {
            assertTrue(keccak256(d.released(1, replaced[i])) != keccak256(d.released(2, replaced[i])), replaced[i]);
        }
    }

    function test_noReleaseBeyondTheFiles() public {
        vm.expectRevert(bytes("no release 3 in releases/"));
        d.pieces(3, 999);
        vm.expectRevert(bytes("no release 0 in releases/"));
        d.pieces(0, 999);
    }

    // ── the deploy script ───────────────────────────────────────────────────────────────────────────

    /// With release 1 already there, a run deploys release 2's two new pieces only; a second run deploys
    /// nothing.
    function test_aRunAfterRelease1DeploysOnlyWhatIsNew() public {
        Pinning.Piece[] memory one = d.pieces(1, 999);
        for (uint256 i; i < one.length; ++i) {
            _place(one[i]);
        }
        Pinning.Piece[] memory two = d.pieces(2, 999);
        Pinning.Piece memory unwind = _named(two, "HyperliquidLegUnwind");
        Pinning.Piece memory leg = _named(two, "HyperliquidLeg");
        assertEq(unwind.deployed.code.length, 0);
        assertEq(leg.deployed.code.length, 0);
        d.run();
        assertEq(unwind.deployed.codehash, unwind.codeHash);
        assertEq(leg.deployed.codehash, leg.codeHash);
        vm.recordLogs();
        d.run();
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_theRunRefusesARelease2PieceAwayFromItsPin() public {
        Pinning.Piece memory leg = _named(d.pieces(2, 999), "HyperliquidLeg");
        d.setPins(vm.replace(pins, vm.toString(leg.deployed), "0x00000000000000000000000000000000000B0B0B"));
        vm.expectRevert(bytes("HyperliquidLeg is not at its pin"));
        d.run();
        // a rehearsal does not compare the pins
        d.setRehearsal(true);
        d.run();
        assertEq(leg.deployed.codehash, leg.codeHash);
    }

    // ── the listing ─────────────────────────────────────────────────────────────────────────────────

    /// The release-2 entries: three on HyperEVM (number 2, the pinned leg and its code hash, on the
    /// Hyperliquid line of each launch kind, after release 1's), none on Ethereum or Arbitrum.
    function test_release2sEntries() public {
        List l = new List();
        assertEq(_numbered(l.entriesOn(1), 2), 0);
        assertEq(_numbered(l.entriesOn(42161), 2), 0);
        Listing.Entry[] memory e = l.entriesOn(999);
        assertEq(_numbered(e, 2), 3);
        uint8[3] memory longs = l.launchLongs();
        for (uint256 k; k < 3; ++k) {
            Listing.Entry memory x = e[e.length - 3 + k];
            KindMember[] memory km = l.launchKind(longs[k]);
            assertEq(km[2].memberType, MemberTypes.HYPERCORE);
            assertEq(x.category, 2);
            assertEq(x.line, keccak256(abi.encode(l.kindId(km), uint256(2))));
            (uint32 n, address logic, bytes32 hash) = abi.decode(x.data, (uint32, address, bytes32));
            assertEq(n, 2);
            assertEq(logic, vm.parseJsonAddress(pins, ".HYPEREVM.releases.2.HyperliquidLeg.address"));
            assertEq(hash, vm.parseJsonBytes32(pins, ".HYPEREVM.releases.2.HyperliquidLeg.codeHash"));
            assertEq(x.id, keccak256(abi.encode(uint8(2), x.line, x.data)));
        }
    }

    /// How many of `e` are releases numbered `n` (the kernel's line aside).
    function _numbered(Listing.Entry[] memory e, uint32 n) internal pure returns (uint256 c) {
        for (uint256 i; i < e.length; ++i) {
            if (e[i].category != 2 || i == 0) continue;
            (uint32 m,,) = abi.decode(e[i].data, (uint32, address, bytes32));
            if (m == n) ++c;
        }
    }

    /// After the deployment: the dry run lists everything, release 2 each Hyperliquid line's newest; a
    /// second run lists nothing.
    function test_theDryRunListsRelease2Last() public {
        d.run();
        List l = new List();
        l.dryRun();
        Registry r = Registry(vm.parseJsonAddress(pins, ".REGISTRY"));
        Listing.Entry[] memory e = l.entriesOn(999);
        for (uint256 i = e.length - 3; i < e.length; ++i) {
            assertTrue(r.isOpen(e[i].id), e[i].label);
            assertEq(r.newest(e[i].line), e[i].id, e[i].label);
        }
        assertEq(l.dryRun().length, 0);
    }

    /// The listing refuses a release whose logic is not deployed: listed, it would be every launch kind's
    /// newest, and refuse their creations.
    function test_theListingRefusesAnUndeployedLeg() public {
        d.run();
        vm.etch(_named(d.pieces(2, 999), "HyperliquidLeg").deployed, "");
        List l = new List();
        vm.expectRevert(bytes("not deployed with its code: the newest on the line of release 2 of Hyperliquid in kind AAVE V3 Arbitrum"));
        l.dryRun();
    }
}
