// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    AaveReserveData,
    IAaveOracle,
    IAavePool,
    IERC20,
    IRepayWithCollateral,
    IUniswapV3Pool,
    IUsdsPsmWrapper
} from "./interfaces/Protocols.sol";
import {PriceSource} from "./lib/PriceSource.sol";
import {ControlStore, MemberState} from "./MemberState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {DebtRoutes, MemberTypes} from "./Types.sol";

/// AAVE's pool's addresses provider and its oracle, read once by a constructor.
interface IAaveAddresses {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
}

/// The repay-with-collateral receiver's own pins.
interface IReceiverPins {
    function POOL() external view returns (address);
    function ROUTER() external view returns (address);
    function PSM() external view returns (address);
}

/// The rewards module's read of a pegged source, reached through the leg (`_sourceLive`).
interface IPeggedLive {
    function peggedLive(address source, uint256 pa, address assetToPeg, address pegToBase) external view returns (bool);
}

/// The readings module's buy-back of USDS above the debt, reached through the leg: its own call, so that
/// it can fail alone.
interface IUsdsBack {
    function usdsBack() external;
    function toDebtFor(uint256 amount, uint256 short) external returns (uint256 loss);
}

/// AAVE's oracle's source of an asset (a Chainlink feed for the assets a profile may carry).
interface IAaveSources {
    function getSourceOfAsset(address asset) external view returns (address);
}

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// AAVE's pool's reserve list.
interface IAaveReserves {
    function getReserveAddressById(uint16 id) external view returns (address);
}

/// A Chainlink feed's decimals and latest answer.
interface IFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// A Uniswap V3 pool's fixed facts.
interface IPoolFacts {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

/// One AAVE V3 market's facts on one chain, given to every implementation and module of the leg at its
/// deployment: the member type and its chain, USDC, AAVE's pool, the repay-with-collateral receiver (which
/// names that pool), the L2 sequencer feed (zero where there is none), the widest bound an owner may sign
/// here, the market's rewards path (every address set, or every one zero for a market without one), how a
/// reserve's withdrawable cash is read: the pool's virtual accounting where it keeps one (AAVE 3.1 and
/// later), else the underlying the reserve's aToken holds (AAVE 3.0 and its forks); and the USDS debt
/// route's pair, USDS and Sky's PSM wrapper converting it to and from USDC at par, both set or both zero
/// (a market without that route); and how old a pegged source's USD component may be (`pegToBaseMaxAge`,
/// seconds; zero: this market accepts no pegged source).
struct AaveDeployment {
    uint8 memberType;
    address usdc;
    address pool;
    address receiver;
    address sequencer;
    uint16 maxOracleBoundBp;
    address rewardsController;
    address merklDistributor;
    address rewardToken;
    address aRewardToken;
    address rewardPool;
    address rewardFeed;
    bool virtualLiquidity;
    address usds;
    address psm;
    uint32 pegToBaseMaxAge;
}

/// The AAVE V3 leg's own state: the owner's bounds, pool set and debt route, the loss counter, the swap
/// under way, the stored asset profile and the execution key's pause.
library AaveStore {
    /// keccak256(abi.encode(uint256(keccak256("dltx.strategy.aave")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant SLOT = 0x9fc30920882ac34e26fc366af0bc1c8083276b4ff9092e862ba54546b8f81a00;

    /// @custom:storage-location erc7201:dltx.strategy.aave
    struct AaveLayout {
        // the owner's bounds
        uint64 healthFloor; // the least health factor the execution key may leave, 1e18 = 1
        uint16 oracleBoundBp; // the widest a sale may stray from the reference, bp
        uint16 dailyLossBp; // the most value sales may lose in any 24 hours, bp of the equity before
        uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
        // the loss counter, USD in AAVE's base (8 decimals): two day buckets, both counted
        uint64 lossDay;
        uint96 lossToday;
        uint96 lossYesterday;
        // the swap under way, cleared once it is paid or over: the one pool that may call back, the
        // direction, the most it may be paid (zero pool: none may)
        address swapActive;
        bool swapZeroForOne;
        uint256 swapMax;
        // the profile's section for this leg (its creation's, then the owner's switch's); `profile` its id
        bytes32 profile;
        address asset;
        uint8 decimals;
        bool isToken0; // the asset is every asset/USDC pool's token0 (asset < USDC)
        uint16 minBoundBp;
        uint32 rateMaxAge;
        uint8 poolCount; // the pool set's size, 1 to `PoolSets.MAX`
        address aAsset;
        address rateFeed;
        address assetToPeg; // the profile's pegged source's two feeds, zero for a source with rounds
        address pegToBase;
        bytes32 holdingAsset;
        bool paused; // the execution key's own switch: its supply and borrow only
        // the owner's debt route, for the leg's life (`DebtRoutes`), and its conversions' bound, bp
        uint8 debtRoute;
        uint16 debtCapBp;
        // the unwind's attempts at each residue (the reward, the asset, aUSDC, USDS: `R_REWARD`,
        // `R_ASSET`, `R_AUSDC`, `R_USDS`), in the unwind that began at `attemptsFor` (its `unwindStartedAt`)
        uint64 attemptsFor;
        Attempt[4] attempts;
        // the owner's pool set, as signed: its first `poolCount` entries
        SwapPool[4] pools;
        uint32 sourceMaxAge; // the profile's: the oldest the asset's AAVE source may be, seconds
        address profileRegistry; // the registry `profile` was read from, where a switch reads it for good
        // a lever under way: set by the lever before its flash loan, cleared by the pool's one callback
        bool leverActive;
    }

    /// One pool of the set: the asset/USDC pool and its fee tier (Uniswap's units, 500 = 0.05 %).
    struct SwapPool {
        address pool;
        uint24 fee;
    }

    /// The unwind's attempts at one residue: the first's time and balance, the last's time, how many.
    struct Attempt {
        uint40 firstAt;
        uint40 lastAt;
        uint128 firstBalance;
        uint8 count;
    }

    function get() internal pure returns (AaveLayout storage l) {
        bytes32 s = SLOT;
        assembly ("memory-safe") {
            l.slot := s
        }
    }
}

/*
 * The AAVE V3 LEG's constants, immutables and shared internals: inherited by the leg (`AaveV3Leg`) and
 * by its modules, which run by DELEGATECALL in the leg's storage. Its state is `AaveStore`.
 *
 * THE ASSET IS NOT IN THE CODE: each instance stores its profile's section (the token, its aToken and
 * decimals, its token order, the holding's id, the bound's floor, the rate feed), written at
 * initialisation from the registry's profile entry and rewritten only by the owner's profile switch
 * (from the hub on its chain, else by the leg's own owner module), never its token, aToken, decimals
 * or holding. THE POOL SET is the owner's alone, checked at initialisation and never changed after;
 * each sale of the key names one of its pools, the unwind uses the first, and only the pool of the
 * sale under way may call back. THE CHAIN'S FACTS ARE DEPLOYMENT DATA (`AaveDeployment`): the same code
 * serves every AAVE V3 family market; AAVE's oracle, aUSDC and the USDC debt token are derived from the
 * pool, the receiver must name the same pool, and a rewards path is set whole or not at all. Every
 * module is built from the same deployment as its leg, which checks it.
 *
 * THE DEBT ROUTE is the owner's, fixed for the leg's life: USDC borrowed as it is (`DIRECT`), or USDS
 * borrowed and converted to and from USDC through Sky's PSM wrapper (`PSM`), where the deployment has
 * that pair. The leg holds USDC whatever the debt; each conversion is held to par less the owner's
 * `debtCapBp`, measured by balances; the leg holds no USDS between calls but the dust of a conversion,
 * which the next repay sweeps in; the debt reads in USDC's units at par (USDS rounded up).
 */
abstract contract AaveV3LegState is MemberTransport {
    // ── the chain's facts ────────────────────────────────────────────────────────────────────────────
    address internal immutable POOL;
    address internal immutable ORACLE;
    address internal immutable RECEIVER;
    address internal immutable A_USDC;
    address internal immutable VDEBT_USDC;
    address internal immutable SEQUENCER;
    uint16 internal immutable MAX_ORACLE_BOUND_BP;
    /// The pool keeps virtual accounting: a reserve's cash is its answer, else the aToken's underlying.
    bool internal immutable VIRTUAL_LIQUIDITY;
    /// The hash of the deployment this code was built from: a leg accepts only modules of its own.
    bytes32 public immutable DEPLOYMENT;
    /// The oldest a pegged source's USD component may be, seconds; zero: no pegged source is live here.
    uint256 internal immutable PEG_TO_BASE_MAX_AGE;

    // ── the USDS debt route's pair, zero for a market without it ─────────────────────────────────────
    address internal immutable USDS;
    address internal immutable PSM;
    address internal immutable VDEBT_USDS;

    // ── the rewards path, zero for a market without one ──────────────────────────────────────────────
    bool internal immutable HAS_REWARDS;
    address internal immutable REWARDS_CONTROLLER;
    address internal immutable MERKL_DISTRIBUTOR;
    address internal immutable REWARD;
    address internal immutable A_REWARD;
    address internal immutable REWARD_POOL;
    address internal immutable REWARD_FEED;
    uint8 internal immutable REWARD_DECIMALS;
    bool internal immutable REWARD_IS_TOKEN0;
    uint256 internal immutable REWARD_FEE_BP; // the reward pool's fee tier, bp
    /// A reward balance below this is dust: 0.01 of the reward token (1 without a rewards path).
    uint256 internal immutable REWARD_DUST;

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4295128740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE = 1461446703485210103287273052203988822378723970341;
    uint256 internal constant VARIABLE = 2;
    uint256 internal constant REWARD_MAX_AGE = 25 hours;
    uint256 internal constant REWARD_BOUND_BP = 100;

    /// The unwind's sales, held to a band around the reference, at the margin: one band for every asset.
    uint256 internal constant EXIT_BAND_BP = 50;
    /// A rate more than this under par stalls every priced sale (`StalePrice`), real or a compromised
    /// feed's, instead of selling into it.
    uint256 internal constant MAX_RATE_DISCOUNT_BP = 1_000;
    /// The oldest a profile may let the asset's AAVE source be (`sourceMaxAge`) and a deployment a pegged
    /// source's USD component: a Chainlink feed's 24-hour heartbeat + 1 hour.
    uint256 internal constant PRICE_MAX_AGE = 25 hours;
    /// A pegged source's answer and its two feeds' product may differ by this much at most, bp: the
    /// adapter composes the same two rounds, so only rounding separates them.
    uint256 internal constant PEGGED_TOLERANCE_BP = 1;
    /// The gas a pegged source's whole read may use, and each of the adapter's two getters within it: a
    /// source that burns gas or answers a flood of data fails its read alone, and the rest of a step goes on.
    uint256 internal constant PEGGED_READ_GAS = 150_000;
    uint256 internal constant PEGGED_GETTER_GAS = 30_000;
    uint64 internal constant MIN_HEALTH_FLOOR = 1.05e18;
    uint64 internal constant MAX_HEALTH_FLOOR = 3e18;
    /// The widest bound any deployment may allow.
    uint16 internal constant BOUND_CEILING_BP = 500;
    uint16 internal constant MAX_DAILY_LOSS_BP = 500;
    uint16 internal constant MAX_FAST_FEE_CAP_BP = 50;
    /// The most an owner may let one conversion of the debt lose against par, bp.
    uint16 internal constant DEBT_CAP_CEILING_BP = 50;
    /// USDC's units in USDS's (6 decimals to 18): the PSM wrapper's conversion factor.
    uint256 internal constant PSM_SCALE = 1e12;
    uint256 internal constant WAD = 1e18;
    /// A residue worth less than this is dust: 0.01 USD (6 decimals).
    uint256 internal constant DUST_VALUE = 10_000;
    /// The residues the unwind counts its attempts at, in `AaveStore.attempts`.
    uint256 internal constant R_REWARD = 0;
    uint256 internal constant R_ASSET = 1;
    uint256 internal constant R_AUSDC = 2;
    uint256 internal constant R_USDS = 3;
    /// A residue the unwind attempted this many times, over at least `STALE_AFTER`, its balance never
    /// under the first attempt's, is quarantined.
    uint8 internal constant STALE_ATTEMPTS = 3;
    uint256 internal constant STALE_AFTER = 24 hours;

    event Swapped(bool assetToUsdc, uint256 amountIn, uint256 amountOut, uint256 lossUsd);
    /// `debtRepaid` in the debt token's units (USDC, or USDS on the `PSM` route).
    event RepaidWithCollateral(uint256 debtRepaid, uint256 collateralOut, uint256 lossUsd);
    /// `debt` in the debt token's units; `usdcSpent` how much the leg's own USDC fell across the whole
    /// lever, never below zero.
    event Levered(uint256 quantity, uint256 loan, uint256 debt, uint256 usdcSpent, uint256 lossUsd);
    event UnwindPartFailed(uint8 part, bytes reason);
    event RewardClaimed(uint8 source, uint256 gained);
    event RewardSwapped(uint256 rewardIn, uint256 usdcOut, uint256 lossUsd);
    event Paused(bool paused);

    error BadDeployment();
    error BadAsset();
    error BadParams();
    error BelowHealthFloor();
    error HealthFell();
    error AboveBound();
    error OverBudget();
    error SwapShort();
    error RewardCollateralOn();
    error StalePrice();
    error PoolOffOracle();
    error BandCrossed();
    error NoRewards();
    error IsPaused();
    error NoLiquidity();
    error NoPool();
    error NoRoute();
    error DebtRoute();

    /// The deployment checked: a known member type of the family on its own chain, with its own cash read
    /// (AAVE V3 Arbitrum on Arbitrum with a sequencer feed, AAVE V3 Ethereum on Ethereum without one, both
    /// reading the pool's virtual accounting; Spark on Ethereum without a sequencer feed, reading what the
    /// aToken holds), the addresses set, the bound's ceiling within 1 to 500 bp, AAVE's oracle and
    /// USDC's aToken and debt token read from the pool, the receiver naming the pool, the pool answering
    /// what a reserve holds for withdrawals exactly when the deployment says it does; a rewards path whole
    /// or absent: the reward an AAVE reserve whose aToken is the one named, of 6 to 18 decimals, its pool
    /// trading it against USDC at a fee under the reward's bound, its feed a USD feed of 8 decimals with
    /// a positive answer; the USDS route's pair whole or absent, its wrapper converting this USDC to that
    /// USDS at a factor of 1e12, USDS a reserve of the pool with a debt token, the receiver pinning the
    /// same wrapper (zero without the pair); a pegged source's USD component no older than `PRICE_MAX_AGE`.
    constructor(AaveDeployment memory d) {
        bool arbitrum = d.memberType == MemberTypes.AAVE_V3_ARBITRUM;
        if (
            !MemberTypes.isAave(d.memberType) || (d.sequencer != address(0)) != arbitrum
                || d.virtualLiquidity != (d.memberType != MemberTypes.SPARK_ETHEREUM)
        ) revert BadDeployment();
        if (
            d.usdc == address(0) || d.pool == address(0) || d.receiver == address(0) || d.maxOracleBoundBp == 0
                || d.maxOracleBoundBp > BOUND_CEILING_BP || d.pegToBaseMaxAge > PRICE_MAX_AGE
        ) revert BadDeployment();
        POOL = d.pool;
        RECEIVER = d.receiver;
        SEQUENCER = d.sequencer;
        MAX_ORACLE_BOUND_BP = d.maxOracleBoundBp;
        VIRTUAL_LIQUIDITY = d.virtualLiquidity;
        PEG_TO_BASE_MAX_AGE = d.pegToBaseMaxAge;
        DEPLOYMENT = keccak256(abi.encode(d));
        address oracle = IAaveAddresses(IAaveAddresses(d.pool).ADDRESSES_PROVIDER()).getPriceOracle();
        address aUsdc = IAavePool(d.pool).getReserveData(d.usdc).aTokenAddress;
        address vDebt = IAavePool(d.pool).getReserveData(d.usdc).variableDebtTokenAddress;
        if (
            oracle == address(0) || aUsdc == address(0) || vDebt == address(0)
                || IReceiverPins(d.receiver).POOL() != d.pool
                || _answersLiquidity(d.pool, d.usdc) != d.virtualLiquidity
                || (d.usds == address(0)) != (d.psm == address(0)) || IReceiverPins(d.receiver).PSM() != d.psm
        ) revert BadDeployment();
        ORACLE = oracle;
        A_USDC = aUsdc;
        VDEBT_USDC = vDebt;
        USDS = d.usds;
        PSM = d.psm;
        VDEBT_USDS = d.psm == address(0) ? address(0) : _checkUsdsRoute(d);

        uint256 set = (d.rewardsController != address(0) ? 1 : 0) + (d.merklDistributor != address(0) ? 1 : 0)
            + (d.rewardToken != address(0) ? 1 : 0) + (d.aRewardToken != address(0) ? 1 : 0)
            + (d.rewardPool != address(0) ? 1 : 0) + (d.rewardFeed != address(0) ? 1 : 0);
        if (set != 0 && set != 6) revert BadDeployment();
        uint8 dec;
        bool rewardFirst;
        uint256 feeBp;
        if (set == 6) {
            dec = IDecimals(d.rewardToken).decimals();
            address t0 = IPoolFacts(d.rewardPool).token0();
            address t1 = IPoolFacts(d.rewardPool).token1();
            feeBp = IPoolFacts(d.rewardPool).fee() / 100;
            rewardFirst = t0 == d.rewardToken && t1 == d.usdc;
            if (
                dec < 6 || dec > 18 || (!rewardFirst && !(t0 == d.usdc && t1 == d.rewardToken))
                    || feeBp >= REWARD_BOUND_BP
            ) revert BadDeployment();
            _checkRewardReserve(d);
        }
        HAS_REWARDS = set == 6;
        REWARDS_CONTROLLER = d.rewardsController;
        MERKL_DISTRIBUTOR = d.merklDistributor;
        REWARD = d.rewardToken;
        A_REWARD = d.aRewardToken;
        REWARD_POOL = d.rewardPool;
        REWARD_FEED = d.rewardFeed;
        REWARD_DECIMALS = dec;
        REWARD_IS_TOKEN0 = rewardFirst;
        REWARD_FEE_BP = feeBp;
        REWARD_DUST = set == 6 ? 10 ** (dec - 2) : 1;
    }

    /// The pool answers what a reserve holds for withdrawals (its virtual accounting).
    function _answersLiquidity(address pool, address asset) private view returns (bool ok) {
        bytes memory out;
        (ok, out) = pool.staticcall(abi.encodeCall(IAavePool.getVirtualUnderlyingBalance, (asset)));
        ok = ok && out.length >= 32;
    }

    /// The USDS route's pair: the wrapper's gem this USDC, its USDS the one named, scaled by 1e12; USDS a
    /// reserve (its id names it) with a variable debt token, which it returns.
    function _checkUsdsRoute(AaveDeployment memory d) private view returns (address vDebt) {
        AaveReserveData memory r = IAavePool(d.pool).getReserveData(d.usds);
        vDebt = r.variableDebtTokenAddress;
        if (
            IUsdsPsmWrapper(d.psm).gem() != d.usdc || IUsdsPsmWrapper(d.psm).usds() != d.usds
                || IUsdsPsmWrapper(d.psm).to18ConversionFactor() != PSM_SCALE || vDebt == address(0)
                || IAaveReserves(d.pool).getReserveAddressById(r.id) != d.usds
        ) revert BadDeployment();
    }

    /// The reward is an AAVE reserve (its id names it: id 0 is also every unlisted asset's) whose aToken
    /// is the one named; its feed answers in 8 decimals, positive.
    function _checkRewardReserve(AaveDeployment memory d) private view {
        AaveReserveData memory r = IAavePool(d.pool).getReserveData(d.rewardToken);
        if (
            r.aTokenAddress != d.aRewardToken || IAaveReserves(d.pool).getReserveAddressById(r.id) != d.rewardToken
                || IFeed(d.rewardFeed).decimals() != 8
        ) revert BadDeployment();
        (, int256 answer,,,) = IFeed(d.rewardFeed).latestRoundData();
        if (answer <= 0) revert BadDeployment();
    }

    // ── internals ────────────────────────────────────────────────────────────────────────────────────

    /// What reserve `asset` (its aToken `aToken`) holds for withdrawals now, the unwind's read before
    /// every withdrawal: the pool's virtual accounting where the deployment says it keeps one, else the
    /// underlying the aToken holds.
    function _available(address asset, address aToken) internal view returns (uint256) {
        if (VIRTUAL_LIQUIDITY) return IAavePool(POOL).getVirtualUnderlyingBalance(asset);
        return IERC20(asset).balanceOf(aToken);
    }

    /// The leg's debt is converted: its route `PSM`, which creation admits only where the deployment has
    /// the pair.
    function _converts() internal view returns (bool) {
        return AaveStore.get().debtRoute == DebtRoutes.PSM;
    }

    /// The token of the leg's debt: USDS's variable debt token on the `PSM` route, else USDC's.
    function _debtToken() internal view returns (address) {
        return _converts() ? VDEBT_USDS : VDEBT_USDC;
    }

    /// The leg's debt in USDC's units at par: USDS's rounded up, so that a debt of any USDS reads as one.
    function _debt() internal view returns (uint256) {
        if (!_converts()) return IERC20(VDEBT_USDC).balanceOf(address(this));
        return (IERC20(VDEBT_USDS).balanceOf(address(this)) + PSM_SCALE - 1) / PSM_SCALE;
    }

    /// The PSM wrapper's fee in (`sell`: USDC to USDS) or out, 1e18 = 100 %: `DebtRoute` above the owner's
    /// cap, a halted direction (`type(uint256).max`) among them, so that a closed route refuses a
    /// conversion before it runs, whoever runs it.
    function _psmFee(bool sell) internal view returns (uint256 f) {
        f = _psmRate(sell);
        if (f == type(uint256).max) revert DebtRoute();
    }

    /// The PSM wrapper's fee that way, or `type(uint256).max` above the owner's cap (`_psmFee` without
    /// the revert).
    function _psmRate(bool sell) internal view returns (uint256 f) {
        f = sell ? IUsdsPsmWrapper(PSM).tin() : IUsdsPsmWrapper(PSM).tout();
        if (f > uint256(AaveStore.get().debtCapBp) * 1e14) f = type(uint256).max;
    }

    /// One whole unit of the asset in its own decimals.
    function _unit() internal view returns (uint256) {
        return 10 ** uint256(AaveStore.get().decimals);
    }

    function _health() internal view returns (uint256 hf) {
        (,,,,, hf) = IAavePool(POOL).getUserAccountData(address(this));
    }

    function _checkFloor() internal view {
        if (_health() < AaveStore.get().healthFloor) revert BelowHealthFloor();
    }

    /// `asset` switched off as the leg's collateral: the floor kept whenever a debt is left (the key's,
    /// always), and anyone's switch never lowering the health factor while there is a debt. Whether the
    /// leg's user configuration changed.
    function _offAsCollateral(address asset) internal returns (bool) {
        uint256 before = IAavePool(POOL).getUserConfiguration(address(this));
        uint256 hfBefore = _health();
        IAavePool(POOL).setUserUseReserveAsCollateral(asset, false);
        bool open = _permissionless();
        bool debt = IERC20(_debtToken()).balanceOf(address(this)) > 0;
        if (!open || debt) _checkFloor();
        if (open && debt && _health() < hfBefore) revert HealthFell();
        return IAavePool(POOL).getUserConfiguration(address(this)) != before;
    }

    function _price(address a) internal view returns (uint256) {
        return IAaveOracle(ORACLE).getAssetPrice(a);
    }

    /// The reference of every bound on a sale: AAVE's price × min(1, the rate), the rate the profile's
    /// feed's latest answer when it is set, fresh and the sequencer up (else AAVE's alone: never a worse
    /// price); a rate more than `MAX_RATE_DISCOUNT_BP` under par is `StalePrice`. AAVE's price alone stays
    /// the health checks' and the loss counter's.
    function _reference(uint256 aave) internal view returns (uint256) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        address feed = s.rateFeed;
        if (feed == address(0)) return aave;
        (bool ok, uint256 rate,) = PriceSource.latestAt(feed, block.timestamp, s.rateMaxAge);
        if (!ok) return aave;
        (ok,) = PriceSource.sequencerUp(SEQUENCER, block.timestamp);
        if (!ok || rate >= 1e18) return aave;
        if (rate < 1e18 - 1e18 * MAX_RATE_DISCOUNT_BP / 10_000) revert StalePrice();
        return aave * rate / 1e18;
    }

    /// The asset's AAVE price, its reference, and USDC's (AAVE's base, 8 decimals): every bound on a sale
    /// reads them here, so none is computed from a stale price: the asset's AAVE source live (`_sourceLive`,
    /// of the profile's kind) and the sequencer, where there is one, up past its grace, else
    /// `StalePrice` (the key's sale is refused, an unwind part waits). USDC's source is AAVE's capped
    /// adapter, which has no rounds, its price held near 1. The health checks and the loss counter keep
    /// AAVE's price alone.
    function _prices() internal view returns (uint256 pa, uint256 pr, uint256 pu) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        address a = s.asset;
        pa = _price(a);
        bool ok = _sourceLive(IAaveSources(ORACLE).getSourceOfAsset(a), pa, s.assetToPeg, s.pegToBase);
        if (ok) (ok,) = PriceSource.sequencerUp(SEQUENCER, block.timestamp);
        if (!ok) revert StalePrice();
        pr = _reference(pa);
        pu = _price(USDC);
    }

    /// AAVE's source for an asset, whose price is `pa` (8 decimals), is LIVE, read as the profile's kind
    /// says and never otherwise: with no pegged feeds (`assetToPeg` zero), a source with rounds answered
    /// within the profile's `sourceMaxAge`, positive; with them, a pegged adapter dated by those two feeds (the rewards
    /// module's `peggedLive`, reached through the leg by a static call under `PEGGED_READ_GAS`, its answer
    /// one word: it never reverts its caller, nor takes its gas).
    function _sourceLive(address source, uint256 pa, address assetToPeg, address pegToBase)
        internal
        view
        returns (bool ok)
    {
        if (assetToPeg == address(0)) {
            (ok,,) = PriceSource.latestAt(source, block.timestamp, AaveStore.get().sourceMaxAge);
            return ok;
        }
        bytes memory data = abi.encodeCall(IPeggedLive.peggedLive, (source, pa, assetToPeg, pegToBase));
        uint256 gasCap = PEGGED_READ_GAS;
        assembly ("memory-safe") {
            ok := staticcall(gasCap, address(), add(data, 0x20), mload(data), 0, 0x20)
            ok := and(and(ok, eq(returndatasize(), 0x20)), eq(mload(0), 1))
        }
    }

    /// A debt with the headroom its interest may add before a repay lands: 10 bp and one USDC.
    function _withHeadroom(uint256 debt) internal pure returns (uint256) {
        return debt + debt * 10 / 10_000 + 1e6;
    }

    /// The position's equity in USD (8 decimals), at AAVE's prices, its idle USDC and asset counted.
    function _equity() internal view returns (uint256) {
        (uint256 collateral, uint256 debt,,,,) = IAavePool(POOL).getUserAccountData(address(this));
        address a = AaveStore.get().asset;
        uint256 idle = IERC20(a).balanceOf(address(this)) * _price(a) / _unit() + _usdcHeld() * _price(USDC) / 1e6;
        return collateral + idle > debt ? collateral + idle - debt : 0;
    }

    /// Counts `loss` and refuses once the two buckets exceed the daily budget of `equityBefore`.
    function _charge(uint256 loss, uint256 equityBefore) internal {
        _count(loss);
        AaveStore.AaveLayout storage s = AaveStore.get();
        if ((uint256(s.lossToday) + s.lossYesterday) * 10_000 > equityBefore * s.dailyLossBp) revert OverBudget();
    }

    function _count(uint256 loss) internal {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 day = block.timestamp / 1 days;
        if (day != s.lossDay) {
            s.lossYesterday = day == uint256(s.lossDay) + 1 ? s.lossToday : 0;
            s.lossToday = 0;
            s.lossDay = uint64(day);
        }
        s.lossToday = uint96(s.lossToday + loss);
    }

    /// The aToken, the debt (in its token's units), the idle asset and the idle USDC.
    function _snapshot() internal view returns (uint256[4] memory s) {
        AaveStore.AaveLayout storage a = AaveStore.get();
        s[0] = IERC20(a.aAsset).balanceOf(address(this));
        s[1] = IERC20(_debtToken()).balanceOf(address(this));
        s[2] = IERC20(a.asset).balanceOf(address(this));
        s[3] = IERC20(USDC).balanceOf(address(this));
    }

    /// Settled and quarantined (the unwind's rule, read by the unwind and the readings alike). Settled:
    /// no debt; USDC, aUSDC and (on `PSM`) USDS at par together under `DUST_USDC`; the reward (idle and
    /// supplied) under its dust; the asset (idle and supplied) under `DUST_VALUE` at AAVE's price as read
    /// (no price: unsettled). aUSDC, USDS, the reward and the asset may each be quarantined instead
    /// (`_stale`), which `quarantined` says (aUSDC and USDS at any size when the three together are
    /// above the dust).
    function _settledNow(uint256 debt) internal view returns (bool, bool quarantined) {
        if (debt > 0) return (false, false);
        uint256 usdc = IERC20(USDC).balanceOf(address(this));
        uint256 aUsdc = IERC20(A_USDC).balanceOf(address(this));
        uint256 usds = _usdsHeld();
        uint256 usdsAtPar = usds / PSM_SCALE;
        if (usdc + aUsdc + usdsAtPar >= DUST_USDC) {
            // together above the dust: each part the unwind failed at is set aside, however small, and
            // the rest judged alone
            if (aUsdc > 0 && _stale(R_AUSDC, aUsdc)) (aUsdc, quarantined) = (0, true);
            if (usds > 0 && _stale(R_USDS, usds)) (usdsAtPar, quarantined) = (0, true);
            if (usdc + aUsdc + usdsAtPar >= DUST_USDC) return (false, quarantined);
        }
        uint256 reward = _rewardHeld();
        if (reward >= REWARD_DUST) {
            if (!_stale(R_REWARD, reward)) return (false, quarantined);
            quarantined = true;
        }
        uint256 held = _assetHeld();
        if (held == 0) return (true, quarantined);
        if (_stale(R_ASSET, held)) return (true, true);
        try IAaveOracle(ORACLE).getAssetPrice(AaveStore.get().asset) returns (uint256 p) {
            // dust only at a price read (8 decimals, the dust 6): one AAVE fails to give, or gives as 0, is none
            if (p != 0 && held * p / _unit() < DUST_VALUE * 100) return (true, quarantined);
        } catch {}
        return (false, quarantined);
    }

    /// The idle USDS of the `PSM` route (18 decimals), which the unwind buys back as USDC once no debt is
    /// left; none on `DIRECT`.
    function _usdsHeld() internal view returns (uint256) {
        return _converts() ? IERC20(USDS).balanceOf(address(this)) : 0;
    }

    /// The asset held, supplied and idle.
    function _assetHeld() internal view returns (uint256) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        return IERC20(s.aAsset).balanceOf(address(this)) + IERC20(s.asset).balanceOf(address(this));
    }

    /// Residue `k`, held now at `balance`, is quarantined: the leg unwinding or revoked, and the current
    /// unwind attempted it `STALE_ATTEMPTS` times or more, the last `STALE_AFTER` or more after the first,
    /// its balance never under the first attempt's. Whatever kept it there (a pool beyond the band, a
    /// stale price feed, a reserve frozen, paused or without liquidity), it then no longer holds the
    /// unwind open; it stays the leg's, and anyone may still sell or withdraw it later.
    function _stale(uint256 k, uint256 balance) internal view returns (bool) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        AaveStore.Attempt storage a = s.attempts[k];
        return _permissionless() && s.attemptsFor == ControlStore.get().unwindStartedAt
            && a.count >= STALE_ATTEMPTS && uint256(a.lastAt) >= uint256(a.firstAt) + STALE_AFTER
            && balance >= a.firstBalance;
    }

    /// The reward held, idle and supplied; none without a rewards path.
    function _rewardHeld() internal view returns (uint256) {
        if (!HAS_REWARDS) return 0;
        return IERC20(REWARD).balanceOf(address(this)) + IERC20(A_REWARD).balanceOf(address(this));
    }
}
