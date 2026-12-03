// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Chains} from "../script/Chains.sol";
import {Domains} from "./Helpers.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {ForkSparkWorld} from "./fixtures/ForkSparkWorld.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {UnwindAtSizeCases} from "./fixtures/UnwindAtSizeCases.sol";
import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {AaveLegParams, DebtRoutes, MemberTypes, StrategyConfig} from "../src/Types.sol";

/*
 * The long AT SIZE on each launch market (runs with the RPC urls): a stopped leg holding $12M of WETH
 * at the Balanced distance, unwound step by step on the real pool under the halving rule and the
 * paired rule, with and without an arbitrageur (`UnwindAtSizeCases`). AAVE V3 on Arbitrum (its hub on
 * Ethereum, not forked: the leg created remotely, its run and its stop relayed to it), AAVE V3 on
 * Ethereum beside its hub on the `DIRECT` route, and Spark beside its hub on the `PSM` route (a USDS
 * debt). Each leg's health floor is set at 1.05, under the Balanced distance's health factor (1.14), so
 * the key may borrow to it; nothing in the unwind reads the floor.
 */

/// The leg's parameters: the floor at 1.05, the oracle bound at 100 bp, the set's first pool `pool`.
function atSizeParams(address pool, uint8 route, uint16 capBp) pure returns (bytes memory) {
    address[4] memory pools;
    pools[0] = pool;
    return abi.encode(AaveLegParams(1.05e18, 100, 100, 10, pools, route, capBp));
}

/// AAVE V3 on Arbitrum: the WETH / USDC 0.05% pool, a USDC debt.
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ForkArbitrumUnwindAtSizeTest is ForkWorld, UnwindAtSizeCases {
    bool internal live;
    address internal hub;
    address internal aave;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
        if (!live) return;
        Part[] memory parts = new Part[](3);
        parts[0] = Part(MemberTypes.HUB, Domains.ETHEREUM, _hubParams());
        parts[1] = Part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, atSizeParams(WETH_USDC_ARBITRUM, 0, 0));
        parts[2] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        StrategyConfig memory config = _list(parts, _profileE(), bytes32(uint256(71)));
        (hub, aave,) = _membersOf(config);
        _createRemote(config);
        _runFromHub(hub, aave, 1);
        _build();
        _stop();
    }

    function _stop() internal override {
        _stopFromHub(hub, aave, 1);
    }

    function _live() internal view override returns (bool) {
        return live;
    }

    function _leg() internal view override returns (address) {
        return aave;
    }

    function _aavePool() internal pure override returns (address) {
        return Chains.AAVE_ARBITRUM;
    }

    function _asset() internal pure override returns (address) {
        return Chains.WETH_ARBITRUM;
    }

    function _usdc() internal pure override returns (address) {
        return USDC_A;
    }

    function _debtAsset() internal pure override returns (address) {
        return USDC_A;
    }

    function _swapPool() internal pure override returns (address) {
        return WETH_USDC_ARBITRUM;
    }

    function _market() internal pure override returns (string memory) {
        return "aave-arbitrum";
    }

    function _asKey() internal pure override returns (address) {
        return key();
    }
}

/// The Ethereum worlds: the leg beside its hub, stopped by the owner at the hub.
abstract contract AtSizeEthereumWorld is ForkAaveEthereumWorld, UnwindAtSizeCases {
    bool internal live;
    address internal hub;
    address internal leg;

    function _route() internal pure virtual returns (uint8 route, uint16 capBp);

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (uint8 route, uint16 cap) = _route();
        Part[] memory parts = new Part[](3);
        parts[0] = Part(MemberTypes.HUB, Domains.ETHEREUM, _hubParams());
        parts[1] = Part(legType(), Domains.ETHEREUM, atSizeParams(_longPool(), route, cap));
        parts[2] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        StrategyConfig memory c = _list(parts, _longProfile(), bytes32(uint256(71)));
        hub = _create(c, CAPITAL);
        leg = _memberOf(c, 1);
        _build();
        _stop();
    }

    function _stop() internal override {
        vm.prank(OWNER());
        _ownerStop(hub);
    }

    function _live() internal view override returns (bool) {
        return live;
    }

    function _leg() internal view override returns (address) {
        return leg;
    }

    function _aavePool() internal view override returns (address) {
        return _legDeployment().pool;
    }

    function _asset() internal pure override returns (address) {
        return WETH_E;
    }

    function _usdc() internal pure override returns (address) {
        return USDC_E;
    }

    function _debtAsset() internal view override returns (address) {
        (uint8 route,) = _route();
        return route == DebtRoutes.PSM ? _legDeployment().usds : USDC_E;
    }

    function _swapPool() internal pure override returns (address) {
        return POOL_E;
    }

    function _asKey() internal pure override returns (address) {
        return key();
    }
}

/// AAVE V3 on Ethereum, a USDC debt.
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ForkAaveEthereumUnwindAtSizeTest is AtSizeEthereumWorld {
    function _route() internal pure override returns (uint8, uint16) {
        return (DebtRoutes.DIRECT, 0);
    }

    function _market() internal pure override returns (string memory) {
        return "aave-ethereum";
    }
}

/// Spark on the `PSM` route: a USDS debt, repaid through Sky's wrapper.
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ForkSparkUnwindAtSizeTest is ForkSparkWorld, AtSizeEthereumWorld {
    function _route() internal pure override returns (uint8, uint16) {
        return (DebtRoutes.PSM, 10);
    }

    function _market() internal pure override returns (string memory) {
        return "spark-psm";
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
