// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {IAavePool, IERC20, IScaledBalance} from "./interfaces/Protocols.sol";
import {MemberState} from "./MemberState.sol";

/*
 * The AAVE V3 leg's LEVER MODULE, run by DELEGATECALL in a leg's storage: the execution key's lever, which
 * grows the long in one transaction. A flash loan of USDC from the leg's own pool to the leg itself; in the
 * pool's callback, exactly a quantity of the asset bought on a pool of the owner's set within the oracle
 * bound a purchase is held to, supplied, and an ordinary borrow by the leg for itself; the pool then pulls
 * back the loan and its premium. Its loss is charged to the 24-hour budget, and the health floor is kept.
 */
contract AaveV3LegLever is AaveV3LegDebt, AaveV3LegSwaps {
    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    /// The long levered in one transaction: `loan` USDC flash-loaned from the pool to the leg itself, and
    /// in the pool's callback (`executeOperation`) exactly `quantity` of the asset bought on pool
    /// `poolIndex` of the owner's set for at most `maxIn` USDC (the loan and the leg's own USDC), supplied,
    /// and `debt` borrowed by the leg for itself in the debt token's units (on the `PSM` route the USDS
    /// that buys back the loan's USDC at the wrapper, held to par less the owner's cap); the pool then pulls
    /// back the loan and its premium. Refused while paused (`IsPaused`), on a closed debt route
    /// (`DebtRoute`), for a zero `quantity`, `loan` or `debt` or a `maxIn` under the loan (`ZeroAmount`),
    /// for a `maxIn` above the oracle bound on `quantity` (`AboveBound`: the bound `_swap` holds a
    /// purchase to), and for the leg's own USDC under what it may spend (`BadParams`). Afterwards, in the
    /// units the pool accounts in: the aToken's scaled balance up by at least `quantity` at the liquidity
    /// index, the debt's by at most `debt` at the borrow index, the leg's own USDC down by at most `maxIn`
    /// less the loan plus the premium (else `NotAllowed`); the equity it lost charged once to the 24-hour
    /// budget, against the equity read before the loan; the health floor kept.
    function lever(uint8 poolIndex, uint256 quantity, uint256 loan, uint256 debt, uint256 maxIn)
        external
        delegated
        onlyExecution
        nonReentrant
        counted
    {
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (s.paused) revert IsPaused();
        bool converts = _converts();
        if (converts) _psmFee(false);
        if (quantity == 0 || quantity > uint256(type(int256).max) || loan == 0 || debt == 0 || maxIn < loan) {
            revert ZeroAmount();
        }
        _pool(poolIndex);
        {
            (, uint256 pr, uint256 pu) = _prices();
            if (maxIn * pu * _unit() * (10_000 - s.oracleBoundBp) > quantity * pr * 1e6 * 10_000) {
                revert AboveBound();
            }
        }
        uint256 premium = (loan * IAavePool(POOL).FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
        uint256 spend = maxIn - loan + premium;
        if (_usdcHeld() < spend) revert BadParams();

        // before anything moves: the equity `_charge` divides by, the idle USDS, the scaled balances
        uint256 equity = _equityHeld();
        address debtAsset = converts ? USDS : USDC;
        address debtToken = _debtToken();
        uint256[3] memory before = [
            IScaledBalance(s.aAsset).scaledBalanceOf(address(this)),
            IScaledBalance(debtToken).scaledBalanceOf(address(this)),
            IERC20(USDC).balanceOf(address(this))
        ];

        s.leverActive = true;
        IAavePool(POOL).flashLoanSimple(
            address(this), USDC, loan, abi.encode(poolIndex, quantity, loan, debt, maxIn), 0
        );
        if (s.leverActive) revert NotAllowed();

        // the deltas, in the units the pool accounts in
        uint256 spent;
        {
            uint256 aIn = IScaledBalance(s.aAsset).scaledBalanceOf(address(this)) - before[0];
            uint256 dIn = IScaledBalance(debtToken).scaledBalanceOf(address(this)) - before[1];
            uint256 li = IAavePool(POOL).getReserveNormalizedIncome(s.asset);
            uint256 bi = IAavePool(POOL).getReserveNormalizedVariableDebt(debtAsset);
            uint256 usdcNow = IERC20(USDC).balanceOf(address(this));
            spent = usdcNow < before[2] ? before[2] - usdcNow : 0;
            if (aIn < quantity * 1e27 / li || dIn > (debt * 1e27 + bi - 1) / bi || spent > spend) revert NotAllowed();
        }
        // the loss: the equity's measured change, read the same way before and after
        uint256 equityNow = _equityHeld();
        uint256 loss = equity > equityNow ? equity - equityNow : 0;
        _charge(loss, equity);
        _checkFloor();
        emit Levered(quantity, loan, debt, spent, loss);
    }

    /// The leg's equity as `_equity()` reads it, with its idle USDS on the `PSM` route at AAVE's price
    /// (`_equity()` does not count it), in AAVE's base units.
    function _equityHeld() internal view returns (uint256 e) {
        e = _equity();
        if (_converts()) e += IERC20(USDS).balanceOf(address(this)) * _price(USDS) / 1e18;
    }

    /// AAVE's flash-loan callback, during this leg's own lever only: from its pool, initiated by the leg,
    /// for the lever's USDC and amount, once (the phase cleared before any call out). Buys exactly the
    /// quantity, supplies it, borrows the debt for the leg itself (on the `PSM` route buying back the loan's
    /// USDC with it), and approves the loan and its premium back to the pool. Anything else `NotAllowed`.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        delegated
        returns (bool)
    {
        AaveStore.AaveLayout storage s = AaveStore.get();
        (uint8 poolIndex, uint256 quantity, uint256 loan, uint256 debt, uint256 maxIn) =
            abi.decode(params, (uint8, uint256, uint256, uint256, uint256));
        if (
            msg.sender != POOL || !s.leverActive || initiator != address(this) || asset != USDC || amount != loan
        ) revert NotAllowed();
        s.leverActive = false;

        (address uni,) = _pool(poolIndex);
        address a = s.asset;
        (, uint256 out) =
            _poolSwap(uni, !s.isToken0, -int256(quantity), maxIn, s.isToken0 ? MAX_SQRT_RATIO_MINUS_ONE : MIN_SQRT_RATIO_PLUS_ONE);
        if (out != quantity) revert SwapShort();
        IERC20(a).approve(POOL, quantity);
        IAavePool(POOL).supply(a, quantity, address(this), 0);
        IERC20(a).approve(POOL, 0);
        bool converts = _converts();
        IAavePool(POOL).borrow(converts ? USDS : USDC, debt, VARIABLE, 0, address(this));
        if (converts) _toUsdc(amount, debt);
        IERC20(USDC).approve(POOL, amount + premium);
        return true;
    }
}
