// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IKernelLogic} from "./kernel/IKernelLogic.sol";
import {AaveStore} from "./AaveV3LegState.sol";
import {ISettingsLeg} from "./interfaces/IMember.sol";
import {OwnerSig} from "./kernel/OwnerSig.sol";
import {OwnerMessages} from "./lib/OwnerMessages.sol";
import {ProfileEntries} from "./lib/ProfileEntries.sol";
import {IRegistry} from "./registry/IRegistry.sol";
import {ControlStore, MemberState, TransferStore} from "./MemberState.sol";
import {MemberTransport} from "./MemberTransport.sol";
import {OwnerStore} from "./OwnerStore.sol";
import {MemberTypes, Profile, Settings} from "./Types.sol";

/// A member's own type, as its logic states it.
interface IMemberType {
    function MEMBER_TYPE() external view returns (uint8);
}

/*
 * The OWNER MODULE of a leg, run by DELEGATECALL in a leg's storage, one code for every leg type and every
 * chain: the owner's own entries at a leg. Every leg checks its owner itself, beside its hub or on
 * another chain alike: no member's owner speaks for another's.
 *
 * Each entry is the owner's call on the leg's chain, or the owner's signed message relayed by anyone
 * (`OwnerStore`: named to this leg on this chain at its owner generation, within its deadline, the
 * owner's signature, and a nonce above the last used). The call takes the next nonce as used, so the
 * message signed at it, not yet relayed, never lands after the call and undoes it. The run is the one
 * exception: its run number is its stream, so neither its message nor its call uses a nonce. The
 * owner's Stop and the transfer of its ownership are the kernel's, at every member; this module answers
 * the transfer's two hooks for the leg.
 * - Allow (`allow`, `allowSigned`, the hub's own the same): the leg's recorded run only (`WrongRun` for
 *   another; run 0 before any, after the owner's Stop of a leg with no run), and only at the leg's
 *   count of stops it names (`StaleStop` otherwise): the key may act again at this leg once it records
 *   a run; an unwind under way is left to clear itself. The count is `control()`'s `stopCount`,
 *   raised by every stop that changes something, so any stop since voids an Allow signed or decided
 *   before it.
 * - The run: the only way a leg learns its run and its group, beside its hub or on another chain alike.
 *   The owner signs one `Run` for every leg of the strategy (its creation's run within the creation's
 *   own signature), relayed to each leg by anyone; or the owner calls it at the leg. The leg takes a run
 *   above the one it records, with no position open, in a group not stopped. A refusal reverts and uses
 *   nothing, so the same message can be relayed again. A run never lifts a stop: the leg's stop, if
 *   any, stays until an Allow, and the hub hears of it again for the new run; the local exit stays the
 *   stop's own, gated on the group of the run the leg was revoked in and held until the Allow.
 * - The local exit of one named token (`localExitToken`), anyone's once the hatch is open and the leg is
 *   flat: the rest of the local exit is each leg type's own (`localExit`).
 *
 * THE SETTINGS of a leg, beside its hub or on another chain: its leg type's keys of `Settings`. Each
 * value is checked against the bounds of the leg's creation and the leg's other settings as they stand,
 * by the leg's own check, and is in force from the same call on. Nothing is set while the leg unwinds.
 * An AAVE V3 family leg on another chain than its hub also sets its profile (`PROFILE`, the value an
 * entry id): an open `PROFILE` entry of this chain's registry, with the underlying of the leg's profile
 * now and the leg's own section holding what the leg holds (its asset, aToken, decimals and holding),
 * which the switch checks again as at the leg's creation. A leg beside its hub refuses its own profile
 * (`NotHere`): the hub's profile switch moves the hub's pins and every AAVE V3 family leg beside it at
 * once.
 */
contract LegOwner is MemberTransport {
    /// The owner's profile switch at this leg (each other setting's event is the leg's own).
    event SettingApplied(uint8 key, bytes32 value);

    /// A leg beside its hub takes its profile from its hub's switch only.
    error NotHere();
    /// Two items of a `Run` name this leg on this chain.
    error NamedTwice();
    /// The run is not above the one this leg records.
    error StaleRun();

    /// No chain's address and no member type: the same code serves every leg type on every chain.
    constructor() MemberState(address(0), 0) {}

    /// The leg routes here every selector no other module of it claims: one not here is refused.
    fallback() external {
        revert Unsupported();
    }

    // ── Allow ────────────────────────────────────────────────────────────────────────────────────────

    /// The owner, by its call on this chain: the key of the leg's recorded run `runEpoch` may act again,
    /// if the leg's count of stops is still `stopCount`.
    function allow(uint64 runEpoch, uint64 stopCount) external delegated {
        _fromOwner();
        OwnerStore.useByCall();
        _allow(runEpoch, stopCount);
    }

    /// Anyone, with the owner's signed `Allow` for this leg at its owner generation: as `allow`, its nonce
    /// used.
    function allowSigned(OwnerMessages.Allow calldata m, bytes calldata sig) external delegated {
        OwnerStore.checkSigned(_owner(), m.chainId, m.member, m.generation, m.deadline, OwnerMessages.hash(m), sig);
        OwnerStore.useNonce(m.nonce);
        _allow(m.runEpoch, m.stopCount);
    }

    // ── the run ──────────────────────────────────────────────────────────────────────────────────────

    /// Anyone, with the owner's signed `Run` naming this leg (over `Create(configHash, r)` when
    /// `configHash` is not zero, the creation's signature): the leg records run `r.runEpoch` in
    /// `r.group`. Checked in this order: the deadline (`Expired`); exactly one item naming this leg on
    /// this chain (`NotNamed`, `NamedTwice`); that item's generation the owner's now (`StaleGeneration`);
    /// then as `recordRunByOwner`; and last the owner's signature (`NotOwner`). It takes no owner nonce: the run number is its stream.
    function recordRun(OwnerMessages.Run calldata r, bytes32 configHash, bytes calldata sig) external delegated {
        if (r.deadline < block.timestamp) revert OwnerStore.Expired();
        uint256 found = type(uint256).max;
        uint256 n = r.members.length;
        for (uint256 i; i < n; ++i) {
            OwnerMessages.RunMember calldata m = r.members[i];
            if (m.chainId != block.chainid || m.member != address(this)) continue;
            if (found != type(uint256).max) revert NamedTwice();
            found = i;
        }
        if (found == type(uint256).max) revert OwnerStore.NotNamed();
        if (r.members[found].generation != _generation()) revert OwnerStore.StaleGeneration();
        _admitRun(r.runEpoch, r.group);
        bytes32 h = configHash == bytes32(0) ? OwnerMessages.hash(r) : OwnerMessages.hashCreate(configHash, r);
        if (!OwnerSig.isOwnerSignature(_owner(), OwnerSig.digest(h), sig)) revert OwnerStore.NotOwner();
        _recordRun(r.runEpoch, r.group);
    }

    /// The owner, by its call on this chain: the leg records run `runEpoch` in `group`, checked as the
    /// signed form's run is. It takes no owner nonce.
    function recordRunByOwner(uint64 runEpoch, uint64 group) external delegated {
        _fromOwner();
        _admitRun(runEpoch, group);
        _recordRun(runEpoch, group);
    }

    /// A run the leg may record: above the run it records (`StaleRun`; any step up, so a leg that missed
    /// a run catches up at once), with no position open (`RunNotAdmitted`; idle cash does not
    /// count), in a group the registry has a key for (`NoKey`) and has not stopped, nor failed to say it
    /// did not (`GroupStopped`).
    function _admitRun(uint64 runEpoch, uint64 group) private view {
        if (runEpoch <= ControlStore.get().runEpoch) revert StaleRun();
        if (!_runAdmissible()) revert RunNotAdmitted();
        _checkAdmits(group);
    }

    /// Records the run and its group. A run never lifts a stop: a leg still revoked tells its hub a stop
    /// of the run it now records (softly: a failure is kept pending for `tellHub`), so a stop the hub
    /// never applied still reaches it; its local exit keeps its gate's group and its hold.
    function _recordRun(uint64 runEpoch, uint64 group) private {
        ControlStore.ControlLayout storage c = _lockedRecord(runEpoch, group);
        if (c.revoked) _tellHub(c.stopBy, true);
    }

    function _lockedRecord(uint64 runEpoch, uint64 group)
        private
        nonReentrant
        returns (ControlStore.ControlLayout storage c)
    {
        c = ControlStore.get();
        c.runEpoch = runEpoch;
        c.group = group;
        emit RunRecorded(runEpoch, group);
    }

    // ── the local exit of one token ──────────────────────────────────────────────────────────────────

    /// Anyone, under the local exit's gate (the leg revoked, its group stopped at the registry, the leg
    /// flat by its type's `exitReady()`): the leg's whole balance of `token`, any ERC-20 on this chain, to
    /// the owner, best-effort (`LocalExitPaid`; a refused transfer pays nothing). One transfer per call.
    /// Once flat the leg's position needs no token, so none is refused beyond the gate. Counted when it
    /// paid.
    function localExitToken(address token) external delegated nonReentrant {
        _localExitGate();
        if (_payLocal(token)) ++TransferStore.get().opCount;
    }

    // ── the settings ─────────────────────────────────────────────────────────────────────────────────

    /// The owner, by its call on this chain: setting `key` of this leg to `value`, checked and in force at
    /// once.
    function setSetting(uint8 key, bytes32 value) external delegated {
        _fromOwner();
        OwnerStore.useByCall();
        _set(key, value);
    }

    /// Anyone, with the owner's signed `SetSetting` for this leg: as `setSetting`, its nonce used.
    function setSettingSigned(OwnerMessages.SetSetting calldata m, bytes calldata sig) external delegated {
        OwnerStore.checkSigned(_owner(), m.chainId, m.member, m.generation, m.deadline, OwnerMessages.hash(m), sig);
        OwnerStore.useNonce(m.nonce);
        _set(m.key, m.value);
    }

    function _set(uint8 key, bytes32 value) private {
        if (ControlStore.get().unwinding) revert Unwinding();
        if (key == Settings.PROFILE) {
            if (_isLocal(0)) revert NotHere();
            ISettingsLeg(address(this)).switchProfile(_profileFor(value));
            emit SettingApplied(key, value);
        } else {
            ISettingsLeg(address(this)).applySetting(key, value);
        }
    }

    /// Profile `id` for this AAVE V3 family leg (`Unsupported` at another): an open `PROFILE` entry of
    /// this chain's registry, with the underlying of the leg's profile now, read from the registry that
    /// listed it (`profileRegistry`; else `BadProfile`). Its data; the leg's own switch checks its section.
    function _profileFor(bytes32 id) private view returns (bytes memory data) {
        if (!MemberTypes.isAave(IMemberType(address(this)).MEMBER_TYPE())) revert Unsupported();
        data = ProfileEntries.read(_registry(), id, true);
        AaveStore.AaveLayout storage s = AaveStore.get();
        Profile memory old = abi.decode(ProfileEntries.read(IRegistry(s.profileRegistry), s.profile, false), (Profile));
        if (abi.decode(data, (Profile)).underlying != old.underlying) revert BadProfile();
    }

    // ── the kernel's hooks of an ownership transfer ──────────────────────────────────────────────────

    /// The kernel, before an ownership transfer applies: the leg's links (its hub first), and whether
    /// every member lives on this chain.
    function kernelLinks() external view delegated returns (IKernelLogic.Link[] memory links, bool oneChain) {
        return _kernelLinks();
    }

    /// The kernel, once an ownership transfer applied: a leg keeps nothing of its owner's to drop.
    function kernelTransferred() external delegated {}

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// The highest owner nonce this leg used; 0 none yet.
    function lastOwnerNonce() external view delegated returns (uint64) {
        return OwnerStore.get().lastOwnerNonce;
    }
}
