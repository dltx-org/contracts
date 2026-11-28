// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {IAavePool, IERC20} from "./interfaces/Protocols.sol";
import {LegStatus} from "./lib/StrategyMessages.sol";
import {MemberState, TransferStore} from "./MemberState.sol";
import {Assets, DebtRoutes, Holding, MAX_MEMBERS} from "./Types.sol";

/*
 * The AAVE V3 leg's READINGS MODULE, run by DELEGATECALL in a leg's storage: what the leg tells its hub
 * (`owed`, `status`, `holdings`, its report), its Circle mints, the views of what it stores (its asset
 * profile, its pool set, its debt route and whether that route is closed now, the owner's bounds, the
 * losses in the 24-hour window), and the execution key's borrow (its repay is the unwind debt module's).
 * It moves no holding but by the borrow and a Circle mint.
 *
 * SETTLED and OWED are the unwind's, read here as the unwind modules read them (see
 * `AaveV3LegUnwindResidue` and `AaveV3LegUnwindDebt`).
 */
contract AaveV3LegReadings is AaveV3LegDebt, AaveV3LegSwaps {
    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    // ── the readings ─────────────────────────────────────────────────────────────────────────────────

    /// The USDC the leg needs from its hub to repay its debt: the debt with its headroom less the leg's
    /// own USDC and its aUSDC, nothing while those cover the debt. The same figure as its status's. The
    /// debt is in USDC's units at par whatever its token (USDS rounded up): a conversion's fee is never
    /// counted as debt. On the `PSM` route the debt and its headroom are grossed up for the fee in at the
    /// owner's cap (`_grossed`), and the aUSDC counts for nothing: it repays only once withdrawn, which
    /// AAVE may refuse (a paused reserve, no liquidity), so until then the hub keeps the cash.
    function owed() external view delegated returns (uint256) {
        return _owed(_debt());
    }

    function _owed(uint256 debt) internal view returns (uint256) {
        if (debt == 0) return 0;
        uint256 have = _usdcHeld() + (_converts() ? 0 : IERC20(A_USDC).balanceOf(address(this)));
        return _grossed(debt) > have ? _grossed(_withHeadroom(debt)) - have : 0;
    }

    function status() external view delegated returns (LegStatus memory) {
        return _status();
    }

    /// The status, its debt read once: a leg with a debt is not settled, and nothing else is read then.
    function _status() internal view override returns (LegStatus memory) {
        uint256 debt = _debt();
        (bool settled, bool quarantined) = _settledNow(debt);
        return _legStatus(settled, quarantined, _owed(debt));
    }

    /// No position open, so the leg may take a run: no debt. What it holds without a debt (its asset,
    /// supplied or idle, cash, rewards) is no position: a run's key can only sell it or send it home.
    function runAdmissible() external view delegated returns (bool) {
        return _debt() == 0;
    }

    /// What the leg holds and moved, read now, in the one encoding its hub reads in every state: two
    /// holdings, the counters, the block, the block of its latest move, its count of operations.
    function holdings()
        external
        view
        delegated
        returns (
            Holding[] memory h,
            uint256[MAX_MEMBERS - 1] memory sent,
            uint256[MAX_MEMBERS - 1] memory received,
            uint64 observationBlock,
            uint64 lastMoveBlock,
            uint64 ops
        )
    {
        (h, observationBlock, lastMoveBlock) = _holdings();
        TransferStore.TransferLayout storage y = TransferStore.get();
        return (h, y.sentTo, y.receivedFrom, observationBlock, lastMoveBlock, y.opCount);
    }

    /// The collateral as the profile's holding (the aToken and the idle asset, scaled to 18 decimals);
    /// the USDC as `USD` (the leg's own and its aUSDC less the debt, 18 decimals; on the `PSM` route the
    /// idle USDS and the USDS debt at par).
    function _holdings() internal view override returns (Holding[] memory h, uint64, uint64) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        h = new Holding[](2);
        uint256 held = IERC20(s.aAsset).balanceOf(address(this)) + IERC20(s.asset).balanceOf(address(this));
        h[0] = Holding(s.holdingAsset, int256(held * 10 ** (18 - uint256(s.decimals))));
        int256 usd = int256(_usdcHeld() + IERC20(A_USDC).balanceOf(address(this)));
        if (_converts()) {
            usd = usd * 1e12 + int256(IERC20(USDS).balanceOf(address(this)))
                - int256(IERC20(VDEBT_USDS).balanceOf(address(this)));
        } else {
            usd = (usd - int256(IERC20(VDEBT_USDC).balanceOf(address(this)))) * 1e12;
        }
        h[1] = Holding(Assets.USD, usd);
        return (h, uint64(block.number), TransferStore.get().lastMoveBlock);
    }

    // ── the execution key's borrow ───────────────────────────────────────────────────────────────────

    /// USDC borrowed, above the floor. On the `PSM` route: USDS borrowed at the par of `amount` plus the
    /// wrapper's fee out, and exactly `amount` USDC bought with it, held to par; what the conversion lost
    /// against par is charged to the 24-hour loss budget, as the key's sales are.
    function borrow(uint256 amount) external delegated onlyExecution nonReentrant counted {
        if (AaveStore.get().paused) revert IsPaused();
        if (_converts()) {
            uint256 equity = _equity();
            uint256 usds = (amount * PSM_SCALE * (WAD + _psmFee(false)) + WAD - 1) / WAD;
            IAavePool(POOL).borrow(USDS, usds, VARIABLE, 0, address(this));
            _chargeConversion(_toUsdc(amount, usds), equity);
        } else {
            IAavePool(POOL).borrow(USDC, amount, VARIABLE, 0, address(this));
        }
        _checkFloor();
    }

    /// The leg's USDS above the debt bought back as USDC, as many whole USDC units as it buys at the
    /// wrapper's fee out, held to par; nothing with the fee out above the owner's cap or halted. The leg's
    /// own call only, from `_usdsBack`, so that a refused conversion or fee read fails alone and leaves
    /// the USDS in place.
    function usdsBack() external delegated onlySelf {
        uint256 idle = IERC20(USDS).balanceOf(address(this));
        uint256 tout = _psmRate(false);
        if (tout == type(uint256).max) return;
        uint256 amount = idle * WAD / ((WAD + tout) * PSM_SCALE);
        if (amount > 0) _toUsdc(amount, idle);
    }

    /// At most `amount` of the leg's USDC sold to the wrapper for USDS, never more than buys `short` USDS
    /// at the wrapper's fee in (`DebtRoute` with that fee above the owner's cap or halted); its loss
    /// against par, 18 decimals. The leg's own call only, from `_repayDebt`, so that a refused conversion
    /// or fee read fails alone and the USDS the leg holds still repays.
    function toDebtFor(uint256 amount, uint256 short) external delegated onlySelf returns (uint256 loss) {
        uint256 per = (WAD - _psmFee(true)) * PSM_SCALE;
        uint256 need = (short * WAD + per - 1) / per;
        if (amount > need) amount = need;
        if (amount > 0) loss = _toDebt(amount);
    }

    // ── the report and Circle's mints ────────────────────────────────────────────────────────────────

    /// The leg's report to its hub: the run's execution key's while the leg runs, anyone's otherwise
    /// (`_checkReporter`).
    function report() external delegated nonReentrant {
        _checkReporter();
        _report();
    }

    /// Anyone, in every state: a Circle mint bound to the leg, completed and counted.
    function receiveMint(bytes calldata message, bytes calldata attestation) external delegated nonReentrant {
        _receiveMint(message, attestation);
    }

    // ── what the leg stores ──────────────────────────────────────────────────────────────────────────

    /// The owner's pool set, in its order: each pool and its fee tier (Uniswap's units, 500 = 0.05 %). A
    /// sale names one by its index here; the unwind uses the first.
    function poolSet() external view returns (address[] memory pools, uint24[] memory fees) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 n = s.poolCount;
        pools = new address[](n);
        fees = new uint24[](n);
        for (uint256 i; i < n; ++i) {
            (pools[i], fees[i]) = (s.pools[i].pool, s.pools[i].fee);
        }
    }

    /// The owner's debt route (`DebtRoutes`), for the leg's life: the token it borrows (USDC, or USDS on
    /// `PSM`), the converter between it and USDC (Sky's PSM wrapper; zero on `DIRECT`) and the most a
    /// conversion may lose against par, bp.
    function debtRoute() external view returns (uint8 route, address debtToken, address converter, uint16 capBp) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (!_converts()) return (DebtRoutes.DIRECT, USDC, address(0), 0);
        return (DebtRoutes.PSM, USDS, PSM, s.debtCapBp);
    }

    /// The debt route is closed now (the leg's status `debt_route_closed`): on `PSM`, the wrapper halted or
    /// its fee either way above the owner's cap, so every conversion is refused alike until it opens
    /// again; never on `DIRECT`. A closed route quarantines nothing: the debt is no residue.
    function debtRouteClosed() external view returns (bool) {
        if (!_converts()) return false;
        return _psmRate(true) == type(uint256).max || _psmRate(false) == type(uint256).max;
    }

    /// The instance's stored section of its profile, with the profile's entry id (the asset is read here,
    /// never from the code).
    function assetProfile()
        external
        view
        returns (
            bytes32 id,
            address asset,
            uint8 decimals,
            address aAsset,
            bool assetIsToken0,
            bytes32 holdingAsset,
            uint16 minBoundBp,
            address rateFeed,
            uint32 rateMaxAge
        )
    {
        AaveStore.AaveLayout storage s = AaveStore.get();
        return (
            s.profile,
            s.asset,
            s.decimals,
            s.aAsset,
            s.isToken0,
            s.holdingAsset,
            s.minBoundBp,
            s.rateFeed,
            s.rateMaxAge
        );
    }

    /// The owner's bounds as they stand, and the key's pause.
    function limits()
        external
        view
        delegated
        returns (uint64 healthFloor, uint16 oracleBoundBp, uint16 dailyLossBp, uint16 fastFeeCapBp, bool paused)
    {
        AaveStore.AaveLayout storage s = AaveStore.get();
        return (s.healthFloor, s.oracleBoundBp, s.dailyLossBp, s.fastFeeCapBp, s.paused);
    }
}
