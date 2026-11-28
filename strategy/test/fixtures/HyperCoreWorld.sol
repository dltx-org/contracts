// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {AaveWorld} from "./AaveWorld.sol";
import {CoreState, MockCoreDepositWallet, MockCoreWriter, MockERC20, PrecompileStub} from "../mocks/Mocks.sol";
import {Hub} from "../../src/Hub.sol";
import {HyperliquidLeg} from "../../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../../src/HyperliquidLegRoute.sol";
import {HyperliquidLegUnwind} from "../../src/HyperliquidLegUnwind.sol";
import {HyperliquidModules} from "../../src/HyperliquidLegState.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {
    Assets,
    HyperliquidLegParams,
    HyperliquidSection,
    MemberTypes,
    PricePin,
    Profile,
    Profiles,
    Sides,
    Section
} from "../../src/Types.sol";
import {PriceSource} from "../../src/lib/PriceSource.sol";

/*
 * The Hyperliquid leg's test world, beside the AAVE world: HyperCore's precompiles answered by
 * `CoreState`, CoreWriter logging every action, Circle's deposit wallet. One strategy, the real hub on
 * Ethereum (`hubH`) with one leg, `legH` on HyperEVM, the short on the ETH perp (index 1, 25x, size
 * decimals 4), created by the builder.
 */
abstract contract HyperCoreWorld is AaveWorld {
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    address internal constant CDW = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    uint32 internal constant PERP = 1;
    /// ETH at $2,500 in the perp's price unit (10^-2 USD, size decimals 4)
    uint64 internal constant PX = 250_000;
    /// $10,000 of account value: at 10x, a cap of $100,000
    int64 internal constant EQUITY = 10_000e6;
    /// One ETH size step (1e-4) in an order's 1e-8
    uint64 internal constant STEP = 10_000;
    uint16 internal constant ORDER_BP = 50;
    uint16 internal constant GROW_BP = 20;
    uint16 internal constant REDUCE_BP = 15;

    CoreState internal core;
    HyperliquidLegRoute internal route;
    HyperliquidLegUnwind internal hcUnwind;
    HyperliquidLegMargin internal hcMargin;
    HyperliquidLeg internal hcImpl;
    bytes32 internal hcProfile;

    Hub internal hubH; // on 0: link legH
    HyperliquidLeg internal legH; // on 19: link hubH

    function setUp() public virtual override {
        super.setUp();
        vm.etch(CORE_WRITER, type(MockCoreWriter).runtimeCode);
        vm.etch(STATE, type(CoreState).runtimeCode);
        for (uint160 a = 0x800; a <= 0x810; ++a) {
            vm.etch(address(a), type(PrecompileStub).runtimeCode);
        }
        vm.etch(CDW, type(MockCoreDepositWallet).runtimeCode);
        core = CoreState(STATE);
        core.setCoin(PERP, "ETH");
        core.setOracle(PERP, PX, 4);
        core.setMark(PERP, PX);
        core.setL1Block(1_000);

        on(Domains.HYPEREVM);
        route = new HyperliquidLegRoute(USDC_HYPEREVM);
        hcUnwind = new HyperliquidLegUnwind(USDC_HYPEREVM);
        hcMargin = new HyperliquidLegMargin(USDC_HYPEREVM);
        hcImpl = new HyperliquidLeg(USDC_HYPEREVM, hcModules(address(route), address(hcUnwind)));

        // the short on the ETH perp
        hcProfile = Profiles.entryId(abi.encode(hcProfileOf(hcSection())));
        on(Domains.ETHEREUM);
        Part[] memory parts =
            _kindOf(MemberTypes.HYPERCORE, Domains.HYPEREVM, address(hcImpl), hcParamsBytes(hcParams()));
        address[] memory members = _create(parts, _list(parts, hcProfileOf(hcSection()), bytes32(++made), RELEASE));
        (hubH, legH) = (Hub(members[0]), HyperliquidLeg(payable(members[1])));
        on(Domains.ETHEREUM);
        relayAll();
        core.setMargin(0, address(legH), EQUITY, 0, 0);
    }

    function hcModules(address rt, address u) internal view returns (HyperliquidModules memory) {
        return HyperliquidModules(
            rt,
            rt.codehash,
            u,
            u.codehash,
            address(hcMargin),
            address(hcMargin).codehash,
            address(legOwner),
            address(legOwner).codehash
        );
    }

    /// The short's section: the ETH perp, its coin and size decimals.
    function hcSection() internal pure returns (HyperliquidSection memory) {
        return HyperliquidSection(PERP, bytes32("ETH"), 4);
    }

    /// An ETH profile whose one section is the Hyperliquid leg's `s`, holding the perp's coin's id.
    function hcProfileOf(HyperliquidSection memory s) internal view returns (Profile memory p) {
        p.underlying = bytes32("ETH");
        p.pins[0] = PricePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd), address(0), ETH_MAX_AGE);
        p.sections = new Section[](1);
        p.sections[0] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(s.perpCoin), abi.encode(s));
    }

    /// A Hyperliquid leg of `logic` created on HyperEVM on `p` and `params`; reverts as the creation does.
    function makeHcLeg(address logic, Profile memory p, bytes memory params) external returns (address leg) {
        (, leg) = makeLeg(MemberTypes.HYPERCORE, Domains.HYPEREVM, logic, p, params);
    }

    /// Whether the owner opts in to the keyless referral: no, unless a test's world says so.
    function hcReferral() internal pure virtual returns (bool) {
        return false;
    }

    /// The owner's bounds: a 50 bp order bound, 10 bp fast fee, 1 % fee budget, the short at 10x, a 20 bp
    /// growth band and a 15 bp reduce band; the referral's opt-in as `hcReferral` says.
    function hcParams() internal view returns (HyperliquidLegParams memory p) {
        p.orderBoundBp = ORDER_BP;
        p.fastFeeCapBp = 10;
        p.feeBudgetBp = 100;
        p.side = Sides.SHORT;
        p.maxLeverageX100 = 1_000;
        p.growBoundBp = GROW_BP;
        p.reduceBoundBp = REDUCE_BP;
        p.hyperliquidReferral = hcReferral();
    }

    function hcParamsBytes(HyperliquidLegParams memory p) internal pure returns (bytes memory) {
        return abi.encode(p);
    }

    function mg(HyperliquidLeg l) internal pure returns (HyperliquidLegMargin) {
        return HyperliquidLegMargin(address(l));
    }

    function r(HyperliquidLeg l) internal pure returns (HyperliquidLegRoute) {
        return HyperliquidLegRoute(address(l));
    }

    /// A position of `szi` steps on the perp, DEX 0's notional at the mark.
    function _position(int64 szi, int64 equity) internal {
        core.setPosition(address(legH), uint16(PERP), szi);
        uint64 abs = uint64(szi < 0 ? -szi : szi);
        core.setMargin(0, address(legH), equity, 0, abs * core.mark(PERP));
    }

    function _lastOrder()
        internal
        view
        returns (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool ro, uint8 tif, uint128 cloid)
    {
        return MockCoreWriter(CORE_WRITER).lastOrder();
    }

    /// CoreWriter action `i`: its id and its fields.
    function _action(uint256 i) internal view returns (uint24 id, bytes memory body) {
        bytes memory d = MockCoreWriter(CORE_WRITER).action(i).data;
        id = uint24(uint8(d[1])) << 16 | uint24(uint8(d[2])) << 8 | uint24(uint8(d[3]));
        body = new bytes(d.length - 4);
        for (uint256 j; j < body.length; ++j) {
            body[j] = d[j + 4];
        }
    }

    /// A new stop of legH's run: the owner allows it, then its escape hatch stops it (the hatch leaves a
    /// leg revoked already as it is), the registry's group stopped for the call only.
    function _hatchHere() internal {
        on(Domains.HYPEREVM);
        (uint64 e,,,,,, uint64 stops) = legH.control();
        vm.prank(OWNER);
        LegOwner(address(legH)).allow(e, stops);
        reg.setStopped(GROUP, true);
        legH.stopStopped();
        reg.setStopped(GROUP, false);
    }

    function _count() internal view returns (uint256) {
        return MockCoreWriter(CORE_WRITER).count();
    }

    function _usdcH() internal pure returns (MockERC20) {
        return MockERC20(USDC_HYPEREVM);
    }
}
