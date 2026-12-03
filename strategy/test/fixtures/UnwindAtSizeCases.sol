// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveV3LegState} from "../../src/AaveV3LegState.sol";
import {MemberState} from "../../src/MemberState.sol";
import {IAaveLegUnwind} from "../../src/interfaces/IAaveLeg.sol";
import {IAaveOracle, IAavePool, IERC20, IUniswapV3Pool} from "../../src/interfaces/Protocols.sol";

interface IAddressesAtSize {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
    function getACLManager() external view returns (address);
    function getPoolConfigurator() external view returns (address);
}

interface IConfiguratorAtSize {
    function setSupplyCap(address asset, uint256 cap) external;
    function setBorrowCap(address asset, uint256 cap) external;
}

interface IPoolTokens {
    function token0() external view returns (address);
}

interface IControlAtSize {
    function control() external view returns (uint64, uint64, bool, bool, bool, uint64, uint64);
}

/*
 * THE LONG AT SIZE: a stopped AAVE V3 family leg holding a large levered long, unwound by anyone's
 * permissionless steps on the real pools, under two rules a caller may follow for the step's chunks:
 *
 *   - the HALVING rule: the whole debt (chunk 0) and every idle asset (asset chunk 0) at first; after a
 *     step whose repayment through the receiver failed for its size (`BandCrossed`, `AboveBound`, or the
 *     router's "Too much requested"), half the chunk, never under $10; a chunk that held doubles back,
 *     below the size that last crossed;
 *   - the PAIRED rule: each step sells at most one pair ($100k less a 5% room for the price, at AAVE's
 *     prices): a debt chunk by the inverse of the leg's own collateral bound priced at a low reference
 *     (AAVE's price less the largest rate discount and the room), the halving rule below it, and an
 *     asset chunk, never zero, for what that bound leaves of the pair.
 *
 * And in two worlds: with no arbitrage (the pool left where each step leaves it) and with an arbitrageur
 * buying the pool back to AAVE's price before each step. Each step's line is logged: the chunks, the
 * pool's distance from AAVE's price, each part's outcome, the asset sold and its value, the debt and the
 * collateral left. A world names the leg and its markets, builds the position (`_build`) and stops it.
 */
abstract contract UnwindAtSizeCases is Test {
    /// The position: $12M of the asset supplied, the debt at the Balanced preset's distance from
    /// liquidation (12.5%: the debt is 87.5% of the liquidation-weighted collateral).
    uint256 internal constant NOTIONAL_USD6 = 12_000_000e6;
    uint256 internal constant DISTANCE_BP = 1_250;
    /// One pair, the room kept for the price, the reference's largest discount to AAVE's price.
    uint256 internal constant PAIR_SIZE_USD6 = 100_000e6;
    uint256 internal constant PAIR_PRICE_ROOM_BP = 500;
    uint256 internal constant MAX_RATE_DISCOUNT_BP = 1_000;
    /// The halving rule's floor, and how many earlier steps it looks back at for the size that crossed.
    uint256 internal constant CHUNK_MIN_USD6 = 10e6;
    uint256 internal constant LOOK_BACK = 8;
    /// When a run gives up: past this many steps, or after this many steps in a row that moved nothing.
    uint256 internal constant MAX_STEPS = 400;
    uint256 internal constant STALL_STEPS = 3;
    /// The asset's unit (WETH).
    uint256 internal constant UNIT = 1e18;
    uint256 internal constant DECIMALS = 18;
    address internal constant SINK = address(0xD15C);
    address internal constant STEPPER = address(0xBEEF07);

    // ── the world's ──────────────────────────────────────────────────────────────────────────────────

    function _live() internal view virtual returns (bool);
    function _leg() internal view virtual returns (address);
    /// The AAVE V3 family pool the leg is on.
    function _aavePool() internal view virtual returns (address);
    function _asset() internal view virtual returns (address);
    function _usdc() internal view virtual returns (address);
    /// USDC on the direct route, USDS on the PSM route.
    function _debtAsset() internal view virtual returns (address);
    /// The set's first pool, the one every sale runs on.
    function _swapPool() internal view virtual returns (address);
    /// The market's name in the log.
    function _market() internal pure virtual returns (string memory);
    /// The key's calls that build the position, then the leg's stop.
    function _asKey() internal view virtual returns (address);
    function _stop() internal virtual;

    modifier atSize() {
        if (!_live()) vm.skip(true);
        _;
    }

    // ── the cases ────────────────────────────────────────────────────────────────────────────────────

    function test_atSize_halving_noArbitrage() public atSize {
        _drive(false, false);
    }

    function test_atSize_halving_arbitrage() public atSize {
        Summary memory s = _drive(false, true);
        assertTrue(s.settled, "settles with the pool brought back between steps");
    }

    function test_atSize_paired_noArbitrage() public atSize {
        Summary memory s = _drive(true, false);
        assertLe(s.largestUsd6, PAIR_SIZE_USD6, "no step sells more than a pair");
    }

    function test_atSize_paired_arbitrage() public atSize {
        Summary memory s = _drive(true, true);
        assertTrue(s.settled, "settles with the pool brought back between steps");
        assertLe(s.largestUsd6, PAIR_SIZE_USD6, "no step sells more than a pair");
    }

    /// What the set's first pool buys of the asset down to each distance under AAVE's price, before
    /// anything is sold; and where the pool stands from that price.
    function test_atSize_depthCurve() public atSize {
        (uint256 pa, uint256 pu) = _prices();
        console2.log(string.concat("depth ", _market(), " | pool off AAVE (bp x100) ", vm.toString(_offBp100())));
        console2.log(string.concat("depth ", _market(), " | AAVE's price (8 decimals) ", vm.toString(pa)));
        uint16[10] memory bands = [uint16(5), 10, 15, 20, 25, 30, 40, 50, 75, 100];
        (uint160 p,,,,,,) = IUniswapV3Pool(_swapPool()).slot0();
        for (uint256 i; i < bands.length; ++i) {
            _logDepth("from AAVE's price", bands[i], _limitAt(pa, pu, bands[i]));
            _logDepth("from the pool's price", bands[i], _limitFrom(p, bands[i]));
        }
    }

    function _logDepth(string memory from, uint256 bandBp, uint160 limit) internal {
        uint256 snap = vm.snapshotState();
        (uint256 inAsset, uint256 outUsdc) = _sellTo(limit);
        vm.revertToState(snap);
        console2.log(
            string.concat(
                string.concat("depth ", _market(), " | ", from, " | ", vm.toString(bandBp)),
                string.concat(" bp | asset in ", _fmt(inAsset, DECIMALS, 3), " | USDC out ", _fmt(outUsdc, 6, 0))
            )
        );
    }

    /// The pool's price `p` with the asset `bandBp` cheaper.
    function _limitFrom(uint160 p, uint256 bandBp) internal view returns (uint160) {
        uint256 s = Math.sqrt((10_000 - bandBp) * 1e32);
        return uint160(_assetIsToken0() ? uint256(p) * s / 1e18 : uint256(p) * 1e18 / s);
    }

    // ── the position ─────────────────────────────────────────────────────────────────────────────────

    /// $12M of the asset given to the leg and supplied by the key, the debt borrowed to the Balanced
    /// distance, and every USDC and USDS the borrow left sent away (as the open sends them to the short's
    /// margin): the leg holds only its collateral and its debt. The pool's caps lifted so a position this
    /// size fits.
    function _build() internal {
        address leg = _leg();
        _liftCaps();
        (uint256 pa,) = _prices();
        uint256 qty = NOTIONAL_USD6 * 1e8 * UNIT / (pa * 1e6);
        deal(_asset(), leg, qty);
        vm.prank(_asKey());
        AaveV3Leg(payable(leg)).supply(qty);
        (uint256 coll8,,, uint256 lt,,) = IAavePool(_aavePool()).getUserAccountData(leg);
        (, uint256 pu) = _prices();
        uint256 debt6 = Math.mulDiv(coll8 * lt * (10_000 - DISTANCE_BP), 1e6, 10_000 * 10_000 * pu);
        vm.prank(_asKey());
        IAaveLegUnwind(leg).borrow(debt6);
        _sweep(_usdc());
        if (_debtAsset() != _usdc()) _sweep(_debtAsset());
        console2.log(
            string.concat(
                "build ",
                _market(),
                " | asset ",
                _fmt(qty, DECIMALS, 2),
                " | debt ",
                _fmt(_debt(), 6, 0),
                " | LT bp ",
                vm.toString(lt)
            )
        );
    }

    function _sweep(address token) internal {
        uint256 b = IERC20(token).balanceOf(_leg());
        if (b == 0) return;
        vm.prank(_leg());
        IERC20(token).transfer(SINK, b);
    }

    function _liftCaps() internal {
        IAddressesAtSize provider = IAddressesAtSize(IAddressesAtSize(_aavePool()).ADDRESSES_PROVIDER());
        address acl = provider.getACLManager();
        vm.mockCall(acl, abi.encodeWithSignature("isRiskAdmin(address)", address(this)), abi.encode(true));
        vm.mockCall(acl, abi.encodeWithSignature("isPoolAdmin(address)", address(this)), abi.encode(true));
        IConfiguratorAtSize(provider.getPoolConfigurator()).setSupplyCap(_asset(), 0);
        IConfiguratorAtSize(provider.getPoolConfigurator()).setBorrowCap(_debtAsset(), 0);
        vm.clearMockedCalls();
    }

    // ── the run ──────────────────────────────────────────────────────────────────────────────────────

    struct Summary {
        uint256 steps;
        bool settled;
        uint256 largestUsd6;
        uint256 crossed;
        uint256 offOracle;
        uint256 part4Sales;
        uint256 arbitrageUsdc;
    }

    struct Step {
        uint256 debtChunk;
        uint256 assetChunk;
        int256 offBp100;
        uint256 heldBefore;
        uint256 debtBefore;
        string part3;
        string part4;
        string part6;
        bool repaid;
        uint256 usdcOut;
        int256 offAfter;
    }

    /// Each step's debt chunk and whether its repayment through the receiver failed for its size.
    uint256[] internal chunks;
    bool[] internal crossedAt;

    /// What one step did, for the run's summary.
    struct Done {
        uint256 soldUsd6;
        bool crossed;
        bool offOracle;
        bool part4Sale;
        bool moved;
        uint256 arbitrageUsdc;
    }

    function _drive(bool paired, bool arbitrage) internal returns (Summary memory s) {
        string memory run = string.concat(_market(), paired ? " paired" : " halving", arbitrage ? " arb" : " no-arb");
        uint256 stall;
        for (uint256 i; i < MAX_STEPS; ++i) {
            if (!_unwinding()) {
                s.settled = true;
                break;
            }
            // each step in a frame of its own, so that its memory is not carried into the next
            Done memory d = this.atSizeStep(run, paired, arbitrage, i + 1);
            ++s.steps;
            s.arbitrageUsdc += d.arbitrageUsdc;
            if (d.soldUsd6 > s.largestUsd6) s.largestUsd6 = d.soldUsd6;
            if (d.crossed) ++s.crossed;
            if (d.offOracle) ++s.offOracle;
            if (d.part4Sale) ++s.part4Sales;
            stall = d.moved ? 0 : stall + 1;
            if (stall >= STALL_STEPS) break;
            // a block later, the clock held: AAVE's feeds switch their source with the time on a frozen
            // fork, which would move the band between steps with no market behind it
            vm.roll(block.number + 1);
        }
        if (!s.settled && !_unwinding()) s.settled = true;
        console2.log(
            string.concat(
                "summary ",
                run,
                " | steps ",
                vm.toString(s.steps),
                s.settled ? " | settled" : " | NOT settled",
                " | largest sale $",
                _fmt(s.largestUsd6, 6, 0),
                " | size failures ",
                vm.toString(s.crossed),
                " | off-oracle steps ",
                vm.toString(s.offOracle)
            )
        );
        console2.log(
            string.concat(
                "summary ",
                run,
                " | part 4 sales ",
                vm.toString(s.part4Sales),
                " | debt left ",
                _fmt(_debt(), 6, 0),
                " | asset left ",
                _fmt(_held(), DECIMALS, 3),
                " | arbitrage USDC ",
                _fmt(s.arbitrageUsdc, 6, 0)
            )
        );
    }

    /// The arbitrageur's turn (in the world that has one), then one step by the rule, logged.
    function atSizeStep(string calldata run, bool paired, bool arbitrage, uint256 n) external returns (Done memory d) {
        require(msg.sender == address(this), "the test's own call");
        if (arbitrage) d.arbitrageUsdc = _arbitrage();
        Step memory st;
        st.debtBefore = _debt();
        st.heldBefore = _held();
        st.offBp100 = _offBp100();
        (st.debtChunk, st.assetChunk) = paired ? _pairedChunks(st.debtBefore) : (_halvingChunk(st.debtBefore), 0);
        _step(st);
        st.offAfter = _offBp100();
        uint256 held = _held();
        uint256 debt = _debt();
        uint256 sold = st.heldBefore > held ? st.heldBefore - held : 0;
        (uint256 pa, uint256 pu) = _prices();
        d.soldUsd6 = sold * pa * 1e6 / (pu * UNIT);
        d.crossed = _isSize(st.part3);
        d.offOracle = _eq(st.part3, "PoolOffOracle") || _eq(st.part6, "PoolOffOracle");
        d.part4Sale = bytes(st.part3).length != 0 && bytes(st.part4).length == 0 && sold > 0;
        d.moved = sold > 0 || debt < st.debtBefore;
        chunks.push(st.debtChunk);
        crossedAt.push(d.crossed);
        _logStep(run, n, st, sold, d.soldUsd6, debt, held);
    }

    /// One step by a stranger, its parts' failures and its sales read from its logs.
    function _step(Step memory st) internal {
        vm.recordLogs();
        vm.prank(STEPPER);
        IAaveLegUnwind(_leg()).unwindStep(st.debtChunk, st.assetChunk);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 failed = keccak256("UnwindPartFailed(uint8,bytes)");
        bytes32 swapped = keccak256("Swapped(bool,uint256,uint256,uint256)");
        bytes32 repaid = keccak256("RepaidWithCollateral(uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != _leg()) continue;
            bytes32 t = logs[i].topics[0];
            if (t == failed) {
                (uint8 part, bytes memory reason) = abi.decode(logs[i].data, (uint8, bytes));
                string memory r = _reason(reason);
                if (part == 3) st.part3 = r;
                else if (part == 4) st.part4 = r;
                else if (part == 6) st.part6 = r;
            } else if (t == swapped) {
                (bool toUsdc,, uint256 out,) = abi.decode(logs[i].data, (bool, uint256, uint256, uint256));
                if (toUsdc) st.usdcOut += out;
            } else if (t == repaid) {
                st.repaid = true;
            }
        }
    }

    function _logStep(
        string memory run,
        uint256 n,
        Step memory st,
        uint256 sold,
        uint256 soldUsd6,
        uint256 debt,
        uint256 held
    ) internal view {
        console2.log(
            string.concat(
                string.concat("step ", run, " | ", vm.toString(n), " | chunks ", _fmt(st.debtChunk, 6, 0), " / "),
                string.concat(
                    _fmt(st.assetChunk, DECIMALS, 3),
                    " | off bp x100 ",
                    vm.toString(st.offBp100),
                    " > ",
                    vm.toString(st.offAfter)
                ),
                string.concat(
                    " | p3 ", _outcome(st.part3, true), " | p4 ", _outcome(st.part4, bytes(st.part3).length != 0)
                ),
                string.concat(" | p6 ", _outcome(st.part6, true), " | sold ", _fmt(sold, DECIMALS, 3), " $"),
                string.concat(_fmt(soldUsd6, 6, 0), " | debt ", _fmt(debt, 6, 0), " | held ", _fmt(held, DECIMALS, 3)),
                string.concat(" | AAVE price ", _fmt(_priceNow(), 8, 2))
            )
        );
    }

    function _priceNow() internal view returns (uint256 pa) {
        (pa,) = _prices();
    }

    function _outcome(string memory failure, bool ran) internal pure returns (string memory) {
        if (!ran) return "-";
        return bytes(failure).length == 0 ? "ok" : failure;
    }

    // ── the two rules ────────────────────────────────────────────────────────────────────────────────

    /// The halving rule's chunk after the steps so far (0 = the whole debt).
    function _halvingChunk(uint256 debt) internal view returns (uint256) {
        uint256 n = chunks.length;
        if (n == 0 || debt == 0) return 0;
        uint256 last = chunks[n - 1];
        bool lastCrossed = crossedAt[n - 1];
        uint256 base = last == 0 || last > debt ? debt : last;
        if (lastCrossed) {
            uint256 half = base / 2;
            uint256 floor = half < CHUNK_MIN_USD6 ? CHUNK_MIN_USD6 : half;
            return floor >= debt ? debt : floor;
        }
        if (last == 0) return 0;
        uint256 doubled = base * 2;
        // the latest earlier step that crossed, within the look-back: the ceiling the doubling stays under
        for (uint256 k = 2; k <= LOOK_BACK && k <= n; ++k) {
            if (!crossedAt[n - k]) continue;
            uint256 ceiling = chunks[n - k] == 0 ? debt : chunks[n - k];
            if (doubled >= ceiling) return base >= debt ? 0 : base;
            break;
        }
        return doubled >= debt ? 0 : doubled;
    }

    /// The paired rule's chunks: the debt chunk whose collateral bound stays within a pair, the halving
    /// rule below it, and the asset chunk, never zero, for what that bound leaves of the pair.
    function _pairedChunks(uint256 debt) internal view returns (uint256 debtChunk, uint256 assetChunk) {
        (uint256 pa, uint256 pu) = _prices();
        (, uint16 bound,,,) = AaveV3Leg(payable(_leg())).limits();
        uint256 budget = PAIR_SIZE_USD6 * (10_000 - PAIR_PRICE_ROOM_BP) * pu * UNIT / (1e6 * 10_000 * pa);
        if (debt == 0) return (1, budget);
        uint256 low = pa * (10_000 - MAX_RATE_DISCOUNT_BP - PAIR_PRICE_ROOM_BP) / 10_000;
        uint256 most = (budget - 1) * low * 1e6 * 10_000 / (pu * UNIT * (10_000 + uint256(bound)));
        require(most > 0, "no debt chunk fits in a pair");
        uint256 halved = _halvingChunk(debt);
        debtChunk = halved == 0 || halved > most ? most : halved;
        uint256 c = debtChunk < debt ? debtChunk : debt;
        uint256 num = c * pu * UNIT * (10_000 + uint256(bound));
        uint256 den = low * 1e6 * 10_000;
        assetChunk = budget - (num + den - 1) / den;
    }

    /// Whether a part's failure is one a smaller chunk clears.
    function _isSize(string memory r) internal pure returns (bool) {
        return _eq(r, "BandCrossed") || _eq(r, "AboveBound") || _eq(r, "Too much requested");
    }

    // ── the pool ─────────────────────────────────────────────────────────────────────────────────────

    /// The arbitrageur: buys the asset on the pool back up to AAVE's price when it sits under it; the
    /// USDC it paid.
    function _arbitrage() internal returns (uint256 paid) {
        (uint256 pa, uint256 pu) = _prices();
        uint160 target = _limitAt(pa, pu, 0);
        (uint160 p,,,,,,) = IUniswapV3Pool(_swapPool()).slot0();
        bool t0 = _assetIsToken0();
        if (t0 ? p >= target : p <= target) return 0;
        // buying the asset: USDC in; the asset is token0 → one for zero
        (int256 a0, int256 a1) =
            IUniswapV3Pool(_swapPool()).swap(address(this), !t0, int256(1e15), target, abi.encode(true));
        paid = uint256(t0 ? a1 : a0);
    }

    /// A sale of the asset on the pool down to `limit`: what it paid and got.
    function _sellTo(uint160 limit) internal returns (uint256 inAsset, uint256 outUsdc) {
        bool t0 = _assetIsToken0();
        (uint160 p,,,,,,) = IUniswapV3Pool(_swapPool()).slot0();
        if (t0 ? p <= limit : p >= limit) return (0, 0);
        (int256 a0, int256 a1) =
            IUniswapV3Pool(_swapPool()).swap(address(this), t0, int256(1e30), limit, abi.encode(false));
        (int256 i, int256 o) = t0 ? (a0, a1) : (a1, a0);
        inAsset = uint256(i);
        outUsdc = uint256(-o);
    }

    /// The pool's callback: the owed token given to this contract and paid.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(msg.sender == _swapPool(), "not the pool");
        address t0 = IPoolTokens(msg.sender).token0();
        (address token, int256 owed) =
            amount0Delta > 0 ? (t0, amount0Delta) : (t0 == _asset() ? _usdc() : _asset(), amount1Delta);
        if (owed <= 0) return;
        deal(token, address(this), uint256(owed));
        IERC20(token).transfer(msg.sender, uint256(owed));
    }

    /// The pool's distance from AAVE's price, in hundredths of a bp: negative when the asset is cheaper
    /// on the pool.
    function _offBp100() internal view returns (int256) {
        (uint256 pa, uint256 pu) = _prices();
        uint256 target = _limitAt(pa, pu, 0);
        (uint160 p,,,,,,) = IUniswapV3Pool(_swapPool()).slot0();
        // the asset's price on the pool over AAVE's, 1e18 = equal
        uint256 r = _assetIsToken0() ? Math.mulDiv(p, 1e9, target) : Math.mulDiv(target, 1e9, p);
        return (int256(r * r) - 1e18) / 1e12;
    }

    /// The pool's price at AAVE's price less `bandBp` (the leg's own formula).
    function _limitAt(uint256 pIn, uint256 pUsdc, uint256 bandBp) internal view returns (uint160) {
        uint256 x = Math.sqrt(
            Math.mulDiv(pIn * (10_000 - bandBp) * 1e6, 1 << 192, pUsdc * 10_000 * 10 ** DECIMALS, Math.Rounding.Ceil),
            Math.Rounding.Ceil
        );
        return uint160(_assetIsToken0() ? x : Math.mulDiv(1 << 96, 1 << 96, x));
    }

    function _assetIsToken0() internal view returns (bool) {
        return IPoolTokens(_swapPool()).token0() == _asset();
    }

    // ── reads ────────────────────────────────────────────────────────────────────────────────────────

    /// AAVE's prices of the asset and of USDC (8 decimals).
    function _prices() internal view returns (uint256 pa, uint256 pu) {
        IAaveOracle o =
            IAaveOracle(IAddressesAtSize(IAddressesAtSize(_aavePool()).ADDRESSES_PROVIDER()).getPriceOracle());
        return (o.getAssetPrice(_asset()), o.getAssetPrice(_usdc()));
    }

    /// The debt in USDC units (a USDS debt rounded up to them), as the leg reads it.
    function _debt() internal view returns (uint256) {
        address v = IAavePool(_aavePool()).getReserveData(_debtAsset()).variableDebtTokenAddress;
        uint256 d = IERC20(v).balanceOf(_leg());
        return _debtAsset() == _usdc() ? d : (d + 1e12 - 1) / 1e12;
    }

    /// The asset the leg holds: supplied and idle.
    function _held() internal view returns (uint256) {
        address a = IAavePool(_aavePool()).getReserveData(_asset()).aTokenAddress;
        return IERC20(a).balanceOf(_leg()) + IERC20(_asset()).balanceOf(_leg());
    }

    function _unwinding() internal view returns (bool u) {
        (,,,, u,,) = IControlAtSize(_leg()).control();
    }

    // ── formatting ───────────────────────────────────────────────────────────────────────────────────

    /// A part's failure by name.
    function _reason(bytes memory r) internal pure returns (string memory) {
        if (r.length < 4) return "empty";
        bytes4 s = bytes4(r);
        if (s == AaveV3LegState.BandCrossed.selector) return "BandCrossed";
        if (s == AaveV3LegState.PoolOffOracle.selector) return "PoolOffOracle";
        if (s == AaveV3LegState.AboveBound.selector) return "AboveBound";
        if (s == AaveV3LegState.NoLiquidity.selector) return "NoLiquidity";
        if (s == AaveV3LegState.HealthFell.selector) return "HealthFell";
        if (s == AaveV3LegState.SwapShort.selector) return "SwapShort";
        if (s == AaveV3LegState.StalePrice.selector) return "StalePrice";
        if (s == AaveV3LegState.DebtRoute.selector) return "DebtRoute";
        if (s == MemberState.ZeroAmount.selector) return "ZeroAmount";
        if (s == bytes4(keccak256("Panic(uint256)")) && r.length == 36) {
            uint256 code;
            assembly ("memory-safe") {
                code := mload(add(r, 36))
            }
            return string.concat("Panic(", vm.toString(code), ")");
        }
        if (s == bytes4(keccak256("Error(string)"))) {
            bytes memory body = new bytes(r.length - 4);
            for (uint256 i; i < body.length; ++i) {
                body[i] = r[i + 4];
            }
            return abi.decode(body, (string));
        }
        return vm.toString(abi.encodePacked(s));
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    /// `x` of `decimals` decimals, with `places` of them shown.
    function _fmt(uint256 x, uint256 decimals, uint256 places) internal pure returns (string memory) {
        uint256 whole = x / 10 ** decimals;
        if (places == 0) return vm.toString(whole);
        uint256 frac = x % 10 ** decimals / 10 ** (decimals - places);
        bytes memory f = bytes(vm.toString(frac));
        while (f.length < places) {
            f = abi.encodePacked("0", f);
        }
        return string.concat(vm.toString(whole), ".", string(f));
    }
}
