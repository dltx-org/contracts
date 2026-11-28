// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Chains} from "../script/Chains.sol";
import {List} from "../script/List.s.sol";
import {Listing} from "../script/Listing.sol";
import {Builder} from "../src/builder/Builder.sol";
import {KernelLine} from "../src/lib/KernelLine.sol";
import {IRegistry} from "../src/registry/IRegistry.sol";
import {Registry} from "../src/registry/Registry.sol";
import {KindMember, MemberTypes, Profiles} from "../src/Types.sol";

/// The listing script with the Safe it requires set by the test.
contract NamedSafeList is List {
    address public safe;

    function setSafe(address s) external {
        safe = s;
    }

    function _safe(address) internal view override returns (address) {
        return safe;
    }
}

/*
 * The launch listing on each chain, in the unit world: the kernel, the registry and the builder at their
 * pinned addresses, the listing script's dry run as the registry's admin, then the registry's state (every
 * entry open with its data, each release its line's newest, the ids as computed independently here), the
 * batch files, a second run that lists nothing, and the refusals.
 */
contract ListingTest is Test {
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    List l;
    string pins;

    function setUp() public {
        vm.warp(1_800_000_000);
        if (DEPLOYER.code.length == 0) vm.etch(DEPLOYER, Chains.DEPLOYER_RUNTIME);
        l = new List();
        pins = vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
        _place("Kernel", ".KERNEL", vm.getCode("Kernel.sol:Kernel"));
        address registry = _place(
            "Registry", ".REGISTRY", abi.encodePacked(vm.getCode("Registry.sol:Registry"), abi.encode(l.ADMIN()))
        );
        _place(
            "Builder",
            ".BUILDER",
            abi.encodePacked(
                vm.getCode("Builder.sol:Builder"), abi.encode(registry)
            )
        );
    }

    function _place(string memory name, string memory key, bytes memory init) internal returns (address placed) {
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(l.saltOf(name), init));
        require(ok && ret.length == 20, "deployer failed");
        placed = address(bytes20(ret));
        assertEq(placed, vm.parseJsonAddress(pins, key), name);
    }

    function _registry() internal view returns (Registry) {
        return Registry(vm.parseJsonAddress(pins, ".REGISTRY"));
    }

    function _chains() internal pure returns (uint256[3] memory) {
        return [uint256(1), 42161, 999];
    }

    // ── the entries ──────────────────────────────────────────────────────────────────────────────────

    /// Per chain: Ethereum 2 kinds, 4 profiles, 4 releases; Arbitrum 1, 2, 2; HyperEVM 3, 6, 3; and
    /// kernel release 1 first on each.
    function test_eachChainsEntries() public view {
        uint256[3] memory chains = _chains();
        uint256[4][3] memory want = [[uint256(2), 4, 4, 1], [uint256(1), 2, 2, 1], [uint256(3), 6, 3, 1]];
        for (uint256 c; c < 3; ++c) {
            Listing.Entry[] memory e = l.entriesOn(chains[c]);
            uint256[4] memory got;
            assertEq(e[0].line, KernelLine.LINE, "kernel release 1 first");
            assertEq(e[0].id, l.kernelId(chains[c]));
            for (uint256 i; i < e.length; ++i) {
                ++got[e[i].line == KernelLine.LINE ? 3 : e[i].category == 1 ? 0 : e[i].category == 3 ? 1 : 2];
                assertEq(e[i].id, keccak256(abi.encode(e[i].category, e[i].line, e[i].data)), e[i].label);
                for (uint256 j; j < i; ++j) {
                    assertTrue(e[i].id != e[j].id, e[i].label);
                }
            }
            for (uint256 k; k < 4; ++k) {
                assertEq(got[k], want[c][k]);
            }
        }
    }

    /// The kinds: the hub and the long on the long's chain, the short on HyperEVM, with each chain's
    /// Circle domain; their ids as the registry computes them.
    function test_theLaunchKinds() public {
        uint8[3] memory longs = l.launchLongs();
        assertEq(longs[0], MemberTypes.AAVE_V3_ARBITRUM);
        assertEq(longs[1], MemberTypes.AAVE_V3_ETHEREUM);
        assertEq(longs[2], MemberTypes.SPARK_ETHEREUM);
        for (uint256 k; k < 3; ++k) {
            KindMember[] memory km = l.launchKind(longs[k]);
            assertEq(km.length, 3);
            assertEq(km[0].memberType, MemberTypes.HUB);
            assertEq(km[0].chainId, k == 0 ? 42161 : 1);
            assertEq(km[0].cctpDomain, k == 0 ? 3 : 0);
            assertEq(km[1].memberType, longs[k]);
            assertEq(km[1].chainId, k == 0 ? 42161 : 1);
            assertEq(km[1].cctpDomain, k == 0 ? 3 : 0);
            assertEq(km[2].memberType, MemberTypes.HYPERCORE);
            assertEq(km[2].chainId, 999);
            assertEq(km[2].cctpDomain, 19);
            assertEq(l.kindId(km), keccak256(abi.encode(uint8(1), bytes32(0), abi.encode(km))));
        }
        vm.expectRevert(bytes("no launch kind with this long"));
        l.launchKind(MemberTypes.HUB);
    }

    /// Each profile id is one of the pins and its data's entry id (HyperEVM, where every kind has its
    /// short, lists them all); each release names its pinned logic.
    function test_theProfilesAndReleasesArePinned() public view {
        bytes32[] memory pinned = vm.parseJsonBytes32Array(pins, ".PROFILES");
        Listing.Entry[] memory e = l.entriesOn(999);
        uint256 profiles;
        for (uint256 i; i < e.length; ++i) {
            if (e[i].category == 3) {
                assertEq(Profiles.entryId(e[i].data), e[i].id);
                bool found;
                for (uint256 j; j < pinned.length; ++j) {
                    if (pinned[j] == e[i].id) found = true;
                }
                assertTrue(found, e[i].label);
                ++profiles;
            }
        }
        assertEq(profiles, pinned.length);
        (uint32 n, address logic, bytes32 hash) =
            abi.decode(l.releaseData(MemberTypes.HUB, 1), (uint32, address, bytes32));
        assertEq(n, 1);
        assertEq(logic, vm.parseJsonAddress(pins, ".ETHEREUM.Hub.address"));
        assertEq(hash, vm.parseJsonBytes32(pins, ".ETHEREUM.Hub.codeHash"));
        (n, logic, hash) = abi.decode(l.releaseData(MemberTypes.HUB, 42161), (uint32, address, bytes32));
        assertEq(n, 1);
        assertEq(logic, vm.parseJsonAddress(pins, ".ARBITRUM.Hub.address"));
        assertEq(hash, vm.parseJsonBytes32(pins, ".ARBITRUM.Hub.codeHash"));
        (, logic,) = abi.decode(l.releaseData(MemberTypes.AAVE_V3_ARBITRUM, 42161), (uint32, address, bytes32));
        assertEq(logic, vm.parseJsonAddress(pins, ".ARBITRUM.AaveV3Leg.address"));
        (, logic,) = abi.decode(l.releaseData(MemberTypes.SPARK_ETHEREUM, 1), (uint32, address, bytes32));
        assertEq(logic, vm.parseJsonAddress(pins, ".ETHEREUM.AaveV3LegSpark.address"));
        (, logic,) = abi.decode(l.releaseData(MemberTypes.HYPERCORE, 999), (uint32, address, bytes32));
        assertEq(logic, vm.parseJsonAddress(pins, ".HYPEREVM.HyperliquidLeg.address"));
    }

    // ── the dry run ──────────────────────────────────────────────────────────────────────────────────

    /// On each chain, the dry run lists every entry, and the registry then holds each open, each release
    /// its line's newest on the builder's line, and the builder accepts the kind, the profile and the
    /// releases a strategy names (its plan's reads, which `memberAddress` does not need).
    function test_theDryRunListsEveryEntryOnEachChain() public {
        uint256[3] memory chains = _chains();
        for (uint256 c; c < 3; ++c) {
            uint256 snap = vm.snapshotState();
            vm.chainId(chains[c]);
            List.Call[] memory calls = l.dryRun();
            Listing.Entry[] memory e = l.entriesOn(chains[c]);
            assertEq(calls.length, e.length);
            Registry r = _registry();
            Builder b = Builder(vm.parseJsonAddress(pins, ".BUILDER"));
            for (uint256 i; i < e.length; ++i) {
                assertTrue(r.isOpen(e[i].id), e[i].label);
                IRegistry.Entry memory got = r.entry(e[i].id);
                assertEq(got.category, e[i].category);
                assertEq(got.data, e[i].data);
                assertEq(
                    calls[i].data, abi.encodeCall(Registry.list, (e[i].category, e[i].line, e[i].data)), e[i].label
                );
                if (e[i].category == 2) assertEq(r.newest(e[i].line), e[i].id, e[i].label);
            }
            uint8[3] memory longs = l.launchLongs();
            for (uint256 k; k < 3; ++k) {
                KindMember[] memory km = l.launchKind(longs[k]);
                bytes32 kind = l.kindId(km);
                bool touches;
                for (uint256 j; j < 3; ++j) {
                    if (km[j].chainId != chains[c]) continue;
                    touches = true;
                    bytes32 id = r.newest(b.lineOf(kind, j));
                    assertEq(r.entry(id).data, l.releaseData(km[j].memberType, chains[c]));
                }
                assertEq(r.isOpen(kind), touches);
            }
            // a second run lists nothing and its checks pass
            assertEq(l.dryRun().length, 0);
            vm.revertToState(snap);
        }
    }

    /// An admin that is a wallet: the listing sent from it lists every entry on each chain, each open as
    /// computed (the checks pass), and a second send lists nothing.
    function test_aWalletAdminSendsTheListingOnEachChain() public {
        uint256[3] memory chains = _chains();
        for (uint256 c; c < 3; ++c) {
            uint256 snap = vm.snapshotState();
            vm.chainId(chains[c]);
            Listing.Entry[] memory e = l.entriesOn(chains[c]);
            assertEq(l.send(), e.length);
            Registry r = _registry();
            for (uint256 i; i < e.length; ++i) {
                assertTrue(r.isOpen(e[i].id), e[i].label);
            }
            assertEq(l.send(), 0);
            vm.revertToState(snap);
        }
    }

    /// An admin that is a Safe is never sent to: the send refuses it.
    function test_theSendRefusesASafeAdmin() public {
        vm.chainId(42161);
        Registry r = _registry();
        vm.etch(l.ADMIN(), hex"00");
        vm.expectRevert(bytes("the registry's admin is a Safe: write the batch files instead"));
        l.send();
        assertEq(r.admin(), l.ADMIN());
    }

    /// The batch files: each call to the registry with no value, its data the call the fork made, the
    /// admin as the Safe, under the gas cap.
    function test_theBatchFiles() public {
        vm.chainId(999);
        List.Call[] memory calls = l.dryRun();
        l.write(calls);
        uint256 seen;
        uint256 k = 1;
        while (true) {
            string memory path = string.concat(vm.projectRoot(), "/listing/HYPEREVM-", vm.toString(k), ".json");
            if (!vm.exists(path)) break;
            string memory f = vm.readFile(path);
            assertEq(vm.parseJsonString(f, ".chainId"), "999");
            assertEq(vm.parseJsonString(f, ".version"), "1.0");
            assertEq(vm.parseJsonAddress(f, ".meta.createdFromSafeAddress"), l.ADMIN());
            uint256 gas;
            for (uint256 i;; ++i) {
                string memory entry = string.concat(".transactions[", vm.toString(i), "]");
                if (!vm.keyExistsJson(f, entry)) break;
                assertEq(vm.parseJsonAddress(f, string.concat(entry, ".to")), address(_registry()));
                assertEq(vm.parseJsonString(f, string.concat(entry, ".value")), "0");
                assertEq(vm.parseJsonBytes(f, string.concat(entry, ".data")), calls[seen].data);
                gas += calls[seen++].gas;
            }
            assertLe(gas, 2_000_000);
            vm.removeFile(path);
            ++k;
        }
        assertEq(seen, calls.length);
        assertGt(k, 2); // HyperEVM's 12 entries do not fit one small block
    }

    /// The Transaction Builder's checksum of a fixed file, as its own code computes it (the serialization
    /// below is the builder's: keys sorted, then each value followed by a comma, the name null).
    function test_theChecksumVector() public {
        vm.chainId(1);
        List.Call[] memory calls = new List.Call[](1);
        calls[0] = List.Call(hex"abcd", 0, "x");
        string memory f = l.batchFile(calls, 0, 1, address(0x1234), address(0x5678), "n");
        string memory createdAt = vm.toString(vm.parseJsonUint(f, ".createdAt"));
        string memory serial = string.concat(
            '{["chainId","createdAt","meta","transactions","version"]"1",',
            createdAt,
            ',{["createdFromOwnerAddress","createdFromSafeAddress","description","name","txBuilderVersion"]"",',
            '"0x0000000000000000000000000000000000005678",',
            '"The launch entries of the DLTX registry on this chain: kernel release 1, kinds, profiles and release 1 of each member logic.",',
            'null,"1.18.0",},[{["data","to","value"]"0xabcd","0x0000000000000000000000000000000000001234","0",}],"1.0",}'
        );
        assertEq(vm.parseJsonBytes32(f, ".meta.checksum"), keccak256(bytes(serial)));
    }

    // ── the refusals ─────────────────────────────────────────────────────────────────────────────────

    function test_refusedWhenTheAdminIsNotTheSafe() public {
        vm.chainId(1);
        NamedSafeList s = new NamedSafeList();
        s.setSafe(address(0x5AFE));
        vm.expectRevert(bytes("the registry's admin is not SAFE: hand the admin to the Safe first"));
        s.dryRun();
        s.setSafe(l.ADMIN());
        assertEq(s.dryRun().length, l.entriesOn(1).length);
    }

    function test_refusedWithoutTheRegistry() public {
        vm.chainId(1);
        vm.etch(address(_registry()), "");
        vm.expectRevert(bytes("no registry at its pin: deploy first"));
        l.dryRun();
    }

    /// A retired launch entry, or a line whose newest is another release, fails the checks.
    function test_theChecksFailOnARetiredEntryOrAnotherNewest() public {
        vm.chainId(42161);
        l.dryRun();
        Listing.Entry[] memory e = l.entriesOn(42161);
        Registry r = _registry();
        uint256 snap = vm.snapshotState();
        vm.prank(l.ADMIN());
        r.retire(e[0].id);
        vm.expectRevert(bytes(string.concat("not open: ", e[0].label)));
        l.check(42161);
        vm.revertToState(snap);
        Listing.Entry memory v = e[e.length - 1];
        vm.prank(l.ADMIN());
        r.list(2, v.line, abi.encode(uint32(2), address(1), bytes32(uint256(1))));
        vm.expectRevert(bytes(string.concat("not its line's newest: ", v.label)));
        l.check(42161);
    }
}
