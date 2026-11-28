// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The strategy block's shared types: a kind's members, the profile and its sections, each member's
 * parameters, a strategy's configuration, what a member's logic is handed at its initialisation, a
 * report's holdings and the small enumerations every member reads.
 */

/// One of a profile's price pins, read by the hub to value a holding: `asset` zero is an unused pin.
struct PricePin {
    bytes32 asset; // the holding's asset id (`Assets`)
    uint8 kind; // PriceSource.KIND_FEED (a USD price) or KIND_COMPOSITE (a rate × a USD price)
    address feed; // the price feed (the rate's feed for a composite)
    address baseFeed; // a composite's USD feed; zero for a plain feed
    uint32 maxAge; // the oldest answer accepted, seconds
}

/// The hub's parameters as the owner signs them. The performance fee is its starting rate, bp of the
/// profit. The payout setting is the starting one, which the owner changes at once.
struct HubParams {
    uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
    uint16 feeBudgetBp; // the most Circle's fees may take in any 24 hours, bp of the value before
    uint16 feeRateBp; // the performance fee, bp of the profit above the high-water mark
    bool collect; // the profit paid to the owner by the execution key (true) or kept invested (false)
}

/// The AAVE V3 leg's parameters as the owner signs them. `pools` is the leg's pool set: the only Uniswap
/// V3 pools any of its sales of the asset may use, each its asset/USDC pool of the receiver's router's
/// factory at some fee tier; the first `n` set and distinct, the rest zero (1 to `PoolSets.MAX`). Each
/// sale names one by its index; the unwind, which anyone drives, uses the first. `debtRoute` is what the
/// leg borrows and how it reaches USDC (`DebtRoutes`), for the leg's life; `debtCapBp` the most each
/// conversion of the debt to or from USDC may lose against par, zero on the direct route.
struct AaveLegParams {
    uint64 healthFloor; // the least health factor the execution key may leave, 1e18 = 1
    uint16 oracleBoundBp; // the widest a swap may stray from AAVE's oracle price, bp
    uint16 dailyLossBp; // the most value swaps may lose in any 24 hours, bp of the equity before
    uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
    address[4] pools; // the pool set, in the owner's order; zero past its last entry
    uint8 debtRoute; // `DebtRoutes`: the debt's token and its way to USDC
    uint16 debtCapBp; // the most a conversion may lose against par, bp; zero on `DIRECT`
}

/// The AAVE V3 leg's debt routes: what it borrows and how that reaches USDC, which the hub and every sale
/// settle in. Each route is a closed member of this list, never an address the owner names; a route
/// other than `DIRECT` needs its deployment's pair (USDS and Sky's PSM wrapper for `PSM`).
library DebtRoutes {
    uint8 internal constant DIRECT = 0; // USDC borrowed and repaid as it is
    uint8 internal constant PSM = 1; // USDS borrowed, converted to and from USDC at par by Sky's PSM wrapper
}

/// The AAVE V3 leg's pool set's bound: at most four pools, a small fixed cap on what the leg stores and
/// checks (Uniswap V3's standard fee tiers are four).
library PoolSets {
    uint256 internal constant MAX = 4;
}

/// The Hyperliquid leg's parameters as the owner signs them.
struct HyperliquidLegParams {
    uint16 orderBoundBp; // the widest an order may stray from its reference price (both bands within it), bp
    uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
    uint16 feeBudgetBp; // the most fees may take in any 24 hours, bp of the value before
    uint8 side; // the leg's position on its perp: Sides.LONG or Sides.SHORT
    uint16 maxLeverageX100; // the most leverage the position may carry, × 100
    uint16 growBoundBp; // the band from the stricter of the mark and the oracle within which an order may grow the position, bp
    uint16 reduceBoundBp; // the band from the stricter of the mark and the oracle within which an order may reduce it, bp
    bool hyperliquidReferral; // the owner's opt-in: the account may set the registry's referral code before its first order
}

/// The portfolio-margin Hyperliquid leg's parameters as the owner signs them (eight words encoded).
struct HyperliquidPortfolioMarginLegParams {
    uint16 orderBoundBp; // the widest an order may stray from its reference price, bp
    uint16 reduceBoundBp; // the band within which an order may reduce a position, bp
    uint16 growBoundBp; // the band within which an order may grow a position, bp
    uint16 fastFeeCapBp; // the most a fast Circle transfer may pay, bp of its amount
    uint16 feeBudgetBp; // the most fees may take in any 24 hours, bp of the value before
    uint16 maxRatioBp; // the highest portfolio-margin ratio the leg may reach, bp
    uint16 maxMismatchBp; // the widest gap between the legs' sizes, bp
    uint64 maxShortNtl; // the largest short notional, USD x 1e6
}

/// One holding in a leg's report: an asset and a signed quantity in 18 decimals.
struct Holding {
    bytes32 asset; // `Assets`, or a short's id
    int256 quantity;
}

/*
 * A KIND: the members of one strategy shape, member 0 its hub. A `KIND` entry's data is
 * `abi.encode(KindMember[])`. A member is local on the chain whose id is its `chainId`; `cctpDomain` is
 * that chain's Circle domain. The hub is `MemberTypes.HUB`, on the chain it names like every other
 * member.
 */
struct KindMember {
    uint8 memberType; // `MemberTypes`
    uint256 chainId; // the chain the member lives on
    uint32 cctpDomain; // that chain's Circle domain
}

/// One member type's part of a profile: the holding it reports and its own data (`AaveSection`,
/// `HyperliquidSection`), abi-encoded.
struct Section {
    uint8 memberType; // `MemberTypes`
    bytes32 holding; // the asset id the member reports; the hub prices it by a pin
    bytes data;
}

/// A PROFILE: everything a strategy on one asset reads. A `PROFILE` entry's data is `abi.encode(Profile)`,
/// on the zero line, so its id is `Profiles.entryId(data)`. Each member reads only its own type's section.
struct Profile {
    bytes32 underlying; // what the asset is (WBTC is "BTC"), left-aligned
    PricePin[2] pins; // the hub's
    Section[] sections; // at most one per member type
}

/// An AAVE V3 family leg's section.
struct AaveSection {
    address asset; // the collateral (WETH, WBTC)
    uint8 assetDecimals; // its `decimals()`, 6 to 18
    address aAsset; // AAVE's aToken for it
    bool assetIsToken0; // asset < USDC: its order in every asset/USDC pool
    uint16 minBoundBp; // the least `oracleBoundBp` an owner may sign, 1 or more
    address rateFeed; // a wrapped asset's market rate (Chainlink WBTC / BTC), zero for none
    bytes32 rateDescription; // the feed's `description()`, left-aligned ("WBTC / BTC"); zero with no feed
    uint32 rateMaxAge; // the rate's freshness, seconds; zero with no feed
    // AAVE's source for the asset: zero and zero for a source with rounds of its own; else a PEGGED
    // adapter (asset / peg × peg / USD, no rounds), dated by these two feeds, in this order
    address assetToPeg; // the adapter's rate to its peg (Chainlink WBTC / BTC)
    address pegToBase; // the adapter's peg in USD (Chainlink BTC / USD)
    // the oldest AAVE's source may be, seconds: its own round with rounds, else its rate to its peg;
    // its feed's heartbeat and a margin, 1 to 25 hours
    uint32 sourceMaxAge;
}

/// A Hyperliquid leg's section; its holding is `Profiles.assetOf(perpCoin)`.
struct HyperliquidSection {
    uint32 perp; // its DEX 0 index (0 = BTC)
    bytes32 perpCoin; // `perpAssetInfo(perp).coin`, left-aligned ("BTC"); equal to the profile's `underlying`
    uint8 szDecimals; // `perpAssetInfo(perp).szDecimals`
}

/// A portfolio-margin leg's listed section: its perp and its spot pair and token, and the ceilings the
/// listing fixes.
struct HyperliquidPortfolioMarginSection {
    uint32 perp;
    bytes32 perpCoin;
    uint8 perpSzDecimals;
    uint32 spotPair;
    uint64 spotToken;
    uint8 spotSzDecimals;
    uint64 maxShortNtlCeil; // USD x 1e6: the ceiling of the owner's short-notional setting
    uint64 maxOrderSz; // in the perp's size units: the largest single order
}

/// A strategy's configuration, as the owner sends it; `configHash = keccak256(abi.encode(config))`.
struct StrategyConfig {
    address builder; // the builder that creates it, the same address on every chain
    bytes32 salt; // the owner's choice, so one owner may create several strategies alike
    bytes32 kind; // the `KIND` entry's id
    bytes32[] releases; // member i's release: a `VERSION` entry id on member i's chain, one per kind member
    bytes32[] kernels; // member i's kernel: a `VERSION` entry id of the kernel line on member i's chain, one per kind member
    bytes32 profile; // the `PROFILE` entry's id
    bytes[] params; // member i's params, abi-encoded, one per kind member
}

/// What the builder hands each member's logic when the member is initialised.
struct MemberInit {
    bytes32 kind; // the `KIND` entry's id
    KindMember[] members; // the kind's members
    address[] addresses; // every member's address, in the kind's order
    uint8 index; // this member's index in the kind
    bytes profile; // the `PROFILE` entry's data
    bytes params; // this member's params
    uint256 amount; // the hub's first capital, already transferred to it; zero for a leg
    uint64 group; // the hub's execution group for its first run; zero for a leg
}

/// A USDC permit (EIP-2612) for the builder; `deadline` zero means none.
struct Permit {
    uint256 deadline;
    uint8 v;
    bytes32 r;
    bytes32 s;
}

/// The member types a kind may list.
library MemberTypes {
    uint8 internal constant HUB = 1;
    uint8 internal constant AAVE_V3_ARBITRUM = 2;
    uint8 internal constant HYPERCORE = 3;
    uint8 internal constant AAVE_V3_ETHEREUM = 4;
    uint8 internal constant SPARK_ETHEREUM = 5;
    uint8 internal constant HYPERLIQUID_PORTFOLIO_MARGIN = 6;

    /// Whether member type `t` is an AAVE V3 family leg.
    function isAave(uint8 t) internal pure returns (bool) {
        return t == AAVE_V3_ARBITRUM || t == AAVE_V3_ETHEREUM || t == SPARK_ETHEREUM;
    }
}

/// A Hyperliquid leg's side on its perp.
library Sides {
    uint8 internal constant LONG = 1;
    uint8 internal constant SHORT = 2;
}

/// Who stopped a run.
library StopBy {
    uint8 internal constant OWNER = 1; // the owner
    uint8 internal constant HATCH = 2; // anyone, once the registry stopped the run's group
    uint8 internal constant MEMBER = 3; // another member of the strategy
}

/// The owner's settings a strategy may change after its creation, each set at once by the owner at the
/// member it belongs to, wherever that member lives: the key names the setting. The hub's: its profile
/// (the value a `PROFILE` entry's id, which also switches every AAVE V3 family leg on the hub's chain),
/// its fast fee cap and its fee budget (bp). An AAVE V3 family leg's: its health floor (1e18 = 1), its
/// oracle bound, its daily loss budget, its fast fee cap and its debt conversions' cap (bp), and at a leg
/// on another chain than its hub its profile too. The Hyperliquid leg's (keys 20 to 29): its
/// order bound, its reduce band, its growth band, its fast fee cap, its fee budget (bp) and its leverage
/// cap (× 100). Every other parameter is fixed for the member's life.
library Settings {
    uint8 internal constant PROFILE = 1;
    uint8 internal constant HUB_FAST_FEE_CAP = 2;
    uint8 internal constant HUB_FEE_BUDGET = 3;
    uint8 internal constant AAVE_HEALTH_FLOOR = 10;
    uint8 internal constant AAVE_ORACLE_BOUND = 11;
    uint8 internal constant AAVE_DAILY_LOSS = 12;
    uint8 internal constant AAVE_FAST_FEE_CAP = 13;
    uint8 internal constant AAVE_DEBT_CAP = 14;
    uint8 internal constant HL_ORDER_BOUND = 20;
    uint8 internal constant HL_REDUCE_BOUND = 21;
    uint8 internal constant HL_GROW_BOUND = 22;
    uint8 internal constant HL_FAST_FEE_CAP = 23;
    uint8 internal constant HL_FEE_BUDGET = 24;
    uint8 internal constant HL_MAX_LEVERAGE = 25;
    uint8 internal constant PORTFOLIO_MARGIN_ORDER_BOUND = 30;
    uint8 internal constant PORTFOLIO_MARGIN_REDUCE_BOUND = 31;
    uint8 internal constant PORTFOLIO_MARGIN_GROW_BOUND = 32;
    uint8 internal constant PORTFOLIO_MARGIN_FAST_FEE_CAP = 33;
    uint8 internal constant PORTFOLIO_MARGIN_FEE_BUDGET = 34;
    uint8 internal constant PORTFOLIO_MARGIN_MAX_RATIO = 35;
    uint8 internal constant PORTFOLIO_MARGIN_MAX_SHORT_NTL = 36;
    uint8 internal constant PORTFOLIO_MARGIN_MAX_MISMATCH = 37;
}

// The most members a kind of this release has: its hub and up to 4 legs, on any chains. Every member's
// initialisation refuses more links; every member's links, its counters, a report's counters and the
// hub's member types and settlement are sized by it, so that the hub's loops over its legs stay small
// enough for its unwind never to run out of gas.
uint256 constant MAX_MEMBERS = 5;

/// The asset ids a report may name; the hub values each by its profile's pins. A short's id is
/// `keccak256("dltx.asset." ‖ its perp's coin)`, so BTC's is the perp "BTC"'s.
library Assets {
    bytes32 internal constant USD = keccak256("dltx.asset.USD");
    bytes32 internal constant ETH = keccak256("dltx.asset.ETH");
    bytes32 internal constant BTC = keccak256("dltx.asset.BTC");
    bytes32 internal constant WBTC = keccak256("dltx.asset.WBTC");
}

library Profiles {
    /// The short's reporting id from its perp's coin: `keccak256("dltx.asset." ‖ coin)`, the coin
    /// left-aligned in its word and cut at its first zero byte.
    function assetOf(bytes32 coin) internal pure returns (bytes32) {
        uint256 n;
        while (n < 32 && coin[n] != 0) ++n;
        bytes memory s = new bytes(n);
        for (uint256 i; i < n; ++i) {
            s[i] = coin[i];
        }
        return keccak256(abi.encodePacked("dltx.asset.", s));
    }

    /// A `PROFILE` entry's id: the registry's id for category 3 on the zero line with this data.
    function entryId(bytes memory data) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint8(3), bytes32(0), data));
    }

    /// A string as a left-aligned word: its first 32 bytes, zero beyond (a longer string is refused).
    function word(string memory s) internal pure returns (bytes32 w, bool fits) {
        bytes memory b = bytes(s);
        if (b.length > 32) return (bytes32(0), false);
        assembly ("memory-safe") {
            w := mload(add(b, 0x20))
        }
        if (b.length < 32) w &= ~bytes32(type(uint256).max >> (b.length * 8));
        return (w, true);
    }
}
