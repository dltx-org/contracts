// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {IAavePool, IERC20} from "./interfaces/Protocols.sol";
import {MemberState} from "./MemberState.sol";

/*
 * The AAVE V3 leg's UNWIND DEBT MODULE, run by DELEGATECALL in a leg's storage: the parts of the
 * permissionless unwind (`unwindPart`, the leg's own call from each step of the unwind residue module,
 * `AaveV3LegUnwindResidue`, which drives the unwind and ends it), and the execution key's repay: both
 * run the debt's conversions on the `PSM` route by the same shared internals (`AaveV3LegState`). Each
 * part runs on its own and a part that fails is logged by the step and waits for the next one.
 *
 * THE PARTS, by fixed rules that give no caller a choice of where money goes or at what price: the debt
 * repaid from the leg's own USDC and (on the `PSM` route) its idle USDS, from its aUSDC, then with its
 * collateral through the receiver, the pool's price inside the band before and after, else by a sale
 * within the band; every sale and every repay through the receiver on the first pool of the owner's set,
 * which no caller chooses; once no debt is left the collateral and the aUSDC withdrawn and the asset sold
 * within the band; then the leg's USDC to its hub, all but what still repays the debt.
 *
 * OWED is what the hub must send so that the leg can repay: nothing while the leg's own USDC and aUSDC
 * cover the debt, else the debt with its headroom less what the leg holds. Money the hub sent and that
 * landed is therefore never asked for again before it is spent.
 *
 * ON THE `PSM` ROUTE every repay above converts USDC to USDS first through the deployment's wrapper,
 * under the owner's cap, the same way on every attempt (the receiver converts its flash loan by the same
 * wrapper and cap). A CLOSED ROUTE (the wrapper halted, or its fee above the cap) fails every repay
 * alike: the collateral stays supplied, the debt accrues, nothing is quarantined (a debt is no residue),
 * and the unwind goes on when the route opens again.
 */
contract AaveV3LegUnwindDebt is AaveV3LegDebt, AaveV3LegSwaps {
    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    /// One part of `unwindStep`, the leg's own call only (so that it can fail on its own).
    function unwindPart(uint8 part, uint256 arg) external delegated onlySelf {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 debt = _debt();
        if (part == 1) {
            // the leg's USDC, and on the `PSM` route its idle USDS, which repays with no conversion
            uint256 held = _usdcHeld();
            if (debt > 0 && (held > 0 || _usdsHeld() > 0)) _repayDebt(held);
            else if (debt == 0 && _converts()) _usdsBack();
        } else if (part == 2) {
            if (debt > 0 && IERC20(A_USDC).balanceOf(address(this)) > 0) {
                // a USDS debt takes no aUSDC: withdrawn, converted, repaid
                if (_converts()) {
                    _withdrawAvailable(USDC, A_USDC);
                    _repayDebt(_usdcHeld());
                } else {
                    IAavePool(POOL).repayWithATokens(USDC, type(uint256).max, VARIABLE);
                }
            }
        } else if (part == 3 || part == 4) {
            if (debt == 0) return;
            uint256 chunk = arg == 0 || arg > debt ? debt : arg;
            uint256 coll = _collateralBound(chunk);
            uint256 held = IERC20(s.aAsset).balanceOf(address(this));
            if (coll > held) coll = held;
            if (part == 3) {
                // the receiver's swap takes no limit: the pool read before it and after it
                (address pool, uint24 fee) = _pool(0);
                (uint160 limit,,) = _bandLimit(fee);
                if (_beyond(_sqrtPrice(pool), limit, false, s.isToken0)) revert PoolOffOracle();
                _repayWithCollateral(0, chunk, coll, false);
                if (_beyond(_sqrtPrice(pool), limit, true, s.isToken0)) revert BandCrossed();
            } else {
                _repayBySale(_releasable(coll));
            }
        } else if (part == 5 || part == 10) {
            if (debt > 0) return;
            if (part == 5) _withdrawAvailable(s.asset, s.aAsset);
            else _withdrawAvailable(USDC, A_USDC);
        } else if (part == 6) {
            uint256 idle = IERC20(s.asset).balanceOf(address(this));
            if (idle > 0) _unwindSale(arg == 0 || arg > idle ? idle : arg);
        } else if (part == 7) {
            _part7();
        } else {
            revert Unsupported();
        }
    }

    /// Part 4's withdrawal capped at what AAVE lets go (the liquidation-weighted collateral above the
    /// debt, less 1 %, at AAVE's price, as if the asset counted in full) and at what the reserve holds:
    /// `NoLiquidity` when the reserve holds nothing.
    function _releasable(uint256 coll) internal view returns (uint256) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        address a = s.asset;
        (uint256 collateral, uint256 debtBase,, uint256 lt,,) = IAavePool(POOL).getUserAccountData(address(this));
        if (lt > 0) {
            uint256 weighted = collateral * lt / 10_000;
            uint256 free = weighted > debtBase ? (weighted - debtBase) * 99 / 100 * _unit() / _price(a) : 0;
            if (coll > free) coll = free;
        }
        if (coll == 0) return 0;
        uint256 avail = _available(a, s.aAsset);
        if (avail == 0) revert NoLiquidity();
        return coll < avail ? coll : avail;
    }

    /// Withdraws the aToken in full, or what the reserve holds: `NoLiquidity` when it holds nothing.
    function _withdrawAvailable(address a, address aToken) internal {
        uint256 bal = IERC20(aToken).balanceOf(address(this));
        if (bal == 0) return;
        uint256 avail = _available(a, aToken);
        if (avail == 0) revert NoLiquidity();
        IAavePool(POOL).withdraw(a, bal <= avail ? type(uint256).max : avail, address(this));
    }

    /// The fallback without the receiver: withdraw, sell what the band lets go, supply back the rest,
    /// repay from the leg's own USDC; the health factor afterwards never lower. A supply AAVE refuses (a
    /// frozen reserve) leaves the rest idle for part 6 rather than failing the part, which then stands if
    /// the repay alone kept the health factor.
    function _repayBySale(uint256 collateral) internal {
        if (collateral == 0) return;
        uint256 hfBefore = _health();
        address a = AaveStore.get().asset;
        uint256 got = IAavePool(POOL).withdraw(a, collateral, address(this));
        uint256 paid = _unwindSale(got);
        if (got > paid) {
            IERC20(a).approve(POOL, got - paid);
            try IAavePool(POOL).supply(a, got - paid, address(this), 0) {} catch {}
            IERC20(a).approve(POOL, 0);
        }
        _repayDebt(_usdcHeld());
        if (_health() < hfBefore) revert HealthFell();
    }

    /// A sale of the asset on the set's first pool at prices no worse than the band's limit on that pool
    /// (a partial fill accepted), its average no worse than the REFERENCE less `oracleBoundBp` on what was
    /// paid; refused while the pool is already at or beyond the limit. The event's loss is against AAVE's
    /// price.
    function _unwindSale(uint256 amountIn) internal returns (uint256 paid) {
        AaveStore.AaveLayout storage s = AaveStore.get();
        (address pool, uint24 fee) = _pool(0);
        (uint160 limit, uint256 pr, uint256 pu) = _bandLimit(fee);
        if (_beyond(_sqrtPrice(pool), limit, false, s.isToken0)) revert PoolOffOracle();
        uint256 out;
        (paid, out) = _poolSwap(pool, s.isToken0, int256(amountIn), amountIn, limit);
        // a pool with no liquidity inside the band pays nothing without reverting: a failed part, never a
        // part that succeeded at selling nothing
        if (paid == 0) revert ZeroAmount();
        uint256 unit = _unit();
        if (out < paid * pr * 1e6 * (10_000 - s.oracleBoundBp) / (pu * unit * 10_000)) revert SwapShort();
        uint256 valueIn = paid * _price(s.asset) / unit;
        uint256 valueOut = out * pu / 1e6;
        emit Swapped(true, paid, out, valueIn > valueOut ? valueIn - valueOut : 0);
    }

    // ── the execution key's repay ────────────────────────────────────────────────────────────────────

    /// USDC to the debt, at most the leg's USDC; on the `PSM` route converted to USDS first (`_repayDebt`), what its conversions lost against par charged to
    /// the 24-hour loss budget.
    function repay(uint256 amount) external delegated onlyExecution nonReentrant counted {
        if (!_converts()) return _repay(amount);
        uint256 equity = _equity();
        _chargeConversion(_repayDebt(amount), equity);
    }
}
