// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegLever} from "./AaveV3LegLever.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {AaveV3LegMarket} from "./AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "./AaveV3LegReadings.sol";
import {AaveV3LegRewards} from "./AaveV3LegRewards.sol";
import {AaveV3LegUnwindDebt} from "./AaveV3LegUnwindDebt.sol";
import {AaveV3LegUnwindResidue} from "./AaveV3LegUnwindResidue.sol";
import {IAavePool, IERC20} from "./interfaces/Protocols.sol";
import {MemberBase} from "./MemberBase.sol";
import {ControlStore} from "./MemberState.sol";
import {AaveLegParams, AaveSection, DebtRoutes, MemberInit, Profiles, Section, Settings} from "./Types.sol";

/*
 * The AAVE V3 LEG (one code for every AAVE V3 family market and every asset): the strategy's long, an
 * AAVE V3 position, its profile's asset supplied and USDC borrowed (or USDS, converted to and from USDC at
 * par, on the owner's `PSM` debt route), held by this instance and operated by its run's execution key
 * within limits that survive that key's compromise: the health floor after
 * every borrow, withdrawal and e-mode change; every sale of collateral bounded per call against the
 * rate-adjusted reference and charged to a 24-hour loss budget at AAVE's price and, for the atomic
 * repay, measured afterwards and never lowering the health factor; money only to the strategy's other
 * members, while unwinding only to its hub, and by the local exit only to the owner.
 *
 * The market (its pool, its receiver, its sequencer feed, its rewards path, the widest bound an owner
 * may sign there) is this code's deployment data; the asset is the instance's stored section of its
 * profile; the Uniswap pools its sales may use are the owner's signed pool set, fixed at creation. Seven
 * modules, each its code hash checked here, all but the owner module their deployment too, run by DELEGATECALL in
 * this leg's storage: `AaveV3LegMarket` (the key's sales, the section's check, the profile switch), the
 * unwind debt module (the permissionless unwind's parts, and the key's repay with its conversion on the
 * `PSM` route), the unwind residue module (the unwind's steps, its attempts at each residue, the move
 * home, the unwind's end, the local exit, and the key's moves between members), the readings module (its readings for
 * the hub, its reports, its Circle mints, the views of its profile, its pool set, its debt route, the
 * owner's bounds and the loss window, and the key's borrow with its conversion on the `PSM` route), the
 * rewards module (the rewards path and its view, the pool set's check, the checks of AAVE's source), the
 * lever module (the key's lever: a flash loan to the leg itself, an exact buy, a supply and a borrow in one
 * call, and the pool's callback) and the owner module, one code for every leg (the owner's Allow, run and settings at this leg, by call or
 * signature, beside its hub or on another chain alike), which takes every selector no other module
 * claims and refuses one it does not know.
 */

/// The AAVE V3 leg's modules, each with its code hash.
struct AaveModules {
    address market;
    bytes32 marketHash;
    address unwindDebt;
    bytes32 unwindDebtHash;
    address unwindResidue;
    bytes32 unwindResidueHash;
    address readings;
    bytes32 readingsHash;
    address rewards;
    bytes32 rewardsHash;
    address owner;
    bytes32 ownerHash;
    address lever;
    bytes32 leverHash;
}

contract AaveV3Leg is MemberBase, AaveV3LegDebt, AaveV3LegSwaps {
    address public immutable MARKET;
    address public immutable UNWIND_DEBT;
    address public immutable UNWIND_RESIDUE;
    address public immutable READINGS;
    address public immutable REWARDS;
    address public immutable LEG_OWNER;
    address public immutable LEVER;

    constructor(AaveDeployment memory d, AaveModules memory m) MemberBase(d.usdc, d.memberType) AaveV3LegState(d) {
        _checkModule(m.market, m.marketHash);
        _checkModule(m.unwindDebt, m.unwindDebtHash);
        _checkModule(m.unwindResidue, m.unwindResidueHash);
        _checkModule(m.readings, m.readingsHash);
        _checkModule(m.rewards, m.rewardsHash);
        _checkModule(m.owner, m.ownerHash);
        _checkModule(m.lever, m.leverHash);
        bytes32 h = keccak256(abi.encode(d));
        if (
            AaveV3LegState(m.market).DEPLOYMENT() != h || AaveV3LegState(m.unwindDebt).DEPLOYMENT() != h
                || AaveV3LegState(m.unwindResidue).DEPLOYMENT() != h || AaveV3LegState(m.readings).DEPLOYMENT() != h
                || AaveV3LegState(m.rewards).DEPLOYMENT() != h || AaveV3LegState(m.lever).DEPLOYMENT() != h
        ) revert BadModule();
        MARKET = m.market;
        UNWIND_DEBT = m.unwindDebt;
        UNWIND_RESIDUE = m.unwindResidue;
        READINGS = m.readings;
        REWARDS = m.rewards;
        LEG_OWNER = m.owner;
        LEVER = m.lever;
    }

    function _module(bytes4 s) internal view override returns (address) {
        if (
            s == AaveV3LegMarket.swap.selector || s == AaveV3LegMarket.repayWithCollateral.selector
                || s == AaveV3LegMarket.switchProfile.selector
        ) return MARKET;
        if (s == AaveV3LegUnwindDebt.unwindPart.selector || s == AaveV3LegUnwindDebt.repay.selector) return UNWIND_DEBT;
        if (
            s == AaveV3LegUnwindResidue.unwindStep.selector || s == AaveV3LegUnwindResidue.collateralOff.selector
                || s == AaveV3LegUnwindResidue.sendHome.selector || s == AaveV3LegUnwindResidue.localExit.selector
                || s == AaveV3LegUnwindResidue.exitReady.selector
        ) return UNWIND_RESIDUE;
        if (
            s == AaveV3LegReadings.owed.selector || s == AaveV3LegReadings.status.selector
                || s == AaveV3LegReadings.holdings.selector || s == AaveV3LegReadings.report.selector
                || s == AaveV3LegReadings.receiveMint.selector || s == AaveV3LegReadings.assetProfile.selector
                || s == AaveV3LegReadings.poolSet.selector || s == AaveV3LegReadings.debtRoute.selector
                || s == AaveV3LegReadings.debtRouteClosed.selector || s == AaveV3LegReadings.borrow.selector
                || s == AaveV3LegReadings.usdsBack.selector || s == AaveV3LegReadings.runAdmissible.selector
                || s == AaveV3LegReadings.toDebtFor.selector
        ) return READINGS;
        if (
            s == AaveV3LegRewards.rewardPart.selector || s == AaveV3LegRewards.claimRewards.selector
                || s == AaveV3LegRewards.claimMerkl.selector || s == AaveV3LegRewards.swapReward.selector
                || s == AaveV3LegRewards.rewardPins.selector || s == AaveV3LegRewards.peggedLive.selector
                || s == AaveV3LegRewards.checkSource.selector || s == AaveV3LegRewards.checkPools.selector
        ) return REWARDS;
        if (s == AaveV3LegLever.lever.selector || s == AaveV3LegLever.executeOperation.selector) return LEVER;
        return LEG_OWNER;
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    /// The profile's section for this member type, its facts on this chain checked by the market module;
    /// `AaveLegParams`, exactly: a pool set the rewards module accepts for the section's asset
    /// (`checkPools`), the debt route `DIRECT` or `PSM` (`NoRoute` for another route, or for `PSM` on a
    /// market without its pair), and the owner's five settings within the bounds every later change is
    /// held to too (`checkSetting`: the health floor within its range, the bound at least the section's
    /// floor, above every pool's fee and within this market's ceiling, the loss budget and the fast fee
    /// within their caps, no conversion cap on `DIRECT` and at most `DEBT_CAP_CEILING_BP` on `PSM`);
    /// anything else `BadParams`. The pool set and the debt route are
    /// stored for good; the section until the owner's profile switch (from the hub on its chain, or from
    /// the leg's own owner module on another chain), the settings until the owner's change at the leg.
    function _initMember(MemberInit memory init) internal override {
        (Section memory sec,) = _section(init.profile);
        AaveSection memory a = abi.decode(sec.data, (AaveSection));
        _delegateTo(MARKET, abi.encodeCall(AaveV3LegMarket.checkSection, (a, sec.holding)));
        bytes memory params = init.params;
        if (params.length != 320) revert BadParams();
        AaveLegParams memory p = abi.decode(params, (AaveLegParams));
        (uint256 n, uint24[4] memory fees) = AaveV3LegRewards(address(this)).checkPools(a.asset, p.pools, p.oracleBoundBp);
        if (p.debtRoute != DebtRoutes.DIRECT && (p.debtRoute != DebtRoutes.PSM || PSM == address(0))) revert NoRoute();
        AaveStore.AaveLayout storage s = AaveStore.get();
        s.profile = Profiles.entryId(init.profile);
        s.profileRegistry = address(_registry());
        s.asset = a.asset;
        s.decimals = a.assetDecimals;
        s.isToken0 = a.assetIsToken0;
        s.minBoundBp = a.minBoundBp;
        s.rateMaxAge = a.rateMaxAge;
        s.sourceMaxAge = a.sourceMaxAge;
        s.aAsset = a.aAsset;
        s.rateFeed = a.rateFeed;
        (s.assetToPeg, s.pegToBase) = (a.assetToPeg, a.pegToBase);
        s.holdingAsset = sec.holding;
        s.poolCount = uint8(n);
        for (uint256 i; i < n; ++i) {
            s.pools[i] = AaveStore.SwapPool(p.pools[i], fees[i]);
        }
        s.debtRoute = p.debtRoute;
        _setSetting(Settings.AAVE_HEALTH_FLOOR, p.healthFloor);
        _setSetting(Settings.AAVE_ORACLE_BOUND, p.oracleBoundBp);
        _setSetting(Settings.AAVE_DAILY_LOSS, p.dailyLossBp);
        _setSetting(Settings.AAVE_FAST_FEE_CAP, p.fastFeeCapBp);
        _setSetting(Settings.AAVE_DEBT_CAP, p.debtCapBp);
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    /// The owner's setting `key` (`Settings`) changed to `value`.
    event SettingApplied(uint8 key, bytes32 value);

    /// Setting `key` at `value` within the bounds of the leg's creation, as it stands now (the one check
    /// of the creation and of every change): the health floor `MIN_HEALTH_FLOOR` to `MAX_HEALTH_FLOOR`;
    /// the oracle bound at least the section's floor, at most this market's ceiling and above every
    /// pool's fee in the set; the daily loss budget and the fast fee cap within their caps; the debt's
    /// conversion cap 0 on `DIRECT`, at most `DEBT_CAP_CEILING_BP` on `PSM`. Else `BadParams`; another key
    /// `Unsupported`.
    function checkSetting(uint8 key, bytes32 value) external view {
        _checkSetting(key, uint256(value));
    }

    /// The leg itself (its owner module, for the owner): setting `key` to `value`, checked here
    /// (`checkSetting`) and in force from the next call on; nothing while the leg unwinds (`Unwinding`).
    function applySetting(uint8 key, bytes32 value) external nonReentrant onlySelf {
        if (ControlStore.get().unwinding) revert Unwinding();
        _setSetting(key, uint256(value));
        emit SettingApplied(key, value);
    }

    function _checkSetting(uint8 key, uint256 v) internal view {
        AaveStore.AaveLayout storage s = AaveStore.get();
        bool bad;
        if (key == Settings.AAVE_HEALTH_FLOOR) {
            bad = v < MIN_HEALTH_FLOOR || v > MAX_HEALTH_FLOOR;
        } else if (key == Settings.AAVE_ORACLE_BOUND) {
            bad = v < s.minBoundBp || v > MAX_ORACLE_BOUND_BP;
            uint256 n = s.poolCount;
            for (uint256 i; i < n; ++i) {
                if (s.pools[i].fee / 100 >= v) bad = true;
            }
        } else if (key == Settings.AAVE_DAILY_LOSS) {
            bad = v > MAX_DAILY_LOSS_BP;
        } else if (key == Settings.AAVE_FAST_FEE_CAP) {
            bad = v > MAX_FAST_FEE_CAP_BP;
        } else if (key == Settings.AAVE_DEBT_CAP) {
            bad = v > (s.debtRoute == DebtRoutes.DIRECT ? 0 : DEBT_CAP_CEILING_BP);
        } else {
            revert Unsupported();
        }
        if (bad) revert BadParams();
    }

    function _setSetting(uint8 key, uint256 v) internal {
        _checkSetting(key, v);
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (key == Settings.AAVE_HEALTH_FLOOR) s.healthFloor = uint64(v);
        else if (key == Settings.AAVE_ORACLE_BOUND) s.oracleBoundBp = uint16(v);
        else if (key == Settings.AAVE_DAILY_LOSS) s.dailyLossBp = uint16(v);
        else if (key == Settings.AAVE_FAST_FEE_CAP) s.fastFeeCapBp = uint16(v);
        else s.debtCapBp = uint16(v);
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// The profile's asset only: the strategy's collateral.
    function supply(uint256 amount) external onlyExecution nonReentrant counted {
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (s.paused) revert IsPaused();
        address a = s.asset;
        IERC20(a).approve(POOL, amount);
        IAavePool(POOL).supply(a, amount, address(this), 0);
    }

    /// The asset or USDC, above the floor.
    function withdraw(address a, uint256 amount) external onlyExecution nonReentrant counted {
        if (a != AaveStore.get().asset && a != USDC) revert BadAsset();
        IAavePool(POOL).withdraw(a, amount, address(this));
        _checkFloor();
    }

    function setEMode(uint8 category) external onlyExecution nonReentrant counted {
        IAavePool(POOL).setUserEMode(category);
        _checkFloor();
    }

    /// The key's own switch: while on, its supply and borrow are refused; never protection, money between
    /// members, a sale or the unwind.
    function pause(bool on) external onlyExecution {
        AaveStore.get().paused = on;
        emit Paused(on);
    }

    /// The leg's own USDC to member `k` once it is ready: the unwind residue module's, which holds this
    /// call's checks.
    function send(uint8, uint256, bool, uint256) external {
        _delegate(UNWIND_RESIDUE);
    }

    /// The owner's bounds as they stand, and the key's pause: the readings module's.
    function limits() external view returns (uint64, uint16, uint16, uint16, bool) {
        _delegateView(READINGS);
    }

    /// The pools' callback, during this leg's own swap only, from the one pool that swap runs on, once:
    /// paid what it is owed of the token the swap's direction pays (the asset or USDC; the reward on the
    /// reward's pool), at most the swap's input, nothing owed of the other; a swap that filled nothing is
    /// owed nothing and paid nothing. Anything else `NotAllowed`.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        AaveStore.AaveLayout storage s = AaveStore.get();
        address pool = s.swapActive;
        bool zeroForOne = s.swapZeroForOne;
        (int256 owed, int256 other) = zeroForOne ? (amount0Delta, amount1Delta) : (amount1Delta, amount0Delta);
        if (pool == address(0) || msg.sender != pool || owed < 0 || other > 0 || uint256(owed) > s.swapMax) {
            revert NotAllowed();
        }
        s.swapActive = address(0);
        if (owed == 0) return;
        address token = pool == REWARD_POOL ? REWARD : (zeroForOne == s.isToken0 ? s.asset : USDC);
        if (!IERC20(token).transfer(pool, uint256(owed))) revert NotAllowed();
    }
}
