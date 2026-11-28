// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveV3LegLever} from "../../src/AaveV3LegLever.sol";
import {AaveV3LegReadings} from "../../src/AaveV3LegReadings.sol";
import {AaveV3LegState} from "../../src/AaveV3LegState.sol";
import {MemberState} from "../../src/MemberState.sol";
import {IAaveOracle, IAavePool, IERC20, IScaledBalance, IUsdsPsmWrapper} from "../../src/interfaces/Protocols.sol";

interface IAddressesForLever {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
    function getACLManager() external view returns (address);
    function getPoolConfigurator() external view returns (address);
}

interface IConfiguratorForLever {
    function setSupplyCap(address asset, uint256 cap) external;
    function setBorrowCap(address asset, uint256 cap) external;
}

/*
 * The key's LEVER on a real pool, whatever the world: one flash loan to the leg itself, exactly the
 * quantity bought on the set's first pool, supplied, the debt borrowed, in one call. A world names the
 * leg, its key, its AAVE pool, its asset, its debt asset and the PSM wrapper when the leg is on the `PSM`
 * route, and funds the leg with USDC before each case.
 */
abstract contract LeverCases is Test {
    uint256 internal constant RAY = 1e27;
    /// The AAVE leg's storage namespace (`AaveStore.SLOT`): `lossDay` in slot 0 at byte 14, `lossToday` the
    /// low 96 bits of slot 1, `leverActive` slot 20 at byte 24 (`layout/Strategy.json`).
    bytes32 internal constant AAVE_SLOT = 0x9fc30920882ac34e26fc366af0bc1c8083276b4ff9092e862ba54546b8f81a00;
    uint256 internal constant QTY = 1 ether;
    /// A loan-to-value inside the worlds' 1.2 health floor (WETH's threshold about 0.83: at most about 69 %).
    uint256 internal constant LTV_BP = 6_000;

    function _lk() internal view virtual returns (address);
    function _lleg() internal view virtual returns (address);
    function _lpool() internal view virtual returns (address);
    function _lasset() internal view virtual returns (address);
    function _lusdc() internal view virtual returns (address);
    /// USDC on `DIRECT`, USDS on `PSM`.
    function _ldebtAsset() internal view virtual returns (address);
    /// Zero on `DIRECT`.
    function _lpsm() internal view virtual returns (address);
    function _llive() internal view virtual returns (bool);

    modifier leverFork() {
        if (!_llive()) vm.skip(true);
        _;
    }

    function _oracle() internal view returns (IAaveOracle) {
        return IAaveOracle(IAddressesForLever(IAddressesForLever(_lpool()).ADDRESSES_PROVIDER()).getPriceOracle());
    }

    /// The lever's figures for `qty` at `ltvBp`: the loan in USDC, the debt in its own units (USDS at the
    /// wrapper's fee out, rounded up), and the most the swap may spend (the leg's oracle bound on `qty`).
    function _figures(uint256 qty, uint256 ltvBp) internal view returns (uint256 loan, uint256 debt, uint256 maxIn) {
        IAaveOracle o = _oracle();
        uint256 value = qty * o.getAssetPrice(_lasset()) * 1e6 / (o.getAssetPrice(_lusdc()) * 1e18);
        loan = value * ltvBp / 10_000;
        (, uint16 bound,,,) = AaveV3Leg(payable(_lleg())).limits();
        maxIn = value * 10_000 / (10_000 - bound) - 1;
        if (_lpsm() == address(0)) {
            debt = loan;
        } else {
            uint256 tout = IUsdsPsmWrapper(_lpsm()).tout();
            debt = (loan * 1e12 * (1e18 + tout) + 1e18 - 1) / 1e18;
        }
    }

    function _lever(uint256 qty, uint256 loan, uint256 debt, uint256 maxIn) internal {
        vm.prank(_lk());
        AaveV3LegLever(_lleg()).lever(0, qty, loan, debt, maxIn);
    }

    function _aToken() internal view returns (address) {
        return IAavePool(_lpool()).getReserveData(_lasset()).aTokenAddress;
    }

    function _vDebt() internal view returns (address) {
        return IAavePool(_lpool()).getReserveData(_ldebtAsset()).variableDebtTokenAddress;
    }

    // ── the lever at its target ──────────────────────────────────────────────────────────────────────

    struct Before {
        uint256 aScaled;
        uint256 dScaled;
        uint256 usdc;
    }

    function _before() internal view returns (Before memory b) {
        address leg = _lleg();
        b = Before(
            IScaledBalance(_aToken()).scaledBalanceOf(leg),
            IScaledBalance(_vDebt()).scaledBalanceOf(leg),
            IERC20(_lusdc()).balanceOf(leg)
        );
    }

    function test_lever_buysExactlyTheQuantityAndOpensTheDebt() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        Before memory b = _before();
        uint256 g = gasleft();
        _lever(QTY, loan, debt, maxIn);
        emit log_named_uint("gas of one lever", g - gasleft());
        _checkScaled(b, debt);
        uint256 premium = (loan * IAavePool(_lpool()).FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
        assertLe(
            b.usdc - IERC20(_lusdc()).balanceOf(_lleg()),
            maxIn - loan + premium,
            "the leg's own USDC within the swap's room and the premium"
        );
        _checkAfter();
    }

    function _checkScaled(Before memory b, uint256 debt) internal view {
        address leg = _lleg();
        uint256 li = IAavePool(_lpool()).getReserveNormalizedIncome(_lasset());
        uint256 bi = IAavePool(_lpool()).getReserveNormalizedVariableDebt(_ldebtAsset());
        uint256 dIn = IScaledBalance(_vDebt()).scaledBalanceOf(leg) - b.dScaled;
        assertGe(IScaledBalance(_aToken()).scaledBalanceOf(leg) - b.aScaled, QTY * RAY / li, "exactly the quantity");
        assertLe(dIn, (debt * RAY + bi - 1) / bi, "the debt opened, at most");
        assertGe(dIn, debt * RAY / bi, "the debt opened, all of it");
    }

    function _checkAfter() internal view {
        address leg = _lleg();
        assertEq(IERC20(_lasset()).balanceOf(leg), 0, "nothing bought left idle");
        (uint64 floor,,,,) = AaveV3Leg(payable(leg)).limits();
        (,,,,, uint256 hf) = IAavePool(_lpool()).getUserAccountData(leg);
        assertGe(hf, floor, "above the floor");
        if (_lpsm() != address(0)) assertEq(IERC20(_ldebtAsset()).balanceOf(leg), 0, "no USDS left over");
    }

    function test_lever_twiceOnTheSamePosition() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        _lever(QTY, loan, debt, maxIn);
        (loan, debt, maxIn) = _figures(QTY / 2, LTV_BP);
        uint256 a0 = IScaledBalance(_aToken()).scaledBalanceOf(_lleg());
        _lever(QTY / 2, loan, debt, maxIn);
        uint256 li = IAavePool(_lpool()).getReserveNormalizedIncome(_lasset());
        assertGe(IScaledBalance(_aToken()).scaledBalanceOf(_lleg()) - a0, (QTY / 2) * RAY / li, "the second lever");
    }

    // ── refused ──────────────────────────────────────────────────────────────────────────────────────

    function test_lever_refusedToAnyoneButTheKey() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
    }

    function test_lever_refusedWhilePaused() public leverFork {
        vm.prank(_lk());
        AaveV3Leg(payable(_lleg())).pause(true);
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(_lk());
        vm.expectRevert(AaveV3LegState.IsPaused.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
    }

    function test_lever_refusedAboveTheBound() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(_lk());
        vm.expectRevert(AaveV3LegState.AboveBound.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn + maxIn / 100);
    }

    function test_lever_refusedForZerosAndAMaxInUnderTheLoan() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.startPrank(_lk());
        vm.expectRevert(MemberState.ZeroAmount.selector);
        AaveV3LegLever(_lleg()).lever(0, 0, loan, debt, maxIn);
        vm.expectRevert(MemberState.ZeroAmount.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, 0, debt, maxIn);
        vm.expectRevert(MemberState.ZeroAmount.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, 0, maxIn);
        vm.expectRevert(MemberState.ZeroAmount.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, loan - 1);
        vm.stopPrank();
    }

    function test_lever_refusedWithTheLegsCashShort() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        address leg = _lleg();
        // enough for the swap's room, one unit short of the premium on top of it
        uint256 premium = (loan * IAavePool(_lpool()).FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
        deal(_lusdc(), leg, maxIn - loan + premium - 1);
        vm.prank(_lk());
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        AaveV3LegLever(leg).lever(0, QTY, loan, debt, maxIn);
    }

    /// A borrow AAVE itself allows (75 % under WETH's maximum loan-to-value) that the owner's 1.2 floor
    /// refuses: the leg's own check, after the loan.
    function test_lever_refusedByTheOwnersFloor() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, 7_500);
        vm.prank(_lk());
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
    }

    function test_lever_refusedUnderTheFloor() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, 8_200);
        vm.prank(_lk());
        vm.expectRevert();
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
        assertEq(IERC20(_aToken()).balanceOf(_lleg()), 0, "nothing supplied");
    }

    function test_lever_refusedOverTheSupplyCap() public leverFork {
        _riskAdmin();
        IConfiguratorForLever(_configurator()).setSupplyCap(_lasset(), 1);
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(_lk());
        vm.expectRevert();
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
        assertEq(IERC20(_aToken()).balanceOf(_lleg()), 0, "nothing supplied");
    }

    function test_lever_refusedOverTheBorrowCap() public leverFork {
        _riskAdmin();
        IConfiguratorForLever(_configurator()).setBorrowCap(_ldebtAsset(), 1);
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(_lk());
        vm.expectRevert();
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
        assertEq(IERC20(_aToken()).balanceOf(_lleg()), 0, "nothing supplied");
    }

    /// More than the pool can sell: the price runs to its limit, the pool asks for far more than `maxIn`,
    /// and the leg's swap callback refuses to pay it.
    function test_lever_refusedWhenThePoolCannotDeliver() public leverFork {
        (address[] memory set,) = AaveV3LegReadings(_lleg()).poolSet();
        uint256 qty = IERC20(_lasset()).balanceOf(set[0]) + 1 ether;
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(qty, LTV_BP);
        deal(_lusdc(), _lleg(), maxIn);
        vm.prank(_lk());
        vm.expectRevert();
        AaveV3LegLever(_lleg()).lever(0, qty, loan, debt, maxIn);
        assertEq(IERC20(_aToken()).balanceOf(_lleg()), 0, "nothing supplied");
    }

    /// A loan above what the pool can lend, sized so that every check of the leg's own passes (the quantity
    /// worth more than the loan, the leg's cash enough): the pool refuses the flash loan itself, nothing moves.
    function test_lever_refusedPastTheFlashLiquidity() public leverFork {
        address aUsdc = IAavePool(_lpool()).getReserveData(_lusdc()).aTokenAddress;
        uint256 loan = IERC20(_lusdc()).balanceOf(aUsdc) + 1e6;
        IAaveOracle o = _oracle();
        // a quantity worth twice the loan
        uint256 qty = loan * 2 * o.getAssetPrice(_lusdc()) * 1e12 / o.getAssetPrice(_lasset());
        (,, uint256 maxIn) = _figures(qty, LTV_BP);
        uint256 premium = (loan * IAavePool(_lpool()).FLASHLOAN_PREMIUM_TOTAL() + 9_999) / 10_000;
        deal(_lusdc(), _lleg(), maxIn - loan + premium);
        uint256 debt = _lpsm() == address(0) ? loan : loan * 1e12 * 10_010 / 10_000;
        vm.prank(_lk());
        try AaveV3LegLever(_lleg()).lever(0, qty, loan, debt, maxIn) {
            fail();
        } catch (bytes memory r) {
            bytes4 sel = r.length >= 4 ? bytes4(r) : bytes4(0);
            assertTrue(
                sel != AaveV3LegState.AboveBound.selector && sel != AaveV3LegState.BadParams.selector
                    && sel != MemberState.ZeroAmount.selector && sel != MemberState.NotAllowed.selector
                    && sel != AaveV3LegState.SwapShort.selector,
                "refused by the pool, not by a check of the leg's"
            );
        }
        assertEq(IERC20(_aToken()).balanceOf(_lleg()), 0, "nothing supplied");
    }

    // ── the loss, once ───────────────────────────────────────────────────────────────────────────────

    /// The leg's equity as `_equity()` reads it, in AAVE's base units (8 decimals), plus its idle USDS.
    function _equityNow() internal view returns (uint256 e) {
        address leg = _lleg();
        IAaveOracle o = _oracle();
        (uint256 coll, uint256 owed,,,,) = IAavePool(_lpool()).getUserAccountData(leg);
        uint256 idle = IERC20(_lasset()).balanceOf(leg) * o.getAssetPrice(_lasset()) / 1e18
            + IERC20(_lusdc()).balanceOf(leg) * o.getAssetPrice(_lusdc()) / 1e6;
        e = coll + idle > owed ? coll + idle - owed : 0;
        if (_lpsm() != address(0)) e += IERC20(_ldebtAsset()).balanceOf(leg) * o.getAssetPrice(_ldebtAsset()) / 1e18;
    }

    function _lossToday() internal view returns (uint256) {
        return uint256(vm.load(_lleg(), bytes32(uint256(AAVE_SLOT) + 1))) & type(uint96).max;
    }

    function _leveredLoss(Vm.Log[] memory logs) internal view returns (uint256) {
        bytes32 topic = keccak256("Levered(uint256,uint256,uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == _lleg() && logs[i].topics[0] == topic) {
                (,,,, uint256 loss) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
                return loss;
            }
        }
        revert("no Levered");
    }

    /// The loss charged is the equity's measured change, once: the event's, the budget's increment and an
    /// independent reading of the equity before and after agree.
    function test_lever_chargesItsMeasuredLossOnce() public leverFork {
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        uint256 e0 = _equityNow();
        uint256 l0 = _lossToday();
        vm.recordLogs();
        _lever(QTY, loan, debt, maxIn);
        uint256 loss = _leveredLoss(vm.getRecordedLogs());
        uint256 e1 = _equityNow();
        assertGt(loss, 0, "a lever costs something: the pool's fee and the swap");
        assertEq(_lossToday() - l0, loss, "charged once, as the event says");
        assertApproxEqAbs(loss, e0 > e1 ? e0 - e1 : 0, 2, "the equity's measured change");
    }

    /// With the 24-hour budget already spent, a lever is refused against the equity before the loan.
    function test_lever_refusedOverTheBudget() public leverFork {
        (, , uint16 dailyLossBp,,) = _limitsOf();
        uint256 budget = _equityNow() * dailyLossBp / 10_000;
        bytes32 slot0 = bytes32(uint256(AAVE_SLOT));
        uint256 w = uint256(vm.load(_lleg(), slot0));
        uint256 dayMask = uint256(type(uint64).max) << 112;
        w = (w & ~dayMask) | ((block.timestamp / 1 days) << 112);
        vm.store(_lleg(), slot0, bytes32(w));
        vm.store(_lleg(), bytes32(uint256(AAVE_SLOT) + 1), bytes32(budget));
        (uint256 loan, uint256 debt, uint256 maxIn) = _figures(QTY, LTV_BP);
        vm.prank(_lk());
        vm.expectRevert(AaveV3LegState.OverBudget.selector);
        AaveV3LegLever(_lleg()).lever(0, QTY, loan, debt, maxIn);
    }

    /// On the `PSM` route, a debt borrowed at the owner's cap while the wrapper charges less leaves USDS over:
    /// it stays on the leg, is credited to the equity (no loss for it), and USDS the leg already held is not
    /// spent.
    function test_lever_psmCreditsTheUsdsItLeavesOver() public leverFork {
        if (_lpsm() == address(0)) return;
        (uint256 loan,, uint256 maxIn) = _figures(QTY, LTV_BP);
        uint256 debt = loan * 1e12 * 10_010 / 10_000; // the 10 bp cap
        deal(_ldebtAsset(), _lleg(), 10e18);
        uint256 e0 = _equityNow();
        vm.recordLogs();
        _lever(QTY, loan, debt, maxIn);
        uint256 loss = _leveredLoss(vm.getRecordedLogs());
        uint256 e1 = _equityNow();
        assertGe(IERC20(_ldebtAsset()).balanceOf(_lleg()), 10e18, "the USDS it held, untouched");
        assertApproxEqAbs(loss, e0 > e1 ? e0 - e1 : 0, 2, "the leftover credited, nothing counted twice");
    }

    // ── the callback ─────────────────────────────────────────────────────────────────────────────────

    function test_callback_refusedCalledDirectly() public leverFork {
        bytes memory params = abi.encode(uint8(0), QTY, uint256(1e6), uint256(1e6), uint256(2e6));
        vm.prank(_lpool());
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), 1e6, 0, _lleg(), params);
        vm.prank(address(0xBEEF));
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), 1e6, 0, _lleg(), params);
    }

    /// A flash loan someone else starts, naming the leg as its receiver: refused (its initiator is not the
    /// leg, and no lever is under way).
    function test_callback_refusedForAFlashLoanSomeoneElseStarts() public leverFork {
        bytes memory params = abi.encode(uint8(0), QTY, uint256(1e6), uint256(1e6), uint256(2e6));
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        IAavePool(_lpool()).flashLoanSimple(_lleg(), _lusdc(), 1e6, params, 0);
    }

    /// The callback as the pool would call it during a real lever: the phase set, the leg holding the loan.
    function _armed() internal returns (bytes memory params, uint256 loan) {
        uint256 debt;
        uint256 maxIn;
        (loan, debt, maxIn) = _figures(QTY, LTV_BP);
        params = abi.encode(uint8(0), QTY, loan, debt, maxIn);
        bytes32 slot = bytes32(uint256(AAVE_SLOT) + 20);
        vm.store(_lleg(), slot, bytes32(uint256(vm.load(_lleg(), slot)) | (uint256(1) << 192)));
        deal(_lusdc(), _lleg(), IERC20(_lusdc()).balanceOf(_lleg()) + loan);
    }

    /// The valid callback runs its moves (so a refusal below is its own check's, not a later one's), and each
    /// field wrong alone is refused.
    function test_callback_refusesEachWrongFieldDuringALever() public leverFork {
        uint256 snap = vm.snapshotState();
        (bytes memory params, uint256 loan) = _armed();
        vm.prank(_lpool());
        assertTrue(AaveV3LegLever(_lleg()).executeOperation(_lusdc(), loan, 0, _lleg(), params), "valid: runs");
        assertGt(IERC20(_aToken()).balanceOf(_lleg()), 0, "valid: supplied");

        vm.revertToState(snap);
        (params, loan) = _armed();
        vm.prank(_lpool());
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), loan, 0, address(0xBEEF), params);

        vm.revertToState(snap);
        (params, loan) = _armed();
        vm.prank(_lpool());
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lasset(), loan, 0, _lleg(), params);

        vm.revertToState(snap);
        (params, loan) = _armed();
        vm.prank(_lpool());
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), loan + 1, 0, _lleg(), params);

        vm.revertToState(snap);
        (params, loan) = _armed();
        vm.prank(address(0xBEEF));
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), loan, 0, _lleg(), params);

        // and with no lever under way, the same valid call is refused
        vm.revertToState(snap);
        (params, loan) = _armed();
        bytes32 slot = bytes32(uint256(AAVE_SLOT) + 20);
        vm.store(_lleg(), slot, bytes32(uint256(vm.load(_lleg(), slot)) & ~(uint256(1) << 192)));
        vm.prank(_lpool());
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegLever(_lleg()).executeOperation(_lusdc(), loan, 0, _lleg(), params);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The configurator asks the ACL manager whether its caller is a risk or pool admin: answered yes for
    /// this test alone.
    function _riskAdmin() internal {
        address acl = IAddressesForLever(IAddressesForLever(_lpool()).ADDRESSES_PROVIDER()).getACLManager();
        vm.mockCall(acl, abi.encodeWithSignature("isRiskAdmin(address)", address(this)), abi.encode(true));
        vm.mockCall(acl, abi.encodeWithSignature("isPoolAdmin(address)", address(this)), abi.encode(true));
    }

    function _limitsOf() internal view returns (uint64, uint16, uint16, uint16, bool) {
        return AaveV3Leg(payable(_lleg())).limits();
    }

    function _configurator() internal view returns (address) {
        return IAddressesForLever(IAddressesForLever(_lpool()).ADDRESSES_PROVIDER()).getPoolConfigurator();
    }
}
