// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {
    Assets,
    AaveSection,
    HyperliquidSection,
    MemberTypes,
    HyperliquidPortfolioMarginSection,
    PricePin,
    Profile,
    Profiles,
    Section
} from "../src/Types.sol";
import {PriceSource} from "../src/lib/PriceSource.sol";

/// The facts of the chains the strategy block runs on, as its constructors take or read them.
library Chains {
    address internal constant USDC_ETHEREUM = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDC_ARBITRUM = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant USDC_HYPEREVM = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;

    // AAVE V3 on Arbitrum, its repay-with-collateral receiver and its sequencer feed
    address internal constant AAVE_ARBITRUM = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
    address internal constant RECEIVER_ARBITRUM = 0x11b392AAa2B6a3f3a9043e9f44f20b1A4599f924;
    address internal constant SEQUENCER_ARBITRUM = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;
    /// The widest bound an owner may sign on Arbitrum's market, bp (the leg's ceiling).
    uint16 internal constant MAX_BOUND_ARBITRUM_BP = 500;

    // Arbitrum's rewards path: AAVE's RewardsController, Merkl's distributor, ARB and its aToken, the
    // Uniswap V3 ARB / USDC pool (0.3 %) and Chainlink ARB / USD
    address internal constant REWARDS_CONTROLLER = 0x929EC64c34a17401F460460D4B9390518E5B473e;
    address internal constant MERKL_DISTRIBUTOR = 0x3Ef3D8bA38EBe18DB133cEc108f4D14CE00Dd9Ae;
    address internal constant ARB = 0x912CE59144191C1204E64559FE8253a0e49E6548;
    address internal constant A_ARB = 0x6533afac2E7BCCB20dca161449A13A32D391fb00;
    address internal constant ARB_POOL = 0xaEBDcA1Bc8d89177EbE2308d62af5e74885DcCc3;
    address internal constant ARB_USD = 0xb2A824043730FE05F3DA2efaFa1CBbe83fa548D6;

    // What Arbitrum's AAVE answers the leg's constructor: the pool's addresses provider and price oracle,
    // USDC's aToken and variable debt token, ARB's reserve id.
    address internal constant AAVE_ARBITRUM_PROVIDER = 0xa97684ead0e402dC232d5A977953DF7ECBaB3CDb;
    address internal constant AAVE_ARBITRUM_ORACLE = 0xb56c2F0B653B2e0b10C9b928C8580Ac5Df02C7C7;
    address internal constant A_USDC_ARBITRUM = 0x724dc807b04555b71ed48a6896b6F41593b8C637;
    address internal constant VDEBT_USDC_ARBITRUM = 0xf611aEb5013fD2c0511c9CD55c7dc5C1140741A6;
    uint16 internal constant ARB_RESERVE_ID = 14;

    // AAVE V3 on Ethereum and Spark, the family leg's two Ethereum deployments
    address internal constant AAVE_ETHEREUM = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address internal constant SPARK_ETHEREUM = 0xC13e21B648A5Ee794902342038FF3aDAB66BE987;
    /// The widest bound an owner may sign on either Ethereum market, bp.
    uint16 internal constant MAX_BOUND_ETHEREUM_BP = 100;
    /// The oldest a pegged source's USD component may be on either Ethereum market, seconds.
    uint32 internal constant PEG_TO_BASE_MAX_AGE_ETHEREUM = 70 minutes;

    // What AAVE V3 and Spark on Ethereum answer the leg's constructor: the pool's addresses provider and
    // price oracle, USDC's aToken and variable debt token, USDS's variable debt token and reserve id
    address internal constant AAVE_ETHEREUM_PROVIDER = 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e;
    address internal constant AAVE_ETHEREUM_ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    address internal constant A_USDC_AAVE_ETHEREUM = 0x98C23E9d8f34FEFb1B7BD6a91B7FF122F4e16F5c;
    address internal constant VDEBT_USDC_AAVE_ETHEREUM = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;
    address internal constant VDEBT_USDS_AAVE_ETHEREUM = 0x490E0E6255bF65b43E2e02F7acB783c5e04572Ff;
    uint16 internal constant USDS_RESERVE_ID_AAVE_ETHEREUM = 35;
    address internal constant SPARK_PROVIDER = 0x02C3eA4e34C0cBd694D2adFa2c690EECbC1793eE;
    address internal constant SPARK_ORACLE = 0x8105f69D9C41644c6A0803fDA7D03Aa70996cFD9;
    address internal constant A_USDC_SPARK = 0x377C3bd93f2a2984E1E7bE6A5C22c525eD4A4815;
    address internal constant VDEBT_USDC_SPARK = 0x7B70D04099CB9cfb1Db7B6820baDAfB4C5C70A67;
    address internal constant VDEBT_USDS_SPARK = 0x8c147debea24Fb98ade8dDa4bf142992928b449e;
    uint16 internal constant USDS_RESERVE_ID_SPARK = 12;

    // The USDS debt route on Ethereum: USDS and Sky's PSM wrapper, which the Ethereum receivers pin
    address internal constant USDS_ETHEREUM = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address internal constant USDS_PSM = 0xA188EEC8F81263234dA3622A406892F3D630f98c;

    /// Uniswap's SwapRouter02, at one address on Ethereum and Arbitrum: the receiver's router.
    address internal constant SWAP_ROUTER_02 = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    /// The receiver's salt through the deterministic deployer.
    bytes32 internal constant RECEIVER_SALT = keccak256("dltx.repay-with-collateral");
    /// The canonical deterministic deployer, on every chain the block runs on.
    address internal constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    /// Its runtime code, the same on every chain.
    bytes internal constant DEPLOYER_RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";

    // The assets and feeds of the launch profiles
    address internal constant WETH_ARBITRUM = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant A_WETH_ARBITRUM = 0xe50fA9b3c56FfB159cB0FCA61F5c9D750e8128c8;
    address internal constant WBTC_ARBITRUM = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant A_WBTC_ARBITRUM = 0x078f358208685046a11C85e8ad32895DED33A249;
    address internal constant WBTC_BTC_ARBITRUM = 0x0017abAc5b6f291F9164e35B1234CA1D697f9CF4;
    /// Chainlink on Arbitrum One: ETH / USD and BTC / USD, the Arbitrum hub's pins.
    address internal constant ETH_USD_ARBITRUM = 0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612;
    address internal constant BTC_USD_ARBITRUM = 0x6ce185860a4963106506C203335A2910413708e9;
    address internal constant WETH_ETHEREUM = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant A_WETH_AAVE_ETHEREUM = 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8;
    address internal constant SP_WETH = 0x59cD1C87501baa753d0B5B5Ab5D8416A45cD71DB;
    address internal constant WBTC_ETHEREUM = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant A_WBTC_AAVE_ETHEREUM = 0x5Ee5bf7ae06D1Be5997A1A72006FE6C607eC6DE8;
    address internal constant SP_WBTC = 0x4197ba364AE6698015AE5c1468f54087602715b2;
    /// Chainlink on Ethereum: ETH / USD, BTC / USD (Spark's adapter's base and the hub's pin), WBTC / BTC,
    /// and the BTC / USD AAVE's adapter names.
    address internal constant ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    address internal constant BTC_USD = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
    address internal constant WBTC_BTC = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
    address internal constant AAVE_BTC_USD = 0xb41E773f507F7a7EA890b1afB7d2b660c30C8B0A;

    uint32 internal constant ETH_PERP = 1;
    uint32 internal constant BTC_PERP = 0;

    // ── the deployments ──────────────────────────────────────────────────────────────────────────────

    /// The AAVE V3 leg's deployment on Arbitrum: member type 2, the sequencer feed, the rewards path, the
    /// pool's virtual accounting as a reserve's cash.
    function aaveArbitrum() internal pure returns (AaveDeployment memory d) {
        d.memberType = MemberTypes.AAVE_V3_ARBITRUM;
        d.usdc = USDC_ARBITRUM;
        d.pool = AAVE_ARBITRUM;
        d.receiver = RECEIVER_ARBITRUM;
        d.sequencer = SEQUENCER_ARBITRUM;
        d.maxOracleBoundBp = MAX_BOUND_ARBITRUM_BP;
        d.rewardsController = REWARDS_CONTROLLER;
        d.merklDistributor = MERKL_DISTRIBUTOR;
        d.rewardToken = ARB;
        d.aRewardToken = A_ARB;
        d.rewardPool = ARB_POOL;
        d.rewardFeed = ARB_USD;
        d.virtualLiquidity = true;
    }

    /// The same leg's deployment on Ethereum's AAVE V3 (member type 4: no sequencer, no rewards path, the
    /// USDS debt route through Sky's PSM wrapper, a pegged source's USD component within 70 minutes), with
    /// `receiver` built for that pool and wrapper.
    function aaveEthereum(address receiver) internal pure returns (AaveDeployment memory d) {
        d.memberType = MemberTypes.AAVE_V3_ETHEREUM;
        d.usdc = USDC_ETHEREUM;
        d.pool = AAVE_ETHEREUM;
        d.receiver = receiver;
        d.maxOracleBoundBp = MAX_BOUND_ETHEREUM_BP;
        d.virtualLiquidity = true;
        d.usds = USDS_ETHEREUM;
        d.psm = USDS_PSM;
        d.pegToBaseMaxAge = PEG_TO_BASE_MAX_AGE_ETHEREUM;
    }

    /// The same leg's deployment on Spark's pool (member type 5), an AAVE V3.0 fork: no virtual accounting,
    /// so a reserve's cash is the underlying its aToken holds; otherwise as Ethereum's AAVE.
    function sparkEthereum(address receiver) internal pure returns (AaveDeployment memory d) {
        d = aaveEthereum(receiver);
        d.memberType = MemberTypes.SPARK_ETHEREUM;
        d.pool = SPARK_ETHEREUM;
        d.virtualLiquidity = false;
    }

    // ── the launch profiles' parts ───────────────────────────────────────────────────────────────────

    /// The Ethereum hub's ETH pin: Chainlink ETH / USD on Ethereum, its 1 h heartbeat.
    function ethPin() internal pure returns (PricePin memory) {
        return PricePin(Assets.ETH, PriceSource.KIND_FEED, ETH_USD, address(0), 3600);
    }

    /// The Ethereum hub's BTC pins: Chainlink BTC / USD, and WBTC / BTC × BTC / USD, on Ethereum.
    function btcPins() internal pure returns (PricePin[2] memory p) {
        p[0] = PricePin(Assets.BTC, PriceSource.KIND_FEED, BTC_USD, address(0), 4200);
        p[1] = PricePin(Assets.WBTC, PriceSource.KIND_COMPOSITE, WBTC_BTC, BTC_USD, 90_000);
    }

    /// The Arbitrum hub's ETH pin: Chainlink ETH / USD on Arbitrum One, its 1,755 s heartbeat + 10 minutes.
    function ethPinArbitrum() internal pure returns (PricePin memory) {
        return PricePin(Assets.ETH, PriceSource.KIND_FEED, ETH_USD_ARBITRUM, address(0), 2355);
    }

    /// The Arbitrum hub's BTC pins, on Arbitrum One: Chainlink BTC / USD (its 1,755 s heartbeat + 10
    /// minutes), and WBTC / BTC × BTC / USD (the slower feed's 24 h heartbeat + 1 h).
    function btcPinsArbitrum() internal pure returns (PricePin[2] memory p) {
        p[0] = PricePin(Assets.BTC, PriceSource.KIND_FEED, BTC_USD_ARBITRUM, address(0), 2355);
        p[1] = PricePin(Assets.WBTC, PriceSource.KIND_COMPOSITE, WBTC_BTC_ARBITRUM, BTC_USD_ARBITRUM, 90_000);
    }

    /// A launch profile's hub pins: on Arbitrum One's feeds (`arbitrum`) or Ethereum's, for BTC or ETH.
    function hubPins(bool arbitrum, bool btc) internal pure returns (PricePin[2] memory p) {
        if (btc) return arbitrum ? btcPinsArbitrum() : btcPins();
        p[0] = arbitrum ? ethPinArbitrum() : ethPin();
    }

    /// WETH on Arbitrum's AAVE: aArbWETH, WETH below USDC, a 30 bp floor; its source, Chainlink ETH / USD
    /// on Arbitrum, within its 24 h heartbeat + 1 h.
    function wethArbitrum() internal pure returns (AaveSection memory s) {
        s.asset = WETH_ARBITRUM;
        s.assetDecimals = 18;
        s.aAsset = A_WETH_ARBITRUM;
        s.assetIsToken0 = true;
        s.minBoundBp = 30;
        s.sourceMaxAge = 90_000;
    }

    /// WBTC on Arbitrum's AAVE, its market rate from Chainlink WBTC / BTC within 25 h; its source within
    /// its 24 h heartbeat + 1 h.
    function wbtcArbitrum() internal pure returns (AaveSection memory s) {
        s.asset = WBTC_ARBITRUM;
        s.assetDecimals = 8;
        s.aAsset = A_WBTC_ARBITRUM;
        s.assetIsToken0 = true;
        s.minBoundBp = 60;
        s.rateFeed = WBTC_BTC_ARBITRUM;
        s.rateDescription = bytes32("WBTC / BTC");
        s.rateMaxAge = 90_000;
        s.sourceMaxAge = 90_000;
    }

    /// WETH on an Ethereum market (`aAsset` its aToken): WETH above USDC, the 100 bp cap as the floor; its
    /// source, ETH / USD on Ethereum, within its 1 h heartbeat + 10 minutes.
    function wethEthereum(address aAsset) internal pure returns (AaveSection memory s) {
        s.asset = WETH_ETHEREUM;
        s.assetDecimals = 18;
        s.aAsset = aAsset;
        s.assetIsToken0 = false;
        s.minBoundBp = 100;
        s.sourceMaxAge = 4200;
    }

    /// WBTC on an Ethereum market: its pegged adapter dated by WBTC / BTC (within its 24 h heartbeat + 1 h)
    /// and the market's own BTC / USD.
    function wbtcEthereum(address aAsset, address btcUsd) internal pure returns (AaveSection memory s) {
        s.asset = WBTC_ETHEREUM;
        s.assetDecimals = 8;
        s.aAsset = aAsset;
        s.assetIsToken0 = true;
        s.minBoundBp = 100;
        s.assetToPeg = WBTC_BTC;
        s.pegToBase = btcUsd;
        s.sourceMaxAge = 90_000;
    }

    /// The short on HyperCore's ETH perp (index 1, size decimals 4).
    function ethPerp() internal pure returns (HyperliquidSection memory) {
        return HyperliquidSection(ETH_PERP, bytes32("ETH"), 4);
    }

    /// The short on HyperCore's BTC perp (index 0, size decimals 5).
    function btcPerp() internal pure returns (HyperliquidSection memory) {
        return HyperliquidSection(BTC_PERP, bytes32("BTC"), 5);
    }

    // ── the launch profiles ──────────────────────────────────────────────────────────────────────────

    /// How many launch profiles there are: ETH and BTC on Arbitrum's AAVE, on Ethereum's AAVE and on Spark.
    uint256 internal constant LAUNCH_PROFILES = 6;

    /// Launch profile `i` (ETH then BTC, on Arbitrum's AAVE, Ethereum's AAVE, Spark), as its file in
    /// `profiles/` holds it: the hub's pins on the long's chain (the hub sits beside its long), the long's
    /// section on its market, then the short's on the matching perp.
    function launchProfile(uint256 i) internal pure returns (Profile memory p) {
        if (i >= LAUNCH_PROFILES) revert("no such launch profile");
        bool btc = i % 2 == 1;
        uint256 market = i / 2;
        AaveSection memory long;
        uint8 legType;
        if (market == 0) {
            legType = MemberTypes.AAVE_V3_ARBITRUM;
            long = btc ? wbtcArbitrum() : wethArbitrum();
        } else if (market == 1) {
            legType = MemberTypes.AAVE_V3_ETHEREUM;
            long = btc ? wbtcEthereum(A_WBTC_AAVE_ETHEREUM, AAVE_BTC_USD) : wethEthereum(A_WETH_AAVE_ETHEREUM);
        } else {
            legType = MemberTypes.SPARK_ETHEREUM;
            long = btc ? wbtcEthereum(SP_WBTC, BTC_USD) : wethEthereum(SP_WETH);
        }
        HyperliquidSection memory h = btc ? btcPerp() : ethPerp();
        p.underlying = btc ? bytes32("BTC") : bytes32("ETH");
        p.pins = hubPins(market == 0, btc);
        p.sections = new Section[](2);
        p.sections[0] = Section(legType, btc ? Assets.WBTC : Assets.ETH, abi.encode(long));
        p.sections[1] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(h.perpCoin), abi.encode(h));
    }
    // ── the portfolio-margin profile ─────────────────────────────────────────────────────────────────

    /// Chainlink HYPE / USD on Arbitrum One (8 decimals).
    address internal constant HYPE_USD_ARBITRUM = 0xf9ce4fE2F0EcE0362cb416844AE179a49591D567;
    /// The HYPE price's freshness bound on the hub, seconds.
    uint32 internal constant HYPE_MAX_AGE = 90_000;
    /// HyperCore's HYPE perp (DEX 0 index) and its spot pair index.
    uint32 internal constant HYPE_PERP = 159;
    uint32 internal constant HYPE_SPOT_PAIR = 107;
    uint64 internal constant HYPE_TOKEN = 150;
    /// Half of the HYPE perp's first margin tier, USD x 1e6: the tier ends at 20,000,000 USD of notional.
    uint64 internal constant HYPE_MAX_SHORT_NTL_CEIL = 10_000_000e6;
    /// The largest single HYPE order, in the perp's size units (2 decimals: 80 HYPE).
    uint64 internal constant HYPE_MAX_ORDER_SZ = 8000;

    /// The HYPE portfolio-margin profile, as its file in `profiles/portfolio-margin/` holds it: the hub's one pin
    /// (Chainlink HYPE / USD on Arbitrum) and the leg's section.
    function hypePortfolioMargin() internal pure returns (Profile memory p) {
        p.underlying = bytes32("HYPE");
        p.pins[0] = PricePin(
            Profiles.assetOf(bytes32("HYPE")), PriceSource.KIND_FEED, HYPE_USD_ARBITRUM, address(0), HYPE_MAX_AGE
        );
        HyperliquidPortfolioMarginSection memory s = HyperliquidPortfolioMarginSection({
            perp: HYPE_PERP,
            perpCoin: bytes32("HYPE"),
            perpSzDecimals: 2,
            spotPair: HYPE_SPOT_PAIR,
            spotToken: HYPE_TOKEN,
            spotSzDecimals: 2,
            maxShortNtlCeil: HYPE_MAX_SHORT_NTL_CEIL,
            maxOrderSz: HYPE_MAX_ORDER_SZ
        });
        p.sections = new Section[](1);
        p.sections[0] = Section(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, Profiles.assetOf(bytes32("HYPE")), abi.encode(s));
    }
}
