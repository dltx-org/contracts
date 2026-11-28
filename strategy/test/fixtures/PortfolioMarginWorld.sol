// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {ContractsWorld} from "./ContractsWorld.sol";
import {CoreState, MockCoreDepositWallet, MockCoreWriter, MockERC20, PrecompileStub} from "../mocks/Mocks.sol";
import {MockAggregator} from "../mocks/MockAggregator.sol";
import {MockTokenInfo} from "../mocks/MockTokenInfo.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {IHubFee, IHubOwner} from "../../src/interfaces/IHub.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {HyperliquidPortfolioMarginLeg} from "../../src/HyperliquidPortfolioMarginLeg.sol";
import {HyperliquidPortfolioMarginLegMargin} from "../../src/HyperliquidPortfolioMarginLegMargin.sol";
import {HyperliquidPortfolioMarginLegRoute} from "../../src/HyperliquidPortfolioMarginLegRoute.sol";
import {HyperliquidPortfolioMarginModules} from "../../src/HyperliquidPortfolioMarginLegState.sol";
import {HyperliquidPortfolioMarginLegUnwind} from "../../src/HyperliquidPortfolioMarginLegUnwind.sol";
import {PriceSource} from "../../src/lib/PriceSource.sol";
import {
    HubParams,
    MemberTypes,
    HyperliquidPortfolioMarginLegParams,
    HyperliquidPortfolioMarginSection,
    PricePin,
    Profile,
    Profiles,
    Section,
    StrategyConfig
} from "../../src/Types.sol";

/// A hub's end of its run, as the world calls it.
interface IEndRunPortfolioMargin {
    function endRun() external;
}

/*
 * The portfolio-margin leg's test world: HyperCore's precompiles answered by `CoreState` (and the token
 * info by `MockTokenInfo`), CoreWriter logging every action, Circle's deposit wallet. One strategy, the
 * real hub on Arbitrum (`hubP`) with one leg, `legP` on HyperEVM, on the HYPE perp (159, 10x, size
 * decimals 2) and the HYPE/USDC spot pair (107: HYPE, token 150, size decimals 2), created by the
 * builder on a HYPE profile of one pin.
 */
abstract contract PortfolioMarginWorld is ContractsWorld {
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    address internal constant CDW = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address internal constant TOKEN_INFO = 0x000000000000000000000000000000000000080C;
    uint64 internal constant GROUP = 1;
    uint32 internal constant PERP = 159;
    uint32 internal constant PAIR = 107;
    uint64 internal constant HYPE = 150;
    /// HYPE at $40 in the perp's price unit (10^-4 USD, size decimals 2)
    uint64 internal constant PX = 400_000;
    /// HYPE at $40 in the spot pair's price unit (10^-6 USD)
    uint64 internal constant SPOT_PX = 40_000_000;
    uint32 internal constant HYPE_MAX_AGE = 1 hours;
    /// The section's ceiling of the owner's short notional, USD x 1e6: $1,000,000
    uint64 internal constant NTL_CEIL = 1_000_000e6;
    /// The largest single order, in the perp's size units (0.01 HYPE): 80 HYPE
    uint64 internal constant MAX_ORDER_SZ = 8_000;

    CoreState internal core;
    MockTokenInfo internal tokens;
    LegOwner internal legOwner;
    MockAggregator internal hypeUsd; // the hub's price pin
    MockAggregator internal seqFeed; // Arbitrum's sequencer
    HubFee internal feeModule;
    HubUnwind internal unwindModule;
    HubOwner internal ownerModule;
    HubValue internal valueModule;
    Hub internal hubImpl;
    HyperliquidPortfolioMarginLegRoute internal portfolioMarginRoute;
    HyperliquidPortfolioMarginLegUnwind internal portfolioMarginUnwind;
    HyperliquidPortfolioMarginLegMargin internal portfolioMarginMargin;
    HyperliquidPortfolioMarginLeg internal portfolioMarginImpl;
    /// Strategies made so far, for each one's own salt.
    uint256 internal made;

    Hub internal hubP; // on Arbitrum: link legP
    HyperliquidPortfolioMarginLeg internal legP; // on HyperEVM: link hubP

    function setUp() public virtual override {
        super.setUp();
        vm.warp(1_800_000_000);
        vm.etch(CORE_WRITER, type(MockCoreWriter).runtimeCode);
        vm.etch(STATE, type(CoreState).runtimeCode);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            vm.etch(address(a), type(PrecompileStub).runtimeCode);
        }
        vm.etch(TOKEN_INFO, type(MockTokenInfo).runtimeCode);
        vm.etch(CDW, type(MockCoreDepositWallet).runtimeCode);
        core = CoreState(STATE);
        tokens = MockTokenInfo(TOKEN_INFO);
        core.setCoin(PERP, "HYPE");
        core.setOracle(PERP, PX, 2);
        core.setMark(PERP, PX);
        core.setMaxLeverage(PERP, 10);
        core.setSpotBase(PAIR, HYPE);
        core.setSpotPx(PAIR, SPOT_PX);
        tokens.setToken(HYPE, "HYPE", 2, 8);
        core.setL1Block(1_000);

        legOwner = new LegOwner();
        hypeUsd = new MockAggregator(8);
        seqFeed = new MockAggregator(0);
        seqFeed.setStatus(1, 0, block.timestamp - 2 hours);

        on(Domains.ARBITRUM);
        feeModule = new HubFee(USDC_ARBITRUM);
        unwindModule = new HubUnwind(USDC_ARBITRUM);
        ownerModule = new HubOwner(USDC_ARBITRUM);
        valueModule = new HubValue(USDC_ARBITRUM, address(seqFeed));
        hubImpl = new Hub(
            USDC_ARBITRUM,
            address(feeModule),
            address(feeModule).codehash,
            address(unwindModule),
            address(unwindModule).codehash,
            address(ownerModule),
            address(ownerModule).codehash,
            address(valueModule),
            address(valueModule).codehash
        );

        on(Domains.HYPEREVM);
        portfolioMarginRoute = new HyperliquidPortfolioMarginLegRoute(USDC_HYPEREVM);
        portfolioMarginUnwind = new HyperliquidPortfolioMarginLegUnwind(USDC_HYPEREVM);
        portfolioMarginMargin = new HyperliquidPortfolioMarginLegMargin(USDC_HYPEREVM);
        portfolioMarginImpl = new HyperliquidPortfolioMarginLeg(USDC_HYPEREVM, portfolioMarginModules(address(portfolioMarginRoute), address(portfolioMarginUnwind), address(portfolioMarginMargin)));

        on(Domains.ARBITRUM);
        Part[] memory parts = _kindOf(address(portfolioMarginImpl), portfolioMarginParamsBytes(portfolioMarginParams()));
        address[] memory created = _create(parts, _list(parts, portfolioMarginProfileOf(portfolioMarginSection()), bytes32(++made), RELEASE));
        (hubP, legP) = (Hub(created[0]), HyperliquidPortfolioMarginLeg(payable(created[1])));
        on(Domains.ARBITRUM);
        relayAll();
    }

    /// A real hub on Arbitrum booked the seed and started run 1 in group 0: group 0's key pays it back
    /// to the owner, the world takes it, and the run ends, so the strategy starts empty.
    function _emptyAfterCreate(address h) internal override {
        vm.prank(GROUP_KEY(0));
        IHubFee(h).payout(SEED);
        MockERC20(USDC_ARBITRUM).burn(OWNER, SEED);
        IEndRunPortfolioMargin(h).endRun();
    }

    function portfolioMarginModules(address rt, address u, address mg) internal view returns (HyperliquidPortfolioMarginModules memory) {
        return HyperliquidPortfolioMarginModules(rt, rt.codehash, u, u.codehash, mg, mg.codehash, address(legOwner), address(legOwner).codehash);
    }

    /// The leg's section: the HYPE perp and the HYPE/USDC spot pair as HyperCore lists them, a $1,000,000
    /// ceiling of the short notional and 80 HYPE the largest order.
    function portfolioMarginSection() internal pure returns (HyperliquidPortfolioMarginSection memory) {
        return HyperliquidPortfolioMarginSection(PERP, bytes32("HYPE"), 2, PAIR, HYPE, 2, NTL_CEIL, MAX_ORDER_SZ);
    }

    /// A HYPE profile of one pin (HYPE / USD on Arbitrum) whose one section is the leg's `s`, holding
    /// HYPE's id.
    function portfolioMarginProfileOf(HyperliquidPortfolioMarginSection memory s) internal view returns (Profile memory p) {
        p.underlying = bytes32("HYPE");
        p.pins[0] =
            PricePin(Profiles.assetOf("HYPE"), PriceSource.KIND_FEED, address(hypeUsd), address(0), HYPE_MAX_AGE);
        p.sections = new Section[](1);
        p.sections[0] = Section(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, Profiles.assetOf(s.perpCoin), abi.encode(s));
    }

    /// The owner's bounds: a 50 bp order bound, 15 bp reduce band, 20 bp growth band, 10 bp fast fee,
    /// 1 % fee budget, an 80 % ratio cap, a 10 % mismatch and a $500,000 short.
    function portfolioMarginParams() internal pure returns (HyperliquidPortfolioMarginLegParams memory p) {
        p.orderBoundBp = 50;
        p.reduceBoundBp = 15;
        p.growBoundBp = 20;
        p.fastFeeCapBp = 10;
        p.feeBudgetBp = 100;
        p.maxRatioBp = 8_000;
        p.maxMismatchBp = 1_000;
        p.maxShortNtl = 500_000e6;
    }

    function portfolioMarginParamsBytes(HyperliquidPortfolioMarginLegParams memory p) internal pure returns (bytes memory) {
        return abi.encode(p);
    }

    /// The hub on Arbitrum and the leg of `logic` on HyperEVM.
    function _kindOf(address logic, bytes memory params) internal view returns (Part[] memory parts) {
        parts = new Part[](2);
        parts[0] =
            part(MemberTypes.HUB, Domains.ARBITRUM, address(hubImpl), abi.encode(HubParams(10, 50, 2_000, false)));
        parts[1] = part(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, Domains.HYPEREVM, logic, params);
    }

    /// A portfolio-margin leg of `logic` created on HyperEVM on `p` and `params` (its hub listed, not
    /// created); reverts as the creation does.
    function makePortfolioMarginLeg(address logic, Profile memory p, bytes memory params) external returns (address leg) {
        Part[] memory parts = _kindOf(logic, params);
        StrategyConfig memory c = _list(parts, p, bytes32(++made), RELEASE);
        leg = _addresses(c, 2)[1];
        _createOn(Domains.HYPEREVM, c);
    }

    /// The owner funds the hub on Arbitrum in `GROUP`; its run reaches the leg.
    function _run() internal {
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(OWNER, 1_000e6);
        vm.prank(OWNER);
        MockERC20(USDC_ARBITRUM).approve(address(hubP), 1_000e6);
        vm.prank(OWNER);
        IHubOwner(address(hubP)).addCapital(1_000e6, GROUP);
        relayAll();
        _relayRun(address(hubP));
        on(Domains.HYPEREVM);
    }

    function _key() internal pure returns (address) {
        return GROUP_KEY(GROUP);
    }

    function _usdcP() internal pure returns (MockERC20) {
        return MockERC20(USDC_HYPEREVM);
    }
}
