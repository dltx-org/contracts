// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IAavePool, IERC20, IUsdsPsmWrapper} from "./interfaces/Protocols.sol";
import {AaveStore, AaveV3LegState, IUsdsBack} from "./AaveV3LegState.sol";

/*
 * The AAVE V3 leg's DEBT: its repayment on either route (`DIRECT`: USDC as it is; `PSM`: converted to
 * USDS through Sky's PSM wrapper first, each conversion in a call on itself and held to par less the
 * owner's cap), the USDS above the debt bought back, a conversion's loss charged to the daily budget,
 * and the cash the debt needs, kept on the leg as the unwind's move home leaves the rest. Inherited by
 * the leg and its modules beside `AaveV3LegSwaps`; its state is `AaveStore`.
 */
abstract contract AaveV3LegDebt is AaveV3LegState {
    /// The debt repaid with at most `amount` of the leg's USDC: as it is on `DIRECT`; on `PSM` converted
    /// to USDS first (at the wrapper's fee in, no more than the debt needs beyond the USDS held), every
    /// USDS held then repaid up to the debt (a conversion's dust swept in), any USDS left above it bought
    /// back as USDC (`_usdsBack`). A closed route, or a conversion or fee read that fails (`DebtRoute`),
    /// refuses only when the leg holds no USDS: USDS it holds repays without the converter. `ZeroAmount`
    /// with nothing to repay or nothing to repay it with. Returns what the conversions lost against par,
    /// 18 decimals: the key's repay charges it to the 24-hour loss budget; the permissionless unwind
    /// charges nothing, held to the owner's `debtCapBp` alone, as its sales are to their band.
    function _repayDebt(uint256 amount) internal returns (uint256 loss) {
        if (!_converts()) {
            _repay(amount);
            return 0;
        }
        uint256 held = _usdcHeld();
        if (amount > held) amount = held;
        uint256 debt = IERC20(VDEBT_USDS).balanceOf(address(this));
        uint256 idle = IERC20(USDS).balanceOf(address(this));
        // the converter is read only to convert, in a self-call: its failing leaves the USDS held to repay
        if (debt > idle && amount > 0) {
            try IUsdsBack(address(this)).toDebtFor(amount, debt - idle) returns (uint256 l) {
                loss = l;
            } catch {
                if (idle == 0) revert DebtRoute();
            }
        }
        uint256 usds = IERC20(USDS).balanceOf(address(this));
        if (debt == 0 || usds == 0) revert ZeroAmount();
        IERC20(USDS).approve(POOL, usds);
        IAavePool(POOL).repay(USDS, usds, VARIABLE, address(this));
        IERC20(USDS).approve(POOL, 0);
        loss += _usdsBack();
    }

    /// USDS ABOVE THE DEBT never stays on the leg: once the debt is gone, every USDS it holds (a repay's
    /// excess, the receiver's rest, a gift) is bought back as USDC through the wrapper at par less the
    /// owner's cap, as many whole USDC units as it buys at the fee out. A refused conversion (the fee out
    /// above the cap, a halt, short of par, the wrapper failing) leaves the USDS where it is, for the next
    /// repay or unwind step to sweep: it never fails its caller. Its loss against par, 18 decimals.
    function _usdsBack() internal returns (uint256 loss) {
        uint256 idle = IERC20(USDS).balanceOf(address(this));
        if (idle == 0 || IERC20(VDEBT_USDS).balanceOf(address(this)) > 0) return 0;
        uint256 usdc = IERC20(USDC).balanceOf(address(this));
        try IUsdsBack(address(this)).usdsBack() {} catch {}
        uint256 gained = (IERC20(USDC).balanceOf(address(this)) - usdc) * PSM_SCALE;
        uint256 spent = idle - IERC20(USDS).balanceOf(address(this));
        loss = spent > gained ? spent - gained : 0;
    }

    /// A conversion's loss against par (18 decimals) charged to the 24-hour budget at USDC's price; a
    /// conversion at par charges nothing and checks nothing (as on `DIRECT`, a repay at par is never
    /// refused for the budget the key's sales spent).
    function _chargeConversion(uint256 loss, uint256 equity) internal {
        if (loss == 0) return;
        _charge(loss * _price(USDC) / 1e18, equity);
    }

    /// `amount` USDC sold to the wrapper for USDS, held to par; its loss against par, 18 decimals.
    function _toDebt(uint256 amount) internal returns (uint256) {
        uint256 usdc = IERC20(USDC).balanceOf(address(this));
        uint256 usds = IERC20(USDS).balanceOf(address(this));
        IERC20(USDC).approve(PSM, amount);
        IUsdsPsmWrapper(PSM).sellGem(address(this), amount);
        IERC20(USDC).approve(PSM, 0);
        return _atPar(
            (usdc - IERC20(USDC).balanceOf(address(this))) * PSM_SCALE, IERC20(USDS).balanceOf(address(this)) - usds
        );
    }

    /// `amount` USDC bought from the wrapper with at most `usdsMax` of the leg's USDS, held to par; its loss
    /// against par, 18 decimals.
    function _toUsdc(uint256 amount, uint256 usdsMax) internal returns (uint256) {
        uint256 usdc = IERC20(USDC).balanceOf(address(this));
        uint256 usds = IERC20(USDS).balanceOf(address(this));
        IERC20(USDS).approve(PSM, usdsMax);
        IUsdsPsmWrapper(PSM).buyGem(address(this), amount);
        IERC20(USDS).approve(PSM, 0);
        return _atPar(
            usds - IERC20(USDS).balanceOf(address(this)), (IERC20(USDC).balanceOf(address(this)) - usdc) * PSM_SCALE
        );
    }

    /// PAR, by balances, both sides in 18 decimals: what a conversion gave at least what it took less the
    /// owner's `debtCapBp`, else `DebtRoute`; what it lost against par.
    function _atPar(uint256 took, uint256 gave) internal view returns (uint256) {
        if (gave * 10_000 < took * (10_000 - AaveStore.get().debtCapBp)) revert DebtRoute();
        return took > gave ? took - gave : 0;
    }

    /// Repays a USDC debt with at most the leg's USDC.
    function _repay(uint256 amount) internal {
        uint256 held = _usdcHeld();
        if (amount > held) amount = held;
        if (amount == 0) revert ZeroAmount();
        IERC20(USDC).approve(POOL, amount);
        IAavePool(POOL).repay(USDC, amount, VARIABLE, address(this));
        IERC20(USDC).approve(POOL, 0);
    }

    /// The USDC buying `usdc` of debt at par: on `PSM` grossed up, rounded up, for a fee in at the owner's cap.
    function _grossed(uint256 usdc) internal view returns (uint256) {
        if (!_converts()) return usdc;
        uint256 net = 10_000 - uint256(AaveStore.get().debtCapBp);
        return (usdc * 10_000 + net - 1) / net;
    }

    /// The leg's USDC to its hub less what still repays the debt with its headroom, at the fee a conversion
    /// may charge (`_grossed`); never a revert (what fails waits for the next try).
    function _part7() internal {
        uint256 debt = _debt();
        uint256 keep = debt > 0 ? _grossed(_withHeadroom(debt)) : 0;
        uint256 held = _usdcHeld();
        _toHub(held > keep ? held - keep : 0);
    }
}
