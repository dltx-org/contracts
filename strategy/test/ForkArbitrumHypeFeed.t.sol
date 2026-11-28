// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Chains} from "../script/Chains.sol";

interface IChainlinkFeed {
    function description() external view returns (string memory);
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/*
 * The HYPE profile's pin, as Arbitrum's feed answers it: Chainlink's HYPE / USD with 8 decimals, a
 * positive price, fresh within the pin's age. Runs on `ARBITRUM_RPC_URL`; skipped without it.
 */
contract ForkArbitrumHypeFeedTest is Test {
    function setUp() public {
        string memory url = vm.envOr("ARBITRUM_RPC_URL", string(""));
        if (bytes(url).length == 0) vm.skip(true);
        vm.createSelectFork(url);
    }

    function test_theHypeFeedIsFreshHypeUsd() public view {
        IChainlinkFeed f = IChainlinkFeed(Chains.HYPE_USD_ARBITRUM);
        assertGt(address(f).code.length, 0);
        assertEq(f.description(), "HYPE / USD");
        assertEq(f.decimals(), 8);
        (, int256 answer,, uint256 updatedAt,) = f.latestRoundData();
        assertGt(answer, 0);
        assertLe(updatedAt, block.timestamp);
        assertLe(block.timestamp - updatedAt, Chains.HYPE_MAX_AGE, "fresh within the pin's age");
    }
}
