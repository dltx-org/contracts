// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {List} from "./List.s.sol";
import {PortfolioMarginListing} from "./PortfolioMarginListing.sol";

/*
 * The portfolio-margin listing of one chain's registry, for its admin: the same run as `List.s.sol` (a
 * wallet admin sends it, a Safe admin gets batch files, a second run lists nothing), over the entries of
 * `PortfolioMarginListing` instead of the launch entries, its batch files named `listing/<chain>-portfolio-margin-<n>.json`. Run it
 * once the leg's pieces are deployed and pinned.
 *
 *   forge script script/ListPortfolioMargin.s.sol --fork-url <chain>
 */
contract ListPortfolioMargin is List, PortfolioMarginListing {
    function entriesOn(uint256 chainId) public view virtual override returns (Entry[] memory) {
        return portfolioMarginEntriesOn(chainId);
    }

    function _stem(string memory chain) internal view virtual override returns (string memory) {
        return string.concat(chain, "-portfolio-margin");
    }
}
