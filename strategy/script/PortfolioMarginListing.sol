// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Listing} from "./Listing.sol";
import {KindMember, MemberTypes, Profile, Profiles} from "../src/Types.sol";

/*
 * The portfolio-margin listing, apart from the launch listing: one kind, the hub on Arbitrum beside the
 * portfolio-margin leg on HyperEVM, the profiles of `profiles/portfolio-margin/*.json`, and release 1 of the leg's logic
 * and of the hub on the kind's lines. Computed from the pinned data alone, like the launch entries, which
 * it leaves as they are; the leg's pieces are pinned once they are deployed, and the listing reads them
 * from `pins/pins.json` (`.HYPEREVM.HyperliquidPortfolioMarginLeg`).
 *
 *   Arbitrum   1 kind, 1 profile, 1 release (the hub, on the kind's line 0)
 *   HyperEVM   1 kind, 1 profile, 1 release (the leg, on the kind's line 1)
 */
abstract contract PortfolioMarginListing is Listing {
    /// The kind: the hub on Arbitrum and the portfolio-margin leg on HyperEVM.
    function portfolioMarginKind() public pure returns (KindMember[] memory km) {
        km = new KindMember[](2);
        km[0] = KindMember(MemberTypes.HUB, ARBITRUM, ARBITRUM_DOMAIN);
        km[1] = KindMember(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, HYPEREVM, HYPEREVM_DOMAIN);
    }

    /// The portfolio-margin entries chain `chainId`'s registry takes, in listing order: the kind, its
    /// profiles, then release 1 of the kind's member on that chain. Empty on Ethereum.
    function portfolioMarginEntriesOn(uint256 chainId) public view returns (Entry[] memory out) {
        chainName(chainId);
        KindMember[] memory km = portfolioMarginKind();
        if (!_touches(km, chainId)) return new Entry[](0);
        (Profile[] memory profiles, bytes32[] memory ids) = portfolioMarginProfileFiles();
        out = new Entry[](3 + profiles.length);
        uint256 n;
        out[n++] = Entry(KIND, bytes32(0), abi.encode(km), kindId(km), "kind hub and portfolio-margin Hyperliquid");
        for (uint256 i; i < profiles.length; ++i) {
            bytes memory data = abi.encode(profiles[i]);
            require(Profiles.entryId(data) == ids[i], "a profile's id is not its data's");
            out[n++] = Entry(
                PROFILE,
                bytes32(0),
                data,
                ids[i],
                string.concat("profile ", _word(profiles[i].underlying), " on portfolio-margin Hyperliquid")
            );
        }
        bytes32 kind = kindId(km);
        for (uint256 j; j < km.length; ++j) {
            if (km[j].chainId != chainId) continue;
            bytes32 line = lineOf(kind, j);
            bytes memory data = portfolioMarginReleaseData(km[j].memberType, chainId);
            out[n++] = Entry(
                VERSION,
                line,
                data,
                keccak256(abi.encode(VERSION, line, data)),
                string.concat("release 1 of ", _portfolioMarginTypeName(km[j].memberType), " in kind portfolio-margin")
            );
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
    }

    /// Member type `t`'s release 1 on `chainId` for the portfolio-margin kind, as its `VERSION` entry's
    /// data: the hub's release is the launch hub's, the leg's is `.HYPEREVM.HyperliquidPortfolioMarginLeg` of the pins.
    function portfolioMarginReleaseData(uint8 t, uint256 chainId) public view returns (bytes memory) {
        if (t == MemberTypes.HUB) return releaseData(RELEASE, t, chainId);
        require(t == MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN && chainId == HYPEREVM, "no such portfolio-margin member");
        string memory key = string.concat(".", chainName(chainId), ".", logicOf(t, chainId));
        string memory pins = _pins();
        return abi.encode(
            RELEASE,
            vm.parseJsonAddress(pins, string.concat(key, ".address")),
            vm.parseJsonBytes32(pins, string.concat(key, ".codeHash"))
        );
    }

    function _portfolioMarginTypeName(uint8 t) internal pure returns (string memory) {
        return t == MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN ? "portfolio-margin Hyperliquid" : _typeName(t);
    }
}
