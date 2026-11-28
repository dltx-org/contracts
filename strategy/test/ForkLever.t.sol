// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {ForkSparkWorld} from "./fixtures/ForkSparkWorld.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {LeverCases} from "./fixtures/LeverCases.sol";
import {Chains} from "../script/Chains.sol";
import {Domains} from "./Helpers.sol";
import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {Hub} from "../src/Hub.sol";
import {StrategyConfig} from "../src/Types.sol";
import {DebtRoutes} from "../src/Types.sol";

/*
 * The key's LEVER on each launch pool (runs with the RPC urls): AAVE V3 on Arbitrum and on Ethereum on the
 * `DIRECT` route (a USDC debt), Spark on the `PSM` route (a USDS debt through Sky's wrapper, a 10 bp cap)
 * and on `DIRECT`. Each world funds its leg with 5,000 USDC; the cases are `LeverCases`'.
 */

/// The Ethereum worlds: a strategy beside its hub, the leg funded from the hub.
abstract contract LeverEthereumWorld is ForkAaveEthereumWorld, LeverCases {
    bool internal live;
    address internal hub;
    address internal leg;

    function _route() internal pure virtual returns (uint8 route, uint16 capBp);

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (uint8 route, uint16 cap) = _route();
        (hub, leg) = _besideStrategy(21, route, cap);
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
    }

    function _lk() internal pure override returns (address) {
        return key();
    }

    function _lleg() internal view override returns (address) {
        return leg;
    }

    function _lpool() internal view override returns (address) {
        return _legDeployment().pool;
    }

    function _lasset() internal pure override returns (address) {
        return WETH_E;
    }

    function _lusdc() internal pure override returns (address) {
        return USDC_E;
    }

    function _ldebtAsset() internal view override returns (address) {
        (uint8 route,) = _route();
        return route == DebtRoutes.PSM ? _legDeployment().usds : USDC_E;
    }

    function _lpsm() internal view override returns (address) {
        (uint8 route,) = _route();
        return route == DebtRoutes.PSM ? _legDeployment().psm : address(0);
    }

    function _llive() internal view override returns (bool) {
        return live;
    }
}

/// AAVE V3 on Ethereum, a USDC debt.
/// forge-config: default.evm_version = "cancun"
contract ForkLeverAaveEthereumTest is LeverEthereumWorld {
    function _route() internal pure override returns (uint8, uint16) {
        return (DebtRoutes.DIRECT, 0);
    }
}

/// Spark, beside its hub on Ethereum: the two routes.
abstract contract LeverSparkWorld is ForkSparkWorld, LeverEthereumWorld {
    function _ethereumBlock() internal view override(ForkWorld, ForkSparkWorld) returns (uint256) {
        return ForkSparkWorld._ethereumBlock();
    }

    function legType() internal pure override(ForkAaveEthereumWorld, ForkSparkWorld) returns (uint8) {
        return ForkSparkWorld.legType();
    }

    function _legDeployment()
        internal
        view
        override(ForkAaveEthereumWorld, ForkSparkWorld)
        returns (AaveDeployment memory)
    {
        return ForkSparkWorld._legDeployment();
    }

    function _longAToken() internal pure override(ForkAaveEthereumWorld, ForkSparkWorld) returns (address) {
        return ForkSparkWorld._longAToken();
    }
}

/// Spark on the `PSM` route: a USDS debt, its USDC bought back at the wrapper inside the callback.
/// forge-config: default.evm_version = "cancun"
contract ForkLeverSparkPsmTest is LeverSparkWorld {
    function _route() internal pure override returns (uint8, uint16) {
        return (DebtRoutes.PSM, 10);
    }
}

/// Spark on `DIRECT`: a USDC debt.
/// forge-config: default.evm_version = "cancun"
contract ForkLeverSparkDirectTest is LeverSparkWorld {
    function _route() internal pure override returns (uint8, uint16) {
        return (DebtRoutes.DIRECT, 0);
    }
}

/// AAVE V3 on Arbitrum, its hub on Ethereum: the leg created remotely, its run started, 5,000 USDC minted
/// to it.
/// forge-config: default.evm_version = "cancun"
contract ForkLeverArbitrumTest is ForkWorld, LeverCases {
    bool internal live;
    address internal hub;
    address internal aave;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
        if (!live) return;
        StrategyConfig memory config = _config(21);
        (hub, aave,) = _membersOf(config);
        _createRemote(config);
        _runFromHub(hub, aave, 1);
        _mintFromEthereum(hub, aave, 5_000e6);
    }

    function _lk() internal pure override returns (address) {
        return key();
    }

    function _lleg() internal view override returns (address) {
        return aave;
    }

    function _lpool() internal pure override returns (address) {
        return Chains.AAVE_ARBITRUM;
    }

    function _lasset() internal pure override returns (address) {
        return Chains.WETH_ARBITRUM;
    }

    function _lusdc() internal pure override returns (address) {
        return USDC_A;
    }

    function _ldebtAsset() internal pure override returns (address) {
        return USDC_A;
    }

    function _lpsm() internal pure override returns (address) {
        return address(0);
    }

    function _llive() internal view override returns (bool) {
        return live;
    }
}
