// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {ForkSparkWorld} from "./fixtures/ForkSparkWorld.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {Chains} from "../script/Chains.sol";
import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegLever} from "../src/AaveV3LegLever.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveOracle} from "../src/interfaces/Protocols.sol";
import {StrategyConfig} from "../src/Types.sol";

interface IAddressesForLeverGas {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
}

/// The key's lever of 1 WETH at a 60 % loan-to-value on a fresh leg holding 5,000 USDC, one external call
/// (with `--isolate`, its own transaction, cold storage included), on a USDC debt.
library LeverGasFigures {
    function figures(address pool, address leg, address weth, address usdc)
        internal
        view
        returns (uint256 loan, uint256 maxIn)
    {
        IAaveOracle o =
            IAaveOracle(IAddressesForLeverGas(IAddressesForLeverGas(pool).ADDRESSES_PROVIDER()).getPriceOracle());
        uint256 value = 1 ether * o.getAssetPrice(weth) * 1e6 / (o.getAssetPrice(usdc) * 1e18);
        loan = value * 6_000 / 10_000;
        (, uint16 bound,,,) = AaveV3Leg(payable(leg)).limits();
        maxIn = value * 10_000 / (10_000 - bound) - 1;
    }
}

/*
 * The gas of the key's LEVER on each launch market, written to `snapshots/strategy.json` (group
 * "strategy") beside the block's other rows: `aave_lever` on Arbitrum's AAVE V3, `aave_eth_lever` on
 * Ethereum's, `spark_lever` on Spark. Each one lever, on the leg's first position.
 */
abstract contract EthereumLeverGas is ForkAaveEthereumWorld {
    bool internal live;

    function _prefix() internal pure virtual returns (string memory);

    function setUp() public {
        live = _open(Domains.ETHEREUM);
    }

    function test_gas_lever() public {
        if (!live) vm.skip(true);
        StrategyConfig memory c = _launchConfig(5);
        address hub = _create(c, CAPITAL);
        address leg = _memberOf(c, 1);
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        (uint256 loan, uint256 maxIn) = LeverGasFigures.figures(_legDeployment().pool, leg, WETH_E, USDC_E);
        vm.prank(key());
        AaveV3LegLever(leg).lever(0, 1 ether, loan, loan, maxIn);
        vm.snapshotGasLastCall("strategy", string.concat(_prefix(), "lever"));
    }
}

/// forge-config: default.evm_version = "cancun"
contract StrategyGasLeverAaveEthereumTest is EthereumLeverGas {
    function _prefix() internal pure override returns (string memory) {
        return "aave_eth_";
    }
}

/// forge-config: default.evm_version = "cancun"
contract StrategyGasLeverSparkTest is ForkSparkWorld, EthereumLeverGas {
    function _prefix() internal pure override returns (string memory) {
        return "spark_";
    }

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

/// Arbitrum's AAVE V3, its hub on Ethereum: the leg created remotely, its run started, 5,000 USDC minted to it.
/// forge-config: default.evm_version = "cancun"
contract StrategyGasLeverArbitrumTest is ForkWorld {
    bool internal live;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
    }

    function test_gas_lever() public {
        if (!live) vm.skip(true);
        StrategyConfig memory config = _config(22);
        (address hub, address aave,) = _membersOf(config);
        _createRemote(config);
        _runFromHub(hub, aave, 1);
        _mintFromEthereum(hub, aave, 5_000e6);
        (uint256 loan, uint256 maxIn) =
            LeverGasFigures.figures(Chains.AAVE_ARBITRUM, aave, Chains.WETH_ARBITRUM, USDC_A);
        vm.prank(key());
        AaveV3LegLever(aave).lever(0, 1 ether, loan, loan, maxIn);
        vm.snapshotGasLastCall("strategy", "aave_lever");
    }
}
