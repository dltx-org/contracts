// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCorePortfolioMargin} from "../../src/lib/HyperCorePortfolioMargin.sol";

/// Etched at HyperCore's token info precompile (0x80c): answers each token set here as the real one
/// does (`HyperCorePortfolioMargin.TokenInfo`), and fails for a token never set. A call with a selector of its own
/// sets a token; the precompile's input (one word, its first four bytes zero) reaches the fallback.
contract MockTokenInfo {
    mapping(uint64 => HyperCorePortfolioMargin.TokenInfo) internal infos;
    mapping(uint64 => bool) internal known;

    function setToken(uint64 token, string calldata name, uint8 szDecimals, uint8 weiDecimals) external {
        HyperCorePortfolioMargin.TokenInfo storage t = infos[token];
        (t.name, t.szDecimals, t.weiDecimals) = (name, szDecimals, weiDecimals);
        known[token] = true;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        uint64 token = abi.decode(input, (uint64));
        if (!known[token]) revert("precompile error");
        return abi.encode(infos[token]);
    }
}
