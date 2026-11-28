// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState, IDecimals} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {AaveReserveData, IAavePool} from "./interfaces/Protocols.sol";
import {ISettingsLeg} from "./interfaces/IMember.sol";
import {ControlStore, MemberState} from "./MemberState.sol";
import {AaveSection, Assets, Profiles, Section, Settings} from "./Types.sol";

interface IDescription {
    function description() external view returns (string memory);
}

/// The rewards module's check of AAVE's source for a profile's asset, reached through the leg by the
/// market module's profile check.
interface ISourceCheck {
    function checkSource(address asset, address assetToPeg, address pegToBase) external view;
}

/*
 * The AAVE V3 leg's MARKET MODULE, run by DELEGATECALL in a leg's storage:
 * - the execution key's two sales of collateral, `swap` (either direction, either token order) and
 *   `repayWithCollateral`, each on the pool of the owner's set it names, bounded against the reference
 *   and charged to the 24-hour loss budget;
 * - the profile's section's facts on this chain, at an instance's creation (`checkSection`, the leg's
 *   own DELEGATECALL; AAVE's source is the rewards module's check, reached through the leg);
 * - the owner's profile switch (`switchProfile`): from the leg's hub on this chain, at the same owner
 *   and owner generation as the leg's, or, at a leg on another chain than its hub, from the leg's own
 *   owner module.
 */
contract AaveV3LegMarket is AaveV3LegDebt, AaveV3LegSwaps {
    /// The leg's section switched to the profile entry `profile`'s.
    event ProfileSwitched(bytes32 profile);

    // AAVE's reserve configuration bits (ReserveConfiguration)
    uint256 internal constant LTV_MASK = 0xFFFF;
    uint256 internal constant ACTIVE_BIT = 56;
    uint256 internal constant FROZEN_BIT = 57;
    uint256 internal constant PAUSED_BIT = 60;
    uint256 internal constant DEBT_CEILING_START = 212;
    uint256 internal constant DEBT_CEILING_MASK = (1 << 40) - 1;
    uint256 internal constant VIRTUAL_ACC_BIT = 252;

    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    // ── the execution key's sales ────────────────────────────────────────────────────────────────────

    /// The asset ↔ USDC on pool `poolIndex` of the owner's set, paid to the leg; `minOut` raised to the
    /// bound against the reference, the shortfall against AAVE's price charged to the 24-hour budget.
    function swap(uint8 poolIndex, bool assetToUsdc, uint256 amountIn, uint256 minOut)
        external
        delegated
        onlyExecution
        nonReentrant
        counted
        returns (uint256)
    {
        return _swap(poolIndex, assetToUsdc, amountIn, minOut, true);
    }

    /// Repays `debt` USDC (on the `PSM` route: the USDS that much USDC buys) with at most `maxCollateral` of
    /// the aToken through the receiver, atomically, at the fee tier of pool `poolIndex` of the owner's set.
    function repayWithCollateral(uint8 poolIndex, uint256 debt, uint256 maxCollateral)
        external
        delegated
        onlyExecution
        nonReentrant
        counted
    {
        _repayWithCollateral(poolIndex, debt, maxCollateral, true);
    }

    // ── the profile ──────────────────────────────────────────────────────────────────────────────────

    /// The leg's section of a profile, checked on this chain at the leg's creation, with `holding` the
    /// section's holding: reverts `BadProfile` unless the token's decimals are the section's (6 to 18),
    /// its aToken AAVE's, its order the section's; the reserve active, not frozen, not paused, a base LTV
    /// above zero, no debt ceiling, and virtual accounting exactly when the deployment reads it; AAVE's
    /// oracle a source of the section's kind and a positive price (with both pegged feeds, only where the
    /// deployment dates a pegged source, an adapter naming exactly those two feeds in that order; with
    /// none, a source answering rounds of its own); the token neither USDC, nor the reward, nor USDS
    /// where the deployment has the USDS route, nor its own aToken; the bound's floor 1 or more and within
    /// this market's ceiling; the holding a non-USD id; the source's age from 1 to 25 hours; the rate
    /// feed, when set, whose `description()` is the section's, and never beside a pegged source (whose
    /// answer already holds the rate). A creation never waits for a feed, so no feed's freshness is read.
    function checkSection(AaveSection memory p, bytes32 holding) public view delegated {
        address a = p.asset;
        if (
            a == address(0) || a == USDC || (HAS_REWARDS && a == REWARD) || a == p.aAsset
                || (USDS != address(0) && a == USDS)
                || p.aAsset == address(0) || (HAS_REWARDS && p.aAsset == A_REWARD) || p.assetDecimals < 6
                || p.assetDecimals > 18 || IDecimals(a).decimals() != p.assetDecimals || p.assetIsToken0 != (a < USDC)
                || p.minBoundBp == 0 || p.minBoundBp > MAX_ORACLE_BOUND_BP
                || holding == bytes32(0) || holding == Assets.USD
                || p.sourceMaxAge < 1 hours || p.sourceMaxAge > PRICE_MAX_AGE
                || (p.rateFeed != address(0) && p.assetToPeg != address(0))
        ) revert BadProfile();
        AaveReserveData memory r = IAavePool(POOL).getReserveData(a);
        uint256 c = r.configuration;
        if (
            r.aTokenAddress != p.aAsset || c & LTV_MASK == 0 || (c >> ACTIVE_BIT) & 1 == 0 || (c >> FROZEN_BIT) & 1 == 1
                || (c >> PAUSED_BIT) & 1 == 1 || (c >> DEBT_CEILING_START) & DEBT_CEILING_MASK != 0
                || ((c >> VIRTUAL_ACC_BIT) & 1 == 1) != VIRTUAL_LIQUIDITY
        ) revert BadProfile();
        // AAVE's source for the asset, of the section's kind (the rewards module's, through the leg)
        ISourceCheck(address(this)).checkSource(a, p.assetToPeg, p.pegToBase);
        if (p.rateFeed == address(0)) {
            if (p.rateDescription != bytes32(0) || p.rateMaxAge != 0) revert BadProfile();
        } else {
            (bytes32 d, bool fits) = Profiles.word(IDescription(p.rateFeed).description());
            if (!fits || d != p.rateDescription || d == bytes32(0) || p.rateMaxAge == 0) revert BadProfile();
        }
    }

    // ── the owner's profile switch ─────────────────────────────────────────────────────────────────────────

    /// The leg's hub on this chain, whose kernel must answer the leg's own owner and owner generation
    /// (else `OwnersDiffer`), or the leg itself (its owner module, on another chain than the hub's), for
    /// the owner's profile switch: the leg's section of `profile` checked as at the creation
    /// (`checkSection`, AAVE's source included) and stored, its asset, aToken, decimals and holding
    /// unchanged (else `BadProfile`), and the owner's oracle bound still at least the section's floor
    /// (else `BadParams`). Nothing while the leg unwinds (`Unwinding`).
    function switchProfile(bytes calldata profile) external delegated nonReentrant {
        if (msg.sender != address(this)) {
            _fromLocalHub();
            _sameOwner(msg.sender);
        }
        if (ControlStore.get().unwinding) revert Unwinding();
        (Section memory sec,) = _section(profile);
        AaveSection memory a = abi.decode(sec.data, (AaveSection));
        AaveStore.AaveLayout storage s = AaveStore.get();
        if (a.asset != s.asset || a.aAsset != s.aAsset || a.assetDecimals != s.decimals || sec.holding != s.holdingAsset) {
            revert BadProfile();
        }
        checkSection(a, sec.holding);
        bytes32 id = Profiles.entryId(profile);
        s.profile = id;
        s.profileRegistry = address(_registry());
        s.minBoundBp = a.minBoundBp;
        s.rateMaxAge = a.rateMaxAge;
        s.sourceMaxAge = a.sourceMaxAge;
        s.rateFeed = a.rateFeed;
        (s.assetToPeg, s.pegToBase) = (a.assetToPeg, a.pegToBase);
        ISettingsLeg(address(this)).checkSetting(Settings.AAVE_ORACLE_BOUND, bytes32(uint256(s.oracleBoundBp)));
        emit ProfileSwitched(id);
    }
}
