// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {IAaveLegUnwind} from "./interfaces/IAaveLeg.sol";
import {IAavePool, IERC20} from "./interfaces/Protocols.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";

/// The rewards module's unwind part, reached through the leg.
interface IRewardPart {
    function rewardPart(uint8 part) external;
}

/*
 * The AAVE V3 leg's UNWIND RESIDUE MODULE, run by DELEGATECALL in a leg's storage: the permissionless
 * unwind's steps, its count of attempts at each residue, a reserve's collateral off, the move home and the
 * unwind's end; and the execution key's moves of the leg's own USDC to the other members. The unwind's
 * parts are the unwind debt module's (`AaveV3LegUnwindDebt`), each reached through the leg by the leg's
 * own call so that each fails alone; the reward's parts are the rewards module's.
 *
 * THE UNWIND brings the owner's collateral home as USDC, repaying the debt first. While the leg is
 * unwinding or revoked anyone drives it, `unwindStep` at a time: the reward's collateral off and the
 * reward sold within its band, then the debt module's parts in their order. The unwind ends by itself,
 * `Unwound`, at the step that leaves the leg settled; the key stays revoked until the owner allows it
 * again.
 *
 * SETTLED: no debt, the asset (supplied and idle) worth less than `DUST_VALUE` at AAVE's price, the USDC,
 * aUSDC and (on the `PSM` route) USDS at par together under `DUST_USDC`, the reward (idle and supplied)
 * under its dust; aUSDC, USDS, the reward and
 * the asset may each be QUARANTINED instead: once the unwind attempted it at three steps or more, the last
 * a day or more after the first, its balance never under the first attempt's (a pool beyond the band, a
 * stale price feed, a reserve frozen, paused or without liquidity, a wrapper that refuses USDS: whatever
 * holds it, every attempt fails alike). An attempt is a step that tried all of the residue, with the gas
 * its parts need, and moved none of it; a step that moved some of it starts its count afresh. Quarantined
 * residue does not hold the unwind open; the leg's `status` says it, and anyone may still sell or
 * withdraw it later. A new unwind counts its attempts afresh.
 *
 * THE LOCAL EXIT (`localExit`): once DLTX is gone (the registry stopped the leg's group, the escape
 * hatch's own read), the leg revoked and no debt left (`exitReady`), anyone may have the leg pay its owner
 * on this chain everything it holds there, as it is: USDC, aUSDC, the asset and its aToken, the reward and
 * its aToken where the profile has a rewards path, USDS where the deployment has it. No bridge, no fee,
 * nothing counted toward the hub: so a source, a pool or a bridge gone for good never strands it. While
 * the group runs the exit stays shut: a quarantine the owner could bring about alone (a pool pushed beyond
 * the band around each attempt) would otherwise take the whole long fee-free, and a venue gone for good
 * is answered by a new listing. The unwind need not have ended. From the first local exit on, the leg's
 * unwind sends nothing home; a late arrival is paid by the next call.
 */
contract AaveV3LegUnwindResidue is AaveV3LegDebt, AaveV3LegSwaps {
    /// Each reward part's gas, and the gas a step keeps for its other parts when the reward has work.
    uint256 internal constant REWARD_PART_GAS = 1_200_000;
    uint256 internal constant UNWIND_RESERVE_GAS = 2_700_000;
    uint256 internal constant REWARD_PROBE_GAS = 30_000;
    uint256 internal constant REWARD_REVERT_BYTES = 256;

    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    // ── the unwind: anyone, while unwinding or revoked ───────────────────────────────────────────────

    /// One step of the unwind (`debtChunk` of the debt, `assetChunk` of the asset at a time; 0 = all).
    /// Counted only when it changed a holding before its move home, so a step with nothing to do voids no
    /// reading; the move home (part 7) is a move between members, never counted.
    function unwindStep(uint256 debtChunk, uint256 assetChunk) external delegated nonReentrant {
        if (!_permissionless()) revert NotAllowed();
        bytes32 before = _reading();
        uint256[4] memory start = _residues();
        bool reward = _rewardWork();
        if (reward) {
            if (gasleft() < 2 * REWARD_PART_GAS + UNWIND_RESERVE_GAS) revert GasTooLow();
            _rewardPart(9);
            _rewardPart(8);
        }
        bool[4] memory tried = _tried(start, assetChunk, reward);
        _part(1, debtChunk);
        _part(2, debtChunk);
        if (!_part(3, debtChunk)) _part(4, debtChunk);
        _part(5, 0);
        _part(10, 0);
        _part(6, assetChunk);
        if (_reading() != before) ++TransferStore.get().opCount;
        _part(7, 0);
        _noteAttempts(start, tried);
        _endIfSettled();
    }

    /// The step's evidence at each residue (the reward, the asset, aUSDC, USDS), in this unwind (a new
    /// unwind counts afresh). A residue the step moved in part (its balance under the step's start) was
    /// recovered in part: its evidence starts afresh. One it left whole counts one failed attempt, if the
    /// step tried all of it (`tried`): with the gas its parts need, the asset at no smaller chunk than it
    /// held. The asset, aUSDC and USDS count only at a step that leaves no debt: until the debt is gone no
    /// part tries to bring them home, so a step that could not repay (a closed debt route, a pool beyond
    /// the band) is no attempt at them. The reward counts at every step that offered it.
    function _noteAttempts(uint256[4] memory start, bool[4] memory tried) internal {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint64 started = ControlStore.get().unwindStartedAt;
        if (s.attemptsFor != started) {
            delete s.attempts;
            s.attemptsFor = started;
        }
        uint256[4] memory held = _residues();
        bool debtFree = _debt() == 0;
        for (uint256 k; k < 4; ++k) {
            uint256 b = held[k];
            if (b < start[k]) {
                delete s.attempts[k];
                continue;
            }
            if (b == 0 || !tried[k] || (k != R_REWARD && !debtFree)) continue;
            if (b > type(uint128).max) b = type(uint128).max;
            AaveStore.Attempt storage a = s.attempts[k];
            if (a.count == 0 || b < a.firstBalance) (a.firstAt, a.firstBalance, a.count) = (uint40(block.timestamp), uint128(b), 0);
            a.lastAt = uint40(block.timestamp);
            if (a.count < type(uint8).max) ++a.count;
        }
    }

    /// The residues this step tries whole: the reward when it offered it; the others only with the gas
    /// the step's parts need (short of it, they may fail for the gas alone), the asset at no smaller
    /// chunk than it held (a sale of part of it is no attempt at all of it).
    function _tried(uint256[4] memory start, uint256 assetChunk, bool reward) internal view returns (bool[4] memory t) {
        t[R_REWARD] = reward;
        if (gasleft() < UNWIND_RESERVE_GAS) return t;
        t[R_ASSET] = assetChunk == 0 || assetChunk >= start[R_ASSET];
        (t[R_AUSDC], t[R_USDS]) = (true, true);
    }

    /// The residues the unwind counts its attempts at, by their index in `AaveStore.attempts`.
    function _residues() internal view returns (uint256[4] memory r) {
        r[R_REWARD] = _rewardHeld();
        r[R_ASSET] = _assetHeld();
        r[R_AUSDC] = IERC20(A_USDC).balanceOf(address(this));
        r[R_USDS] = _usdsHeld();
    }

    /// Anyone, while unwinding or revoked: the leg's own USDC to its hub, all but what still repays its
    /// debt. A move between members, never counted.
    function sendHome() external delegated nonReentrant {
        if (!_permissionless()) revert NotAllowed();
        _part7();
        _endIfSettled();
    }

    /// Flat for the local exit: no debt (as `runAdmissible`).
    function exitReady() external view delegated returns (bool) {
        return _debt() == 0;
    }

    /// Anyone, under the local exit's gate (the leg revoked, its group stopped at the registry, no debt;
    /// else `NotAllowed` or `GroupNotStopped`): everything the leg holds on this chain to its owner, each
    /// token whole and best-effort (a refused transfer leaves that token, never the others), each
    /// `LocalExitPaid`. Counted when anything left.
    function localExit() external delegated nonReentrant {
        _localExitGate();
        AaveStore.AaveLayout storage s = AaveStore.get();
        bool paid = _payLocal(USDC);
        paid = _payLocal(A_USDC) || paid;
        paid = _payLocal(s.asset) || paid;
        paid = _payLocal(s.aAsset) || paid;
        if (HAS_REWARDS) {
            paid = _payLocal(REWARD) || paid;
            paid = _payLocal(A_REWARD) || paid;
        }
        if (USDS != address(0)) paid = _payLocal(USDS) || paid;
        if (paid) ++TransferStore.get().opCount;
    }

    /// A reserve other than the asset switched off as the leg's collateral: the key's while the leg runs,
    /// anyone's while it is unwinding or revoked. The floor is kept whenever a debt is left (the key's,
    /// always), and anyone's switch never lowers the health factor while there is a debt. Counted only
    /// when it switched one off.
    function collateralOff(address asset) external delegated nonReentrant {
        bool open = _permissionless();
        if (!open) _checkExecution();
        if (asset == AaveStore.get().asset) revert BadAsset();
        if (_offAsCollateral(asset)) ++TransferStore.get().opCount;
    }

    function _part(uint8 part, uint256 arg) internal returns (bool ok) {
        try IAaveLegUnwind(address(this)).unwindPart(part, arg) {
            return true;
        } catch (bytes memory reason) {
            emit UnwindPartFailed(part, reason);
        }
    }

    /// A reward part, in the rewards module through the leg: its own gas cap, at most
    /// `REWARD_REVERT_BYTES` of its revert data kept.
    function _rewardPart(uint8 part) internal {
        bytes memory data = abi.encodeCall(IRewardPart.rewardPart, (part));
        bool ok;
        bytes memory reason;
        uint256 gasCap = REWARD_PART_GAS;
        uint256 maxCopy = REWARD_REVERT_BYTES;
        assembly ("memory-safe") {
            ok := call(gasCap, address(), 0, add(data, 0x20), mload(data), 0, 0)
            if iszero(ok) {
                let n := returndatasize()
                if gt(n, maxCopy) { n := maxCopy }
                reason := mload(0x40)
                mstore(reason, n)
                returndatacopy(add(reason, 0x20), 0, n)
                mstore(0x40, add(add(reason, 0x20), and(add(n, 31), not(31))))
            }
        }
        if (!ok) emit UnwindPartFailed(part, reason);
    }

    /// The unwind ends at the step that leaves the leg settled.
    function _endIfSettled() internal {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.unwinding) return;
        (bool settled,) = _settledNow(_debt());
        if (!settled) return;
        c.unwinding = false;
        emit Unwound(c.runEpoch);
    }

    /// What the leg holds, read in one block: a step that leaves it as it was changed nothing.
    function _reading() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _snapshot(),
                IERC20(A_USDC).balanceOf(address(this)),
                _rewardHeld(),
                IAavePool(POOL).getUserConfiguration(address(this))
            )
        );
    }

    // ── the unwind's reward admission, every read bounded ──────────────────────────────────────────

    function _rewardWork() internal view returns (bool) {
        if (!HAS_REWARDS) return false;
        if (_probeCollateral()) return true;
        uint256 a = _probeBalance(REWARD);
        uint256 b = _probeBalance(A_REWARD);
        return (a < REWARD_DUST ? a : REWARD_DUST) + (b < REWARD_DUST ? b : REWARD_DUST) >= REWARD_DUST;
    }

    function _probeCollateral() internal view returns (bool on) {
        bytes memory data = abi.encodeCall(IAavePool.getReserveData, (REWARD));
        uint256 gasCap = REWARD_PROBE_GAS * 2;
        address pool = POOL;
        uint256 id;
        bool ok;
        assembly ("memory-safe") {
            ok := staticcall(gasCap, pool, add(data, 0x20), mload(data), 0, 0)
            if and(ok, iszero(lt(returndatasize(), 0x100))) {
                returndatacopy(0, 0xe0, 0x20)
                id := mload(0)
            }
        }
        if (!ok || id > 127) return false;
        data = abi.encodeCall(IAavePool.getUserConfiguration, (address(this)));
        uint256 cfg;
        assembly ("memory-safe") {
            ok := staticcall(gasCap, pool, add(data, 0x20), mload(data), 0, 0)
            if and(ok, iszero(lt(returndatasize(), 0x20))) {
                returndatacopy(0, 0, 0x20)
                cfg := mload(0)
            }
        }
        return ok && (cfg >> (id * 2)) & 2 != 0;
    }

    function _probeBalance(address token) internal view returns (uint256 b) {
        bytes memory data = abi.encodeCall(IERC20.balanceOf, (address(this)));
        uint256 gasCap = REWARD_PROBE_GAS;
        assembly ("memory-safe") {
            let ok := staticcall(gasCap, token, add(data, 0x20), mload(data), 0, 0)
            if and(ok, iszero(lt(returndatasize(), 32))) {
                returndatacopy(0, 0, 32)
                b := mload(0)
            }
        }
    }

    // ── the execution key's moves between members ────────────────────────────────────────────────────

    /// The leg's USDC to member `k` once it is ready; Circle's fee charged to the 24-hour loss budget.
    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external delegated onlyExecution nonReentrant {
        uint256 equity = _equity();
        uint256 fee = _send(k, amount, fast, maxFee, AaveStore.get().fastFeeCapBp);
        if (fee > 0) _charge(fee * _price(USDC) / 1e6, equity);
    }
}
