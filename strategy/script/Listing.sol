// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Pinning} from "./Pinning.sol";
import {KernelLine} from "../src/lib/KernelLine.sol";
import {KindMember, MemberTypes, Profile, Profiles} from "../src/Types.sol";

/*
 * The entries every chain's registry holds, computed from the pinned data alone: kernel release 1 (the
 * pinned kernel on the kernel line, `KernelLine`, listed first on every chain), the launch kinds below,
 * the launch profiles (`profiles/*.json`, each id one of `pins/pins.json`'s `PROFILES`) and each member
 * logic's releases as `pins/pins.json` pins them (`.<CHAIN>.releases.<n>`): release 1 of every logic,
 * then release `n` of each logic release `n` changes, numbered `n`.
 *
 * The three launch kinds, each an AAVE V3 family long, the hub on the long's chain beside it, and the
 * Hyperliquid short on HyperEVM: AAVE V3 on Arbitrum (the hub on Arbitrum), AAVE V3 on Ethereum and Spark
 * on Ethereum (the hub on Ethereum). A kind's launch profiles pin the price feeds of its hub's chain,
 * which the hub reads on its own chain.
 *
 * On each chain a kind has a member on, the registry holds the kind's `KIND` entry and every launch
 * profile of the kind's long (the builder reads both on every chain it creates a member on), and the
 * `VERSION` entries of each member that lives on that chain, on the member's line
 * (`keccak256(abi.encode(kind, index))`), in release order, so its last release is its line's newest.
 *
 *   Ethereum   1 kernel, 2 kinds, 4 profiles, 4 releases (release 1 of the two Ethereum hubs and longs)
 *   Arbitrum   1 kernel, 1 kind, 2 profiles, 2 releases (release 1 of the Arbitrum hub and long)
 *   HyperEVM   1 kernel, 3 kinds, 6 profiles, 6 releases (releases 1 and 2 of the three shorts)
 */
abstract contract Listing is Pinning {
    uint8 public constant KIND = 1;
    uint8 public constant VERSION = 2;
    uint8 public constant PROFILE = 3;
    uint32 public constant RELEASE = 1;

    uint32 internal constant ETHEREUM_DOMAIN = 0;
    uint32 internal constant ARBITRUM_DOMAIN = 3;
    uint32 internal constant HYPEREVM_DOMAIN = 19;

    /// One `list(category, line, data)` call, its entry id and what it is.
    struct Entry {
        uint8 category;
        bytes32 line;
        bytes data;
        bytes32 id;
        string label;
    }

    /// The launch kinds' longs, in listing order.
    function launchLongs() public pure returns (uint8[3] memory) {
        return [MemberTypes.AAVE_V3_ARBITRUM, MemberTypes.AAVE_V3_ETHEREUM, MemberTypes.SPARK_ETHEREUM];
    }

    /// The launch kind whose long is member type `long`: the hub and the long on the long's chain, the
    /// Hyperliquid short.
    function launchKind(uint8 long) public pure returns (KindMember[] memory km) {
        uint256 chainId;
        uint32 domain;
        if (long == MemberTypes.AAVE_V3_ARBITRUM) {
            (chainId, domain) = (ARBITRUM, ARBITRUM_DOMAIN);
        } else if (long == MemberTypes.AAVE_V3_ETHEREUM || long == MemberTypes.SPARK_ETHEREUM) {
            (chainId, domain) = (ETHEREUM, ETHEREUM_DOMAIN);
        } else {
            revert("no launch kind with this long");
        }
        km = new KindMember[](3);
        km[0] = KindMember(MemberTypes.HUB, chainId, domain);
        km[1] = KindMember(long, chainId, domain);
        km[2] = KindMember(MemberTypes.HYPERCORE, HYPEREVM, HYPEREVM_DOMAIN);
    }

    /// A kind's entry id, as the registry computes it.
    function kindId(KindMember[] memory km) public pure returns (bytes32) {
        return keccak256(abi.encode(KIND, bytes32(0), abi.encode(km)));
    }

    /// Member `index`'s line of kind `kind`, as the builder computes it (`Builder.lineOf`).
    function lineOf(bytes32 kind, uint256 index) public pure returns (bytes32) {
        return keccak256(abi.encode(kind, index));
    }

    /// Member type `t`'s release `n` on chain `chainId`, as its `VERSION` entry's data: the number, the
    /// logic and its code hash, read from `pins/pins.json` (`.<CHAIN>.releases.<n>.<logic>`).
    function releaseData(uint32 n, uint8 t, uint256 chainId) public view returns (bytes memory) {
        string memory path =
            string.concat(".", chainName(chainId), ".releases.", vm.toString(n), ".", logicOf(t, chainId));
        string memory pins = _pins();
        return abi.encode(
            n,
            vm.parseJsonAddress(pins, string.concat(path, ".address")),
            vm.parseJsonBytes32(pins, string.concat(path, ".codeHash"))
        );
    }

    /// How many releases `pins/pins.json` pins on chain `chainId`: `.<CHAIN>.releases`, numbered 1 up.
    function pinnedReleases(uint256 chainId) public view virtual returns (uint32 n) {
        string memory releases = string.concat(".", chainName(chainId), ".releases");
        string memory pins = _pins();
        n = uint32(vm.parseJsonKeys(pins, releases).length);
        require(n >= 1, "no release pinned on this chain");
        for (uint32 i = 1; i <= n; ++i) {
            require(vm.keyExistsJson(pins, string.concat(releases, ".", vm.toString(i))), "the pinned releases are not 1 to n");
        }
    }

    /// Whether release `n` (above 1) changes member type `t`'s logic on chain `chainId`: its logic is not
    /// at release `n - 1`'s address (a logic naming a changed module is a changed logic).
    function changes(uint32 n, uint8 t, uint256 chainId) public view returns (bool) {
        return _logic(releaseData(n, t, chainId)) != _logic(releaseData(n - 1, t, chainId));
    }

    function _logic(bytes memory data) internal pure returns (address logic) {
        (, logic,) = abi.decode(data, (uint32, address, bytes32));
    }

    /// Kernel release 1 on chain `chainId`, as its `VERSION` entry's data on the kernel line: the number,
    /// the kernel and its code hash, read from `pins/pins.json`.
    function kernelData(uint256 chainId) public view returns (bytes memory) {
        string memory pins = _pins();
        return abi.encode(
            RELEASE,
            vm.parseJsonAddress(pins, ".KERNEL"),
            vm.parseJsonBytes32(pins, string.concat(".", chainName(chainId), ".Kernel.codeHash"))
        );
    }

    /// Kernel release 1's entry id on chain `chainId`, as the registry computes it.
    function kernelId(uint256 chainId) public view returns (bytes32) {
        return keccak256(abi.encode(VERSION, KernelLine.LINE, kernelData(chainId)));
    }

    /// The launch profiles, each with its long's member type, by id ascending; each id must be one of
    /// `PROFILES` and each of `PROFILES` a file, and every profile's long one of the launch kinds'.
    function launchProfiles() public view returns (Profile[] memory all, bytes32[] memory ids) {
        (all, ids) = profileFiles();
        bytes32[] memory pinned = vm.parseJsonBytes32Array(_pins(), ".PROFILES");
        require(pinned.length == ids.length, "the profile files are not the pinned profiles");
        for (uint256 i; i < ids.length; ++i) {
            require(pinned[i] == ids[i], "the profile files are not the pinned profiles");
            uint8 long = all[i].sections[0].memberType;
            launchKind(long);
        }
    }

    /// Every entry chain `chainId`'s registry holds, in listing order: kernel release 1, the kinds, then
    /// the profiles, then the releases, release 1 of every logic first, then each later release's.
    function entriesOn(uint256 chainId) public view virtual returns (Entry[] memory out) {
        chainName(chainId);
        (Profile[] memory profiles, bytes32[] memory ids) = launchProfiles();
        uint8[3] memory longs = launchLongs();
        uint32 releases = pinnedReleases(chainId);
        Entry[] memory e = new Entry[](1 + 3 + profiles.length + 9 * uint256(releases));
        uint256 n;
        e[n++] = Entry(VERSION, KernelLine.LINE, kernelData(chainId), kernelId(chainId), "kernel release 1");
        for (uint256 k; k < 3; ++k) {
            KindMember[] memory km = launchKind(longs[k]);
            if (!_touches(km, chainId)) continue;
            bytes memory data = abi.encode(km);
            e[n++] = Entry(KIND, bytes32(0), data, kindId(km), string.concat("kind ", _typeName(longs[k])));
        }
        for (uint256 k; k < 3; ++k) {
            if (!_touches(launchKind(longs[k]), chainId)) continue;
            for (uint256 i; i < profiles.length; ++i) {
                if (profiles[i].sections[0].memberType != longs[k]) continue;
                bytes memory data = abi.encode(profiles[i]);
                require(Profiles.entryId(data) == ids[i], "a profile's id is not its data's");
                e[n++] = Entry(
                    PROFILE,
                    bytes32(0),
                    data,
                    ids[i],
                    string.concat("profile ", _word(profiles[i].underlying), " on ", _typeName(longs[k]))
                );
            }
        }
        for (uint32 r = 1; r <= releases; ++r) {
            for (uint256 k; k < 3; ++k) {
                KindMember[] memory km = launchKind(longs[k]);
                bytes32 kind = kindId(km);
                for (uint256 j; j < km.length; ++j) {
                    if (km[j].chainId != chainId) continue;
                    if (r > 1 && !changes(r, km[j].memberType, chainId)) continue;
                    bytes32 line = lineOf(kind, j);
                    bytes memory data = releaseData(r, km[j].memberType, chainId);
                    e[n++] = Entry(
                        VERSION,
                        line,
                        data,
                        keccak256(abi.encode(VERSION, line, data)),
                        string.concat(
                            "release ",
                            vm.toString(r),
                            " of ",
                            _typeName(km[j].memberType),
                            " in kind ",
                            _typeName(longs[k])
                        )
                    );
                }
            }
        }
        out = new Entry[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = e[i];
        }
    }

    function _touches(KindMember[] memory km, uint256 chainId) internal pure returns (bool) {
        for (uint256 j; j < km.length; ++j) {
            if (km[j].chainId == chainId) return true;
        }
        return false;
    }

    function _typeName(uint8 t) internal pure returns (string memory) {
        if (t == MemberTypes.HUB) return "hub";
        if (t == MemberTypes.AAVE_V3_ARBITRUM) return "AAVE V3 Arbitrum";
        if (t == MemberTypes.HYPERCORE) return "Hyperliquid";
        if (t == MemberTypes.AAVE_V3_ETHEREUM) return "AAVE V3 Ethereum";
        if (t == MemberTypes.SPARK_ETHEREUM) return "Spark";
        revert("no such member type");
    }

    /// A left-aligned word as its string.
    function _word(bytes32 w) internal pure returns (string memory) {
        uint256 n;
        while (n < 32 && w[n] != 0) ++n;
        bytes memory s = new bytes(n);
        for (uint256 i; i < n; ++i) {
            s[i] = w[i];
        }
        return string(s);
    }

    /// The contracts' pins, `pins/pins.json`.
    function _pins() internal view virtual returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
    }
}
