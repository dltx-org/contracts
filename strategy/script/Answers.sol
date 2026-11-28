// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Chains} from "./Chains.sol";
import {AaveReserveData} from "../src/interfaces/Protocols.sol";

/*
 * What AAVE V3 on Arbitrum, its receiver and its rewards path answer the AAVE leg's constructor, at
 * every address the constructor reads. The leg's code carries those answers (AAVE's oracle, USDC's
 * aToken and debt token, ARB's decimals, its pool's token order and fee tier), so its code hash follows
 * from them. Placed only in a state that is thrown away, to measure that hash on any chain; a
 * deployment on Arbitrum then checks the real code against it.
 */
contract ArbitrumAnswers {
    function ADDRESSES_PROVIDER() external pure returns (address) {
        return Chains.AAVE_ARBITRUM_PROVIDER;
    }

    function getPriceOracle() external pure returns (address) {
        return Chains.AAVE_ARBITRUM_ORACLE;
    }

    function getReserveData(address asset) external pure returns (AaveReserveData memory r) {
        if (asset == Chains.USDC_ARBITRUM) {
            r.aTokenAddress = Chains.A_USDC_ARBITRUM;
            r.variableDebtTokenAddress = Chains.VDEBT_USDC_ARBITRUM;
        } else if (asset == Chains.ARB) {
            r.aTokenAddress = Chains.A_ARB;
            r.id = Chains.ARB_RESERVE_ID;
        }
    }

    function getReserveAddressById(uint16 id) external pure returns (address) {
        return id == Chains.ARB_RESERVE_ID ? Chains.ARB : address(0);
    }

    function getVirtualUnderlyingBalance(address) external pure returns (uint128) {
        return 1;
    }

    function POOL() external pure returns (address) {
        return Chains.AAVE_ARBITRUM;
    }

    function PSM() external pure returns (address) {
        return address(0);
    }

    function decimals() external view returns (uint8) {
        return address(this) == Chains.ARB_USD ? 8 : 18;
    }

    function token0() external pure returns (address) {
        return Chains.ARB;
    }

    function token1() external pure returns (address) {
        return Chains.USDC_ARBITRUM;
    }

    function fee() external pure returns (uint24) {
        return 3000;
    }

    function latestRoundData() external pure returns (uint80, int256, uint256, uint256, uint80) {
        return (1, 1e8, 0, 0, 1);
    }
}

/*
 * What AAVE V3 or Spark on Ethereum, their receivers and Sky's PSM wrapper answer the AAVE leg's
 * constructor, at every address it reads: the leg's code carries those answers (AAVE's oracle, USDC's
 * aToken and debt token, USDS's debt token), so its code hash follows from them. Placed only in a state
 * that is thrown away, to measure that hash on any chain; a deployment on Ethereum then checks the real
 * code against it. One concrete contract per market, naming its facts.
 */
abstract contract EthereumAnswers {
    function _pool() internal pure virtual returns (address);
    function _provider() internal pure virtual returns (address);
    function _oracle() internal pure virtual returns (address);
    function _aUsdc() internal pure virtual returns (address);
    function _vDebtUsdc() internal pure virtual returns (address);
    function _vDebtUsds() internal pure virtual returns (address);
    function _usdsId() internal pure virtual returns (uint16);
    /// The pool keeps virtual accounting: it answers a reserve's cash.
    function _virtual() internal pure virtual returns (bool);

    function ADDRESSES_PROVIDER() external pure returns (address) {
        return _provider();
    }

    function getPriceOracle() external pure returns (address) {
        return _oracle();
    }

    function getReserveData(address asset) external pure returns (AaveReserveData memory r) {
        if (asset == Chains.USDC_ETHEREUM) {
            r.aTokenAddress = _aUsdc();
            r.variableDebtTokenAddress = _vDebtUsdc();
        } else if (asset == Chains.USDS_ETHEREUM) {
            r.variableDebtTokenAddress = _vDebtUsds();
            r.id = _usdsId();
        }
    }

    function getReserveAddressById(uint16 id) external pure returns (address) {
        return id == _usdsId() ? Chains.USDS_ETHEREUM : address(0);
    }

    function getVirtualUnderlyingBalance(address) external pure returns (uint128) {
        require(_virtual(), "no virtual accounting");
        return 1;
    }

    // the receiver's pins
    function POOL() external pure returns (address) {
        return _pool();
    }

    function PSM() external pure returns (address) {
        return Chains.USDS_PSM;
    }

    // Sky's PSM wrapper
    function gem() external pure returns (address) {
        return Chains.USDC_ETHEREUM;
    }

    function usds() external pure returns (address) {
        return Chains.USDS_ETHEREUM;
    }

    function to18ConversionFactor() external pure returns (uint256) {
        return 1e12;
    }
}

contract AaveEthereumAnswers is EthereumAnswers {
    function _pool() internal pure override returns (address) {
        return Chains.AAVE_ETHEREUM;
    }

    function _provider() internal pure override returns (address) {
        return Chains.AAVE_ETHEREUM_PROVIDER;
    }

    function _oracle() internal pure override returns (address) {
        return Chains.AAVE_ETHEREUM_ORACLE;
    }

    function _aUsdc() internal pure override returns (address) {
        return Chains.A_USDC_AAVE_ETHEREUM;
    }

    function _vDebtUsdc() internal pure override returns (address) {
        return Chains.VDEBT_USDC_AAVE_ETHEREUM;
    }

    function _vDebtUsds() internal pure override returns (address) {
        return Chains.VDEBT_USDS_AAVE_ETHEREUM;
    }

    function _usdsId() internal pure override returns (uint16) {
        return Chains.USDS_RESERVE_ID_AAVE_ETHEREUM;
    }

    function _virtual() internal pure override returns (bool) {
        return true;
    }
}

contract SparkAnswers is EthereumAnswers {
    function _pool() internal pure override returns (address) {
        return Chains.SPARK_ETHEREUM;
    }

    function _provider() internal pure override returns (address) {
        return Chains.SPARK_PROVIDER;
    }

    function _oracle() internal pure override returns (address) {
        return Chains.SPARK_ORACLE;
    }

    function _aUsdc() internal pure override returns (address) {
        return Chains.A_USDC_SPARK;
    }

    function _vDebtUsdc() internal pure override returns (address) {
        return Chains.VDEBT_USDC_SPARK;
    }

    function _vDebtUsds() internal pure override returns (address) {
        return Chains.VDEBT_USDS_SPARK;
    }

    function _usdsId() internal pure override returns (uint16) {
        return Chains.USDS_RESERVE_ID_SPARK;
    }

    function _virtual() internal pure override returns (bool) {
        return false;
    }
}
