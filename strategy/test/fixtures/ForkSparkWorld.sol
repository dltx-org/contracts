// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Chains} from "../../script/Chains.sol";
import {ForkAaveEthereumWorld} from "./ForkAaveEthereumWorld.sol";
import {AaveDeployment} from "../../src/AaveV3LegState.sol";
import {MemberTypes} from "../../src/Types.sol";

interface ISparkOracleRead {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
    function getSourceOfAsset(address asset) external view returns (address);
}

interface IRoundsRead {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80);
}

/*
 * The AAVE V3 family leg BESIDE the hub on Spark's pool, an AAVE V3.0 fork on Ethereum (no virtual
 * accounting: a reserve's cash is the underlying its aToken holds), at Ethereum block 26,394,000. The
 * world is Ethereum AAVE's beside world with Spark's leg (member type 5, no sequencer, no rewards path,
 * `virtualLiquidity` false, the USDS debt route through Sky's PSM wrapper; its repay-with-collateral
 * receiver placed for Spark's pool and that wrapper from the same pinned code, router SwapRouter02), and
 * WETH on Spark (spWETH). The pool set is the Uniswap V3 USDC / WETH 0.05 % pool.
 *
 * Spark's oracle source for WETH (an aggregate of Chronicle, Chainlink and RedStone) answers
 * `latestRoundData` (round 1, `updatedAt` now) and reverts `getRoundData`: the leg's latest reads take
 * everything from `latestRoundData`, so the fixture reads the real source.
 */
abstract contract ForkSparkWorld is ForkAaveEthereumWorld {
    uint256 internal constant SPARK_BLOCK = 26_394_000;
    address internal constant SPARK_POOL = Chains.SPARK_ETHEREUM;
    address internal constant SP_WETH = Chains.SP_WETH;

    /// Block 26,394,000, or `ETHEREUM_FORK_BLOCK` when a node that cannot serve it is all there is.
    function _ethereumBlock() internal view virtual override returns (uint256) {
        return vm.envOr("ETHEREUM_FORK_BLOCK", SPARK_BLOCK);
    }

    function legType() internal pure virtual override returns (uint8) {
        return MemberTypes.SPARK_ETHEREUM;
    }

    /// Spark's deployment (member type 5, its pool, the receiver built for it, a reserve's cash as the
    /// underlying its aToken holds).
    function _legDeployment() internal view virtual override returns (AaveDeployment memory d) {
        d = Chains.sparkEthereum(_receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM));
    }

    function _longAToken() internal pure virtual override returns (address) {
        return SP_WETH;
    }

    /// Spark's oracle source for WETH.
    function _wethSource() internal view returns (address) {
        address o = ISparkOracleRead(ISparkOracleRead(SPARK_POOL).ADDRESSES_PROVIDER()).getPriceOracle();
        return ISparkOracleRead(o).getSourceOfAsset(WETH_E);
    }
}
