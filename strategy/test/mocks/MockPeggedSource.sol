// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/// A pegged source of AAVE's oracle (asset / peg × peg / USD): its two feeds, no rounds of its own.
contract PeggedSource {
    address public immutable ASSET_TO_PEG;
    address public immutable PEG_TO_BASE;

    constructor(address rate, address base) {
        (ASSET_TO_PEG, PEG_TO_BASE) = (rate, base);
    }
}

/// A pegged source that answers rounds of its own too, always fresh: a leg on a pegged profile must read
/// it by its two feeds, never by these rounds.
contract DualPeggedSource is PeggedSource {
    int256 internal immutable answer;

    constructor(address rate, address base, int256 answer_) PeggedSource(rate, base) {
        answer = answer_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// A pegged source whose `ASSET_TO_PEG()` is hostile: it burns every gas it is given (`burn`), or answers
/// the right feed followed by `bomb` bytes more. `PEG_TO_BASE()` answers its feed.
contract HostilePeggedSource {
    address internal immutable rate;
    address public immutable PEG_TO_BASE;
    bool internal immutable burn;
    uint256 internal immutable bomb;

    constructor(address rate_, address base, bool burn_, uint256 bomb_) {
        (rate, PEG_TO_BASE, burn, bomb) = (rate_, base, burn_, bomb_);
    }

    function ASSET_TO_PEG() external view returns (address) {
        if (burn) {
            uint256 i;
            while (true) {
                ++i;
            }
        }
        address r = rate;
        uint256 n = 32 + bomb;
        assembly ("memory-safe") {
            mstore(0, r)
            return(0, n)
        }
    }
}
