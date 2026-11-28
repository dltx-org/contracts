// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {Chains} from "../../script/Chains.sol";
import {ForkWorld} from "./ForkWorld.sol";
import {AaveDeployment} from "../../src/AaveV3LegState.sol";
import {
    AaveSection,
    Assets,
    HyperliquidSection,
    MemberTypes,
    Profile,
    Profiles,
    Sides,
    Section,
    StrategyConfig
} from "../../src/Types.sol";

/*
 * The AAVE V3 family leg BESIDE the hub, on an Ethereum fork: the leg's Ethereum deployment
 * (`Chains.aaveEthereum`: member type 4, no sequencer, no rewards path, the USDS debt route through Sky's
 * PSM wrapper; its receiver placed for Ethereum's pool and that wrapper from its pinned creation code,
 * router SwapRouter02), all on Ethereum's real AAVE V3 pool, oracle and Uniswap V3 USDC / WETH 0.05 %
 * pool. The kind: the hub, the leg beside it and two Hyperliquid legs (so that a hub reads one leg on its
 * chain and two by their reports); the profile the long's market's (WETH unless a world names another)
 * and the matching perp. The owner's wallet creates each strategy funded with `CAPITAL`, its run 1 in
 * group `GROUP`.
 */
abstract contract ForkAaveEthereumWorld is ForkWorld {
    address internal constant WETH_E = Chains.WETH_ETHEREUM;
    address internal constant A_WETH_E = Chains.A_WETH_AAVE_ETHEREUM;
    address internal constant POOL_E = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640; // USDC / WETH 0.05 %
    /// What each strategy of this world is created with.
    uint256 internal constant CAPITAL = 5_000e6;

    /// The leg's member type, its deployment's.
    function legType() internal pure virtual returns (uint8) {
        return MemberTypes.AAVE_V3_ETHEREUM;
    }

    /// The leg's logic on this fork.
    function legImpl() internal view returns (address) {
        return logicOf[legType()];
    }

    /// The leg's deployment: Ethereum's AAVE V3.
    function _legDeployment() internal view virtual returns (AaveDeployment memory) {
        return Chains.aaveEthereum(_receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM));
    }

    /// The long's asset: WETH unless a world names another.
    function _longAsset() internal pure virtual returns (address) {
        return WETH_E;
    }

    /// The aToken of the profile's long on the leg's pool.
    function _longAToken() internal pure virtual returns (address) {
        return A_WETH_E;
    }

    /// The long's one pool: USDC / WETH 0.05 % unless a world names another.
    function _longPool() internal pure virtual returns (address) {
        return POOL_E;
    }

    /// The long's section on the leg's market: WETH unless a world names another.
    function _longSection() internal pure virtual returns (AaveSection memory) {
        return Chains.wethEthereum(_longAToken());
    }

    /// The profile: the long's section on the leg's market, the matching perp, the hub's pins.
    function _longProfile() internal pure virtual returns (Profile memory p) {
        bool btc = _longAsset() == Chains.WBTC_ETHEREUM;
        HyperliquidSection memory h = btc ? Chains.btcPerp() : Chains.ethPerp();
        p.underlying = btc ? bytes32("BTC") : bytes32("ETH");
        if (btc) p.pins = Chains.btcPins();
        else p.pins[0] = Chains.ethPin();
        p.sections = new Section[](2);
        p.sections[0] = Section(legType(), btc ? Assets.WBTC : Assets.ETH, abi.encode(_longSection()));
        p.sections[1] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(h.perpCoin), abi.encode(h));
    }

    /// The profile's registry id.
    function PW() internal pure returns (bytes32) {
        return Profiles.entryId(abi.encode(_longProfile()));
    }

    /// The strategy: the hub, the AAVE leg beside it, two Hyperliquid legs; listed.
    function _besideConfig(uint256 salt) internal returns (StrategyConfig memory) {
        return _besideConfig(salt, 0, 0);
    }

    /// The same strategy with its AAVE leg on debt route `route`, its conversions' bound `capBp`.
    function _besideConfig(uint256 salt, uint8 route, uint16 capBp) internal returns (StrategyConfig memory) {
        Part[] memory parts = new Part[](4);
        parts[0] = Part(MemberTypes.HUB, Domains.ETHEREUM, _hubParams());
        parts[1] = Part(legType(), Domains.ETHEREUM, _aaveParams(_onePool(_longPool()), route, capBp));
        parts[2] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        parts[3] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        return _list(parts, _longProfile(), bytes32(salt));
    }

    /// The launch shape on this market: the hub, the AAVE leg beside it, one Hyperliquid short; listed.
    function _launchConfig(uint256 salt) internal returns (StrategyConfig memory) {
        Part[] memory parts = new Part[](3);
        parts[0] = Part(MemberTypes.HUB, Domains.ETHEREUM, _hubParams());
        parts[1] = Part(legType(), Domains.ETHEREUM, _aaveParams(_onePool(_longPool()), 0, 0));
        parts[2] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        return _list(parts, _longProfile(), bytes32(salt));
    }

    /// The owner creates the beside strategy on `salt` funded with `CAPITAL`: its hub and its leg.
    function _besideStrategy(uint256 salt) internal returns (address hub, address leg) {
        return _besideStrategy(salt, 0, 0);
    }

    function _besideStrategy(uint256 salt, uint8 route, uint16 capBp) internal returns (address hub, address leg) {
        StrategyConfig memory c = _besideConfig(salt, route, capBp);
        hub = _create(c, CAPITAL);
        leg = _memberOf(c, 1);
    }
}
