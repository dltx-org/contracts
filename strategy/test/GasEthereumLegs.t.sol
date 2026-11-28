// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {ForkSparkWorld} from "./fixtures/ForkSparkWorld.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {StrategyConfig} from "../src/Types.sol";

/*
 * The gas of the AAVE family leg's operations on its two Ethereum markets, each one external call (with
 * `--isolate`, its own transaction, cold storage included), written to `snapshots/strategy.json` (group
 * "strategy") beside the block's other rows and checked against it: the owner's one `create` of the
 * launch shape (the hub, the leg beside it, a Hyperliquid short), which makes and initialises the hub and
 * its Ethereum leg and funds the hub; the key's sale of USDC for WETH, the supply of it, a borrow of USDC
 * against it, and the leg's `status()` the hub reads. The hub sends the leg 5,000 USDC locally, as on the
 * fork tests. Needs Ethereum only.
 */
abstract contract EthereumLegGas is ForkAaveEthereumWorld {
    bool internal live;

    /// The rows' prefix: `aave_eth_` or `spark_`.
    function _prefix() internal pure virtual returns (string memory);

    function setUp() public {
        live = _open(Domains.ETHEREUM);
    }

    function _name(string memory name) internal {
        vm.snapshotGasLastCall("strategy", string.concat(_prefix(), name));
    }

    function test_gas_ethereumLeg() public {
        if (!live) vm.skip(true);
        StrategyConfig memory c = _launchConfig(3);
        address hub = _create(c, CAPITAL);
        _name("create_hub");
        address leg = _memberOf(c, 1);
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        (, uint256[4] memory received,) = AaveV3Leg(payable(leg)).counters();
        assertEq(received[0], 5_000e6, "the leg holds the hub's USDC");

        vm.prank(key());
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        _name("swap");
        uint256 weth = IERC20(WETH_E).balanceOf(leg);
        assertGt(weth, 0);
        vm.prank(key());
        AaveV3Leg(payable(leg)).supply(weth);
        _name("supply");
        vm.prank(key());
        IAaveLegUnwind(leg).borrow(2_000e6);
        _name("borrow");
        IAaveLegUnwind(leg).status();
        _name("status");
        assertLt(vm.lastCallGas().gasTotalUsed, 150_000, "status() fits the hub's read cap");
    }
}

/// forge-config: default.evm_version = "cancun"
contract StrategyGasAaveEthereumTest is EthereumLegGas {
    function _prefix() internal pure override returns (string memory) {
        return "aave_eth_";
    }
}

/// forge-config: default.evm_version = "cancun"
contract StrategyGasSparkTest is ForkSparkWorld, EthereumLegGas {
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
