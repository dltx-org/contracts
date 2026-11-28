// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {ContractsWorld} from "./ContractsWorld.sol";
import {MockERC20, MockToken} from "../mocks/Mocks.sol";
import {MockAaveWorld, MockRewards, MockSwapPool} from "../mocks/MockAave.sol";
import {MockAggregator} from "../mocks/MockAggregator.sol";
import {AaveModules, AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveDeployment} from "../../src/AaveV3LegState.sol";
import {AaveV3LegMarket} from "../../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../../src/AaveV3LegReadings.sol";
import {AaveV3LegRewards} from "../../src/AaveV3LegRewards.sol";
import {AaveV3LegLever} from "../../src/AaveV3LegLever.sol";
import {AaveV3LegUnwindDebt} from "../../src/AaveV3LegUnwindDebt.sol";
import {AaveV3LegUnwindResidue} from "../../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../../src/Hub.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {IHubOwner} from "../../src/interfaces/IHub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {PriceSource} from "../../src/lib/PriceSource.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {
    AaveLegParams,
    AaveSection,
    Assets,
    HubParams,
    MemberTypes,
    PricePin,
    Profile,
    Profiles,
    Section,
    StrategyConfig
} from "../../src/Types.sol";

/// One AAVE V3 family market on one chain: AAVE, its tokens, two WETH / USDC pools, the leg's code.
struct Market {
    uint32 domain;
    address usdc;
    MockAaveWorld aave;
    MockToken weth;
    MockToken aWeth;
    MockToken aUsdc;
    MockToken vDebt;
    MockAggregator wethSource; // AAVE's source for WETH
    MockSwapPool pool; // WETH / USDC, 0.05 %: every leg's pool set's first
    MockSwapPool pool3; // WETH / USDC, 0.3 %: in no leg's set unless a test signs it
    AaveDeployment d;
    AaveV3LegMarket market;
    AaveV3LegUnwindResidue unwindResidue; // the unwind's steps
    AaveV3LegUnwindDebt unwindDebt; // the unwind's parts
    AaveV3LegReadings readings;
    AaveV3LegRewards rewards;
    AaveV3LegLever lever;
    AaveV3Leg impl;
    bytes32 profile;
}

/// A leg's report.
interface IReport {
    function report() external;
}

/*
 * The AAVE leg's test world: AAVE V3 on Ethereum (no sequencer, no rewards) and on Arbitrum (its
 * sequencer feed and the ARB rewards path), each with WETH at 2,500 USD on a 0.05 % WETH / USDC pool
 * (every leg's pool set, of one pool) and a 0.3 % one beside it.
 * Two strategies, each the real hub on Ethereum with one leg, created by the builder: `legE`, beside its
 * hub on Ethereum, and `legA`, on Arbitrum. Each market's profile has one section, its leg's.
 */
abstract contract AaveWorld is ContractsWorld {
    uint256 internal constant ETH_PRICE = 2_500e8;
    uint32 internal constant ETH_MAX_AGE = 1 hours;
    uint64 internal constant GROUP = 1;

    HubFee internal feeModule;
    HubUnwind internal unwindModule;
    HubOwner internal ownerModule;
    HubValue internal valueModule;
    Hub internal hubImpl;
    /// Strategies made so far, for each one's own salt.
    uint256 internal made;
    MockAggregator internal ethUsd; // the hub's price pin
    MockAggregator internal seqFeed; // Arbitrum's sequencer
    MockToken internal arb; // the reward
    MockToken internal aArb;
    MockSwapPool internal arbPool; // ARB / USDC, 0.3 %
    MockAggregator internal arbUsd; // the reward's feed
    MockRewards internal rewards; // AAVE's controller and Merkl's distributor
    LegOwner internal legOwner; // every leg's owner module, one code on every chain

    Market internal eth;
    Market internal arbm;

    Hub internal hubE; // on 0: link legE
    AaveV3Leg internal legE; // on 0: link hubE
    Hub internal hubA; // on 0: link legA
    AaveV3Leg internal legA; // on 3: link hubA

    uint64 internal rounds;

    function setUp() public virtual override {
        super.setUp();
        vm.warp(1_800_000_000);
        legOwner = new LegOwner();
        ethUsd = new MockAggregator(8);
        seqFeed = new MockAggregator(0);
        seqFeed.setStatus(1, 0, block.timestamp - 2 hours);
        on(Domains.ETHEREUM);
        feeModule = new HubFee(USDC_ETHEREUM);
        unwindModule = new HubUnwind(USDC_ETHEREUM);
        ownerModule = new HubOwner(USDC_ETHEREUM);
        valueModule = new HubValue(USDC_ETHEREUM, address(0));
        hubImpl = new Hub(
            USDC_ETHEREUM,
            address(feeModule),
            address(feeModule).codehash,
            address(unwindModule),
            address(unwindModule).codehash,
            address(ownerModule),
            address(ownerModule).codehash,
            address(valueModule),
            address(valueModule).codehash
        );

        _market(eth, Domains.ETHEREUM, USDC_ETHEREUM);
        eth.d = _deployment(eth, MemberTypes.AAVE_V3_ETHEREUM, address(0), false);
        _build(eth);

        on(Domains.ARBITRUM);
        _market(arbm, Domains.ARBITRUM, USDC_ARBITRUM);
        _rewardsPath();
        _prices(); // the reward's feed answers before its deployment is checked
        arbm.d = _deployment(arbm, MemberTypes.AAVE_V3_ARBITRUM, address(seqFeed), true);
        _build(arbm);

        eth.profile = Profiles.entryId(abi.encode(profileOf(eth, 30)));
        arbm.profile = Profiles.entryId(abi.encode(profileOf(arbm, 30)));

        on(Domains.ETHEREUM);
        (hubE, legE) = _pair(eth, profileOf(eth, 30), legParams(eth));
        (hubA, legA) = _pair(arbm, profileOf(arbm, 30), legParams(arbm));
        on(Domains.ETHEREUM);
        relayAll();
    }

    function _emptyAfterCreate(address h) internal override {
        _payBackSeed(h);
    }

    // ── building ─────────────────────────────────────────────────────────────────────────────────────

    function _market(Market storage m, uint32 d, address usdc) internal {
        m.domain = d;
        m.usdc = usdc;
        m.aave = new MockAaveWorld();
        // WETH at a fixed address, so the two markets keep both token orders whatever else is deployed:
        // below USDC on Ethereum (WETH is the pool's token0), above it on Arbitrum (token1)
        address weth = d == Domains.ETHEREUM
            ? address(0x00000000000000000000000000000000000e7E01)
            : address(0xfe7e00000000000000000000000000000000fE01);
        deployCodeTo("Mocks.sol:MockToken", abi.encode(uint8(18)), weth);
        m.weth = MockToken(weth);
        m.aWeth = new MockToken(18);
        m.aUsdc = new MockToken(6);
        m.vDebt = new MockToken(6);
        m.wethSource = new MockAggregator(8);
        m.pool = new MockSwapPool(address(m.weth), usdc, 500);
        m.pool3 = new MockSwapPool(address(m.weth), usdc, 3000);
        m.aave.setReserve(usdc, address(m.aUsdc), address(m.vDebt), m.aave.GOOD_CONFIG(), 12);
        m.aave.setReserve(address(m.weth), address(m.aWeth), address(0), m.aave.GOOD_CONFIG(), 4);
        m.aave.setUnit(usdc, 6);
        m.aave.setUnit(address(m.weth), 18);
        m.aave.setPrice(usdc, 1e8, address(0));
        m.aave.setPrice(address(m.weth), ETH_PRICE, address(m.wethSource));
        m.aave.setPool(address(m.weth), usdc, 500, address(m.pool));
        m.aave.setPool(address(m.weth), usdc, 3000, address(m.pool3));
        _atOracle(m, 0);
        _atOracle(m, m.pool3, 0);
    }

    function _rewardsPath() internal {
        arb = new MockToken(18);
        aArb = new MockToken(18);
        arbPool = new MockSwapPool(address(arb), USDC_ARBITRUM, 3000);
        arbUsd = new MockAggregator(8);
        rewards = new MockRewards();
        rewards.set(address(arb), 100e18);
        arbm.aave.setReserve(address(arb), address(aArb), address(0), arbm.aave.GOOD_CONFIG(), 7);
        arbm.aave.setUnit(address(arb), 18);
        arbm.aave.setPrice(address(arb), 0.5e8, address(arbUsd));
        _arbAtFeed(0);
    }

    /// The market's deployment: its member type, its AAVE, a 500 bp ceiling, its virtual
    /// accounting as a reserve's cash, and the rewards path when `withRewards`.
    function _deployment(Market storage m, uint8 memberType, address sequencer, bool withRewards)
        internal
        view
        returns (AaveDeployment memory d)
    {
        d.memberType = memberType;
        d.usdc = m.usdc;
        d.pool = address(m.aave);
        d.receiver = address(m.aave);
        d.sequencer = sequencer;
        d.maxOracleBoundBp = 500;
        d.virtualLiquidity = true;
        // pegged sources dated by their components on Ethereum, as its deployments are; none on Arbitrum
        d.pegToBaseMaxAge = sequencer == address(0) ? 70 minutes : 0;
        if (withRewards) {
            d.rewardsController = address(rewards);
            d.merklDistributor = address(rewards);
            d.rewardToken = address(arb);
            d.aRewardToken = address(aArb);
            d.rewardPool = address(arbPool);
            d.rewardFeed = address(arbUsd);
        }
    }

    /// The leg's code for the market's deployment: its six modules, then the implementation.
    function _build(Market storage m) internal {
        m.market = new AaveV3LegMarket(m.d);
        m.unwindResidue = new AaveV3LegUnwindResidue(m.d);
        m.unwindDebt = new AaveV3LegUnwindDebt(m.d);
        m.readings = new AaveV3LegReadings(m.d);
        m.rewards = new AaveV3LegRewards(m.d);
        m.lever = new AaveV3LegLever(m.d);
        m.impl = new AaveV3Leg(m.d, modulesOf(m));
    }

    /// The market's own modules, with every leg's owner module.
    function modulesOf(Market storage m) internal view returns (AaveModules memory) {
        return modulesOf(m.market, m.unwindDebt, m.unwindResidue, m.readings, m.rewards, m.lever);
    }

    function modulesOf(
        AaveV3LegMarket market,
        AaveV3LegUnwindDebt unwindDebt,
        AaveV3LegUnwindResidue unwindResidue,
        AaveV3LegReadings readings,
        AaveV3LegRewards rewardsModule,
        AaveV3LegLever leverModule
    ) internal view returns (AaveModules memory) {
        return AaveModules(
            address(market),
            address(market).codehash,
            address(unwindDebt),
            address(unwindDebt).codehash,
            address(unwindResidue),
            address(unwindResidue).codehash,
            address(readings),
            address(readings).codehash,
            address(rewardsModule),
            address(rewardsModule).codehash,
            address(legOwner),
            address(legOwner).codehash,
            address(leverModule),
            address(leverModule).codehash
        );
    }

    /// Six modules built from deployment `d`, with every leg's owner module.
    function modulesBuilt(AaveDeployment memory d) internal returns (AaveModules memory) {
        return modulesOf(
            new AaveV3LegMarket(d),
            new AaveV3LegUnwindDebt(d),
            new AaveV3LegUnwindResidue(d),
            new AaveV3LegReadings(d),
            new AaveV3LegRewards(d),
            new AaveV3LegLever(d)
        );
    }

    /// A leg's code for deployment `d`, with its own six modules built from `d`.
    function implOf(AaveDeployment memory d) internal returns (AaveV3Leg) {
        return new AaveV3Leg(d, modulesBuilt(d));
    }

    /// `m` with its module `i` (0 market, 1 unwind debt, 2 unwind residue, 3 readings, 4 rewards, 5 lever) and that
    /// module's hash taken from `from`.
    function withModule(AaveModules memory m, AaveModules memory from, uint256 i)
        internal
        pure
        returns (AaveModules memory out)
    {
        // a copy: `m` itself unchanged
        out = abi.decode(abi.encode(m), (AaveModules));
        if (i == 0) (out.market, out.marketHash) = (from.market, from.marketHash);
        else if (i == 1) (out.unwindDebt, out.unwindDebtHash) = (from.unwindDebt, from.unwindDebtHash);
        else if (i == 2) (out.unwindResidue, out.unwindResidueHash) = (from.unwindResidue, from.unwindResidueHash);
        else if (i == 3) (out.readings, out.readingsHash) = (from.readings, from.readingsHash);
        else if (i == 4) (out.rewards, out.rewardsHash) = (from.rewards, from.rewardsHash);
        else (out.lever, out.leverHash) = (from.lever, from.leverHash);
    }

    /// A leg's rewards module's functions, reached through the leg.
    function rw(AaveV3Leg l) internal pure returns (AaveV3LegRewards) {
        return AaveV3LegRewards(address(l));
    }

    /// The market's WETH section: WETH on its AAVE, its bound's floor `minBound`.
    function sectionOf(Market storage m, uint16 minBound) internal view returns (AaveSection memory s) {
        s.asset = address(m.weth);
        s.assetDecimals = 18;
        s.aAsset = address(m.aWeth);
        s.assetIsToken0 = address(m.weth) < m.usdc;
        s.minBoundBp = minBound;
        s.sourceMaxAge = 25 hours;
    }

    /// A WETH profile: one section, the market's leg's, holding ETH; the hub's pin ETH / USD.
    function profileWithSection(uint8 memberType, AaveSection memory s, bytes32 holding)
        internal
        view
        returns (Profile memory p)
    {
        p.underlying = bytes32("ETH");
        p.pins[0] = PricePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd), address(0), ETH_MAX_AGE);
        p.sections = new Section[](1);
        p.sections[0] = Section(memberType, holding, abi.encode(s));
    }

    /// The market's WETH profile (its section's bound floor `minBound`).
    function profileOf(Market storage m, uint16 minBound) internal view returns (Profile memory) {
        return profileWithSection(m.d.memberType, sectionOf(m, minBound), Assets.ETH);
    }

    /// The leg's parameters: a 1.2 floor, a 1 % bound, a 1 % loss budget, a 0.1 % fast fee cap, its pool
    /// set the 0.05 % pool alone.
    function legParams(Market storage m) internal view returns (bytes memory) {
        return abi.encode(AaveLegParams(1.2e18, 100, 100, 10, poolsOf(m.pool), 0, 0));
    }

    /// A pool set of one pool.
    function poolsOf(MockSwapPool a) internal pure returns (address[4] memory p) {
        p[0] = address(a);
    }

    /// A pool set of two pools, in that order.
    function poolsOf(MockSwapPool a, MockSwapPool b) internal pure returns (address[4] memory p) {
        (p[0], p[1]) = (address(a), address(b));
    }

    function _hubParams() internal pure returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 2_000, false));
    }

    // ── making strategies ────────────────────────────────────────────────────────────────────────────

    /// A hub and one leg of `logic` (member type `memberType` on chain `d`), on `p` and `params`.
    function _kindOf(uint8 memberType, uint32 d, address logic, bytes memory params)
        internal
        view
        returns (Part[] memory parts)
    {
        parts = new Part[](2);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), _hubParams());
        parts[1] = part(memberType, d, logic, params);
    }

    /// Lists a hub and a leg of `logic` and creates the leg on its chain (beside it the hub, on Ethereum);
    /// reverts as the creation does. Returns the hub's and the leg's addresses.
    function makeLeg(uint8 memberType, uint32 d, address logic, Profile memory p, bytes memory params)
        public
        returns (address hub, address leg)
    {
        Part[] memory parts = _kindOf(memberType, d, logic, params);
        StrategyConfig memory c = _list(parts, p, bytes32(++made), RELEASE);
        address[] memory members = _addresses(c, 2);
        (hub, leg) = (members[0], members[1]);
        if (d == Domains.ETHEREUM) _createHome(c);
        else _createOn(d, c);
    }

    /// A strategy of market `m`'s leg on `p` and `params`, every member created.
    function _pair(Market storage m, Profile memory p, bytes memory params) internal returns (Hub h, AaveV3Leg l) {
        Part[] memory parts = _kindOf(m.d.memberType, m.domain, address(m.impl), params);
        address[] memory members = _create(parts, _list(parts, p, bytes32(++made), RELEASE));
        (h, l) = (Hub(members[0]), AaveV3Leg(payable(members[1])));
    }

    /// The same as an external call (so that a test can expect its revert): the market's leg on
    /// Arbitrum when `onArbitrum`, else on Ethereum.
    function makeMarketLeg(bool onArbitrum, Profile memory p, bytes memory params) external returns (address leg) {
        Market storage m = onArbitrum ? arbm : eth;
        (, leg) = makeLeg(m.d.memberType, m.domain, address(m.impl), p, params);
    }

    /// A strategy beside its hub on Ethereum, its AAVE leg on parameters `params`.
    function _pairOnEthereum(bytes32, bytes memory params) internal returns (Hub h, AaveV3Leg l) {
        on(Domains.ETHEREUM);
        (h, l) = _pair(eth, profileOf(eth, 30), params);
    }

    // ── prices ───────────────────────────────────────────────────────────────────────────────────────

    /// A fresh round now on every feed: ETH / USD, AAVE's WETH sources, ARB / USD.
    function _prices() internal {
        ++rounds;
        ethUsd.push(ethUsd.id(1, rounds), int256(ETH_PRICE), vm.getBlockTimestamp());
        eth.wethSource.push(eth.wethSource.id(1, rounds), int256(ETH_PRICE), vm.getBlockTimestamp());
        arbm.wethSource.push(arbm.wethSource.id(1, rounds), int256(ETH_PRICE), vm.getBlockTimestamp());
        arbUsd.push(arbUsd.id(1, rounds), 0.5e8, vm.getBlockTimestamp());
    }

    /// The market's 0.05 % pool at AAVE's price less `offBp` (in WETH's price), filling at that price.
    function _atOracle(Market storage m, uint256 offBp) internal {
        _atOracle(m, m.pool, offBp);
    }

    /// One of the market's pools at AAVE's price less `offBp`, filling at that price.
    function _atOracle(Market storage m, MockSwapPool pool, uint256 offBp) internal {
        bool t0 = address(m.weth) < m.usdc;
        uint256 p = ETH_PRICE * (10_000 - offBp) / 10_000; // USD per WETH, 8 decimals
        // USDC units per WETH wei, 1e18: p · 1e6 / (1e8 · 1e18) · 1e18 = p / 100
        uint256 usdcPerWei = p * 1e6 / 1e8; // USDC units per whole WETH
        uint256 sellRate = usdcPerWei; // 1e18 wei in → usdcPerWei out, so per-wei rate × 1e18
        uint256 buyRate = 1e18 * 1e18 / usdcPerWei; // per USDC unit in, wei out × 1e18
        uint160 sqrtP = _limit(m, p, 0);
        if (t0) pool.set(sqrtP, sellRate, buyRate);
        else pool.set(sqrtP, buyRate, sellRate);
    }

    /// ARB's pool at its feed's price less `offBp`.
    function _arbAtFeed(uint256 offBp) internal {
        bool t0 = address(arb) < USDC_ARBITRUM;
        uint256 p = 0.5e8 * (10_000 - offBp) / 10_000;
        uint256 sellRate = p * 1e6 / 1e8;
        uint256 buyRate = 1e18 * 1e18 / sellRate;
        uint160 sqrtP = _sqrtFor(p, 18, t0);
        if (t0) arbPool.set(sqrtP, sellRate, buyRate);
        else arbPool.set(sqrtP, buyRate, sellRate);
    }

    function _limit(Market storage m, uint256 p, uint256 bandBp) internal view returns (uint160) {
        return _sqrtFor(p * (10_000 - bandBp) / 10_000, 18, address(m.weth) < m.usdc);
    }

    /// A pool's `sqrtPriceX96` for a token worth `p` USD (8 decimals) against USDC.
    function _sqrtFor(uint256 p, uint256 decimals, bool tokenIs0) internal pure returns (uint160) {
        // raw price: USDC units per token unit = p · 1e6 / (1e8 · 10^decimals)
        uint256 x = _sqrt(p * 1e6 * (1 << 96) / (1e8 * 10 ** decimals) * (1 << 96));
        return uint160(tokenIs0 ? x : (uint256(1) << 192) / x);
    }

    function _sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                (z, x) = (x, (y / x + x) / 2);
            }
        } else if (y != 0) {
            z = 1;
        }
    }

    // ── driving ──────────────────────────────────────────────────────────────────────────────────────

    /// The owner adds capital to `hub` in GROUP: its run starts and its leg records the owner's run.
    function _run(Hub hub) internal {
        on(Domains.ETHEREUM);
        MockERC20(USDC_ETHEREUM).mint(OWNER, 1_000e6);
        vm.prank(OWNER);
        MockERC20(USDC_ETHEREUM).approve(address(hub), 1_000e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(1_000e6, GROUP);
        relayAll();
        _relayRun(address(hub));
    }

    /// Ethereum's WETH profile naming `rate` and `base` as its pegged source's feeds.
    function _peggedProfile(address rate, address base) internal view returns (bytes32 id, Profile memory p) {
        AaveSection memory s = sectionOf(eth, 30);
        (s.assetToPeg, s.pegToBase) = (rate, base);
        p = profileWithSection(MemberTypes.AAVE_V3_ETHEREUM, s, Assets.ETH);
        id = Profiles.entryId(abi.encode(p));
    }

    /// AAVE prices Ethereum's WETH at ETH_PRICE through `source`, and the Ethereum pair is made anew on
    /// the profile naming `rate` and `base` as that source's feeds (a strategy's profile is fixed at its
    /// creation): `hubE` and `legE` are the new pair, its leg holding the WETH the old one held, its run
    /// started if the old one's was.
    function _peggedE(address source, address rate, address base) internal returns (bytes32 id) {
        on(Domains.ETHEREUM);
        Profile memory p;
        (id, p) = _peggedProfile(rate, base);
        eth.aave.setPrice(address(eth.weth), ETH_PRICE, source);
        uint256 held = eth.weth.balanceOf(address(legE));
        (uint64 e,,) = hubE.runState();
        (hubE, legE) = _pair(eth, p, legParams(eth));
        relayAll();
        if (held != 0) eth.weth.mint(address(legE), held);
        if (e != 0) _run(hubE);
    }

    /// Lists `p` as a PROFILE entry on Ethereum's registry; its id.
    function _listProfile(Profile memory p) internal returns (bytes32 id) {
        return _list(registryOf[Domains.ETHEREUM], 3, bytes32(0), abi.encode(p));
    }

    /// Leg `l`'s report, by the key of the run it records.
    function _keyReport(address l) internal {
        (, uint64 g,,,,,) = MemberBase(l).control();
        vm.prank(GROUP_KEY(g));
        IReport(l).report();
    }

    function _key() internal pure returns (address) {
        return GROUP_KEY(GROUP);
    }
}
