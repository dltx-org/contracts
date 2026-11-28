// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IKernelLogic} from "./kernel/IKernelLogic.sol";
import {HubFeeStore, HubReportStore, HubKindStore, HubState, HubUnwindStore} from "./HubState.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "./MemberState.sol";
import {IHubOwner} from "./interfaces/IHub.sol";
import {ISettingsLeg} from "./interfaces/IMember.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {PriceSourcePin} from "./lib/PriceSource.sol";
import {OwnerMessages} from "./lib/OwnerMessages.sol";
import {ProfileEntries} from "./lib/ProfileEntries.sol";
import {IRegistry} from "./registry/IRegistry.sol";
import {OwnerStore} from "./OwnerStore.sol";
import {AaveSection, HyperliquidSection, MemberTypes, Profile, Section, Settings} from "./Types.sol";

/*
 * The hub's OWNER MODULE: what the owner calls at its hub, run only by DELEGATECALL from a hub (its
 * fallback), in the hub's storage. Called directly, or through a hub never initialised, every function
 * refuses (`delegated`). Each write here is the owner's alone: a call from the address the kernel holds.
 * The hub checks its owner as each leg checks its own: the hub's entries act at the hub only, and each
 * leg takes its own Allow and its own settings at the leg.
 *
 *   - `addCapital`: the owner's USDC into the strategy's capital, a new run from empty;
 *   - `requestWithdraw`: the owner's request, a record for the execution key;
 *   - `allow`: the key may act again at the hub, on the hub's run and at its count of stops now, the
 *     same rule as at every leg (`WrongRun`, `StaleStop`);
 *   - `setSetting`: one of the hub's settings (`Settings`), checked and in force in the same call;
 *   - `setPayout`: the payout setting, in force at once (either way the money stays the owner's):
 *     collect, where the execution key pays the profit charged to the owner (`collect`, fee-free); or
 *     compound, where the profit stays invested. When and how much a collect pays is the execution
 *     key's choice, within the profit charged and not yet collected.
 *   - `resetReports`: a leg's report stream starts again, its next report kept whatever its number.
 *
 * It also answers the kernel's two hooks of an ownership transfer: the hub's links before it applies,
 * and the drop of the previous owner's withdraw request once it applied.
 *
 * SIGNED FORMS. An Allow, a withdraw request and a setting are also taken from the owner's signed
 * message, relayed by anyone (`...Signed`; `OwnerStore`: named to this hub on this chain at its owner
 * generation, within its deadline, the owner's signature, an ERC-1271 wallet's included), each then
 * exactly as the owner's call. Each needs a nonce above the hub's last used, which it becomes, so a newer
 * message voids every older one not yet used; a setting's `target` is the hub's index in its kind, 0.
 * The owner's own call of each takes the next nonce as used (`OwnerStore.useByCall`), so the message
 * signed at it, not yet relayed, never lands after the call and undoes it.
 *
 * THE SETTINGS. `key` a `Settings` key of the hub. Each value is checked against the bounds of the
 * hub's creation and its other settings as they stand, and is in force from the same call on. Only the
 * hub's fast fee cap, its fee budget and its profile are taken; any other key is refused
 * (`UnknownSetting`). Nothing is set while the strategy unwinds.
 *
 * THE PROFILE SWITCH is the one change that reaches several members at once (key `PROFILE`, the new
 * profile's registry entry id): an open `PROFILE` entry, holding what the strategy holds (the same
 * underlying and, for every section, its member type, its holding and its identity: an AAVE V3 family
 * section's asset, aToken and decimals, a Hyperliquid section's perp, coin and size decimals). It takes
 * the profile's pins at the hub as its creation does and switches the section of every AAVE V3 family
 * leg on this chain (AAVE V3 on Arbitrum or Ethereum, Spark), which checks it as at its own creation; a
 * leg on another chain switches its own. Members change owners one by one, so the hub takes the switch
 * only when every leg it reaches has the hub's owner and owner generation (`OwnersDiffer`), and each leg
 * checks the hub's in turn: all switch or none.
 */
contract HubOwner is HubState, IHubOwner {
    event SettingApplied(uint8 key, bytes32 value);
    event PayoutSettings(bool collect);

    error UnknownSetting();

    /// `usdc`: this chain's USDC.
    constructor(address usdc) MemberState(usdc, MemberTypes.HUB) {}

    /// The hub routes here every selector no other module of it claims: one not here is refused.
    fallback() external {
        revert Unsupported();
    }

    /// The highest owner nonce used at this hub; 0 none yet.
    function lastOwnerNonce() external view delegated returns (uint64) {
        return OwnerStore.get().lastOwnerNonce;
    }

    /// The owner, from its USDC: pulls exactly `amount` into the strategy's capital (the mark rises, no
    /// fee), after what reached the hub before it is taken in. From empty a new run starts in `group`;
    /// no leg is told (the owner's signed run, relayed once the start is final, tells each leg). While a
    /// run holds money, `group` must be its own. `CapitalAdded` is the pulled amount's one event.
    function addCapital(uint256 amount, uint64 group) external delegated nonReentrant {
        _fromOwner();
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (c.unwinding) revert Unwinding();
        if (c.revoked) revert Revoked();
        if (amount == 0) revert ZeroAmount();
        if (!c.runActive || _settledNow()) _startRun(group);
        else if (group != c.group) revert WrongGroup();
        _sync();
        if (!IERC20(USDC).transferFrom(msg.sender, address(this), amount)) revert NotAllowed();
        TransferStore.get().booked += amount;
        _capital(amount);
        emit CapitalAdded(amount, group, c.runEpoch);
    }

    /// The owner asks for `amount` back (`type(uint256).max`: everything); a new request replaces the
    /// last. Paying the owner is the execution key's, and always allowed.
    function requestWithdraw(uint256 amount) external delegated {
        _fromOwner();
        OwnerStore.useByCall();
        _requestWithdraw(amount);
    }

    /// Anyone, with the owner's signed `RequestWithdraw` for this hub: as `requestWithdraw`, its nonce
    /// used.
    function requestWithdrawSigned(OwnerMessages.RequestWithdraw calldata m, bytes calldata sig)
        external
        delegated
    {
        OwnerStore.checkSigned(_owner(), m.chainId, m.member, m.generation, m.deadline, OwnerMessages.hash(m), sig);
        OwnerStore.useNonce(m.nonce);
        _requestWithdraw(m.amount);
    }

    function _requestWithdraw(uint256 amount) private {
        HubFeeStore.get().withdrawRequested = amount;
        emit WithdrawRequested(amount);
    }

    /// The owner, by its call: the key of the hub's run `runEpoch` may act again at the hub, if the hub's
    /// count of stops is still `stopCount`. Each leg takes its own Allow.
    function allow(uint64 runEpoch, uint64 stopCount) external delegated {
        _fromOwner();
        OwnerStore.useByCall();
        _allow(runEpoch, stopCount);
    }

    /// Anyone, with the owner's signed `Allow` for this hub at its owner generation: as `allow`, its nonce
    /// used.
    function allowSigned(OwnerMessages.Allow calldata m, bytes calldata sig) external delegated {
        OwnerStore.checkSigned(_owner(), m.chainId, m.member, m.generation, m.deadline, OwnerMessages.hash(m), sig);
        OwnerStore.useNonce(m.nonce);
        _allow(m.runEpoch, m.stopCount);
    }

    /// The kernel, before an ownership transfer applies: the hub's legs, and whether every member lives
    /// on this chain.
    function kernelLinks() external view delegated returns (IKernelLogic.Link[] memory links, bool oneChain) {
        return _kernelLinks();
    }

    /// The kernel, once an ownership transfer applied: the previous owner's request to withdraw is
    /// dropped, the request being the owner's.
    function kernelTransferred() external delegated {
        _dropWithdrawRequest();
    }

    /// The owner: collect (true) or compound, in force now.
    function setPayout(bool collect) external delegated {
        _fromOwner();
        HubFeeStore.get().collect = collect;
        emit PayoutSettings(collect);
    }

    /// The owner: link `k`'s report stream starts again, so its next report observed now or later is kept
    /// whatever its sequence number, and the stream goes on from it: a report forged ahead of the leg's
    /// own no longer holds them back, and an older one delivered late is never kept in its place. The
    /// report kept stays until then; Circle's nonces still refuse a message delivered twice.
    function resetReports(uint8 k) external delegated {
        _fromOwner();
        if (k >= MemberStore.get().linkCount) revert NotAllowed();
        HubReportStore.get().streamResetAt[k] = uint64(block.timestamp);
        emit ReportsReset(k);
    }

    /// The owner: what the unwind keeps at the hub for the legs' debts is released, so the next
    /// settlement pays it to the owner. No leg is declared settled: a debt still real at a leg on another
    /// chain is left to that leg's own unwind or to the owner. A later debt reading or report keeps cash
    /// again as before.
    function releaseDebtReserve() external delegated {
        _fromOwner();
        uint256 amount = _owedHere();
        MemberStore.MemberLayout storage m = MemberStore.get();
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            if (_isLocal(k)) u.owedSeen[k] = 0;
            else u.debtReleased[k] = true;
        }
        emit DebtReserveReleased(amount);
    }

    /// The payout settings in force.
    function payoutSettings() external view delegated returns (bool collect) {
        return HubFeeStore.get().collect;
    }

    // ── the owner's settings ─────────────────────────────────────────────────────────────────────────

    /// The owner: the hub's setting `key` to `value` (the profile: a registry entry id; a bp: a uint16),
    /// checked and in force at once.
    function setSetting(uint8 key, bytes32 value) external delegated nonReentrant {
        _fromOwner();
        OwnerStore.useByCall();
        _set(key, value);
    }

    /// Anyone, with the owner's signed `SetSetting` for this hub: as `setSetting`, its nonce used.
    function setSettingSigned(OwnerMessages.SetSetting calldata m, bytes calldata sig) external delegated nonReentrant {
        OwnerStore.checkSigned(_owner(), m.chainId, m.member, m.generation, m.deadline, OwnerMessages.hash(m), sig);
        OwnerStore.useNonce(m.nonce);
        _set(m.key, m.value);
    }

    /// The hub's own setting, or its profile, which switches every AAVE V3 family leg on this chain too.
    function _set(uint8 key, bytes32 value) private {
        if (ControlStore.get().unwinding) revert Unwinding();
        if (key == Settings.PROFILE) {
            _switchProfile(value);
        } else {
            if (key != Settings.HUB_FAST_FEE_CAP && key != Settings.HUB_FEE_BUDGET) revert UnknownSetting();
            _checkHubSetting(key, uint256(value));
            HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
            if (key == Settings.HUB_FAST_FEE_CAP) f.fastFeeCapBp = uint16(uint256(value));
            else f.feeBudgetBp = uint16(uint256(value));
        }
        emit SettingApplied(key, value);
    }

    /// The hub's own bounds in force: its fast fee cap and its fee budget, bp.
    function limits() external view delegated returns (uint16 fastFeeCapBp, uint16 feeBudgetBp) {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        return (f.fastFeeCapBp, f.feeBudgetBp);
    }

    /// The profile's registry entry id and the price pins the hub values with.
    function pricePins() external view delegated returns (bytes32 profile, PriceSourcePin[] memory pins) {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        return (f.profile, f.priceSources);
    }

    /// Whether link `k` is an AAVE V3 family leg on this chain, by the kind's member types.
    function _aaveHere(uint8 k) internal view returns (bool) {
        if (!_isLocal(k)) return false;
        uint8 t = HubKindStore.get().memberTypes[uint256(k) + 1];
        return MemberTypes.isAave(t);
    }

    /// The profile switch: its checks, the pins taken at the hub (its snapshot cleared, so no value spans
    /// the switch), every AAVE V3 family leg on this chain switched, each checking it. Each leg it reaches
    /// must have the hub's owner and owner generation (else `OwnersDiffer`), and checks the hub's in turn:
    /// one transaction, so every member switches or none.
    function _switchProfile(bytes32 id) internal {
        (bytes memory data, Profile memory p) = _profileSwitch(id);
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        _takeProfile(p, id);
        f.snapshotAt = 0;
        MemberStore.MemberLayout storage m = MemberStore.get();
        uint8 n = m.linkCount;
        for (uint8 k; k < n; ++k) {
            if (!_aaveHere(k)) continue;
            _sameOwner(m.links[k]);
            _relay(k, abi.encodeCall(ISettingsLeg.switchProfile, (data)));
        }
    }

    /// Profile `id`, an open `PROFILE` entry of the registry, holding what the hub's profile now holds (read
    /// from the registry that listed it, `profileRegistry`): its data, decoded. Else `BadProfile`.
    function _profileSwitch(bytes32 id) internal view returns (bytes memory data, Profile memory p) {
        data = ProfileEntries.read(_registry(), id, true);
        p = abi.decode(data, (Profile));
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        Profile memory old =
            abi.decode(ProfileEntries.read(IRegistry(f.profileRegistry), f.profile, false), (Profile));
        uint256 n = old.sections.length;
        if (p.underlying != old.underlying || p.sections.length != n) revert BadProfile();
        for (uint256 i; i < n; ++i) {
            Section memory a = old.sections[i];
            uint256 j;
            while (j < n && p.sections[j].memberType != a.memberType) ++j;
            if (j == n || p.sections[j].holding != a.holding || _identity(p.sections[j]) != _identity(a)) {
                revert BadProfile();
            }
        }
    }

    /// What a section's holding is: an AAVE V3 family section's asset, decimals and aToken, a Hyperliquid
    /// section's perp, coin and size decimals, any other section's whole data.
    function _identity(Section memory s) internal pure returns (bytes32) {
        uint8 t = s.memberType;
        if (t == MemberTypes.HYPERCORE) {
            HyperliquidSection memory h = abi.decode(s.data, (HyperliquidSection));
            return keccak256(abi.encode(h.perp, h.perpCoin, h.szDecimals));
        }
        if (MemberTypes.isAave(t)) {
            AaveSection memory a = abi.decode(s.data, (AaveSection));
            return keccak256(abi.encode(a.asset, a.assetDecimals, a.aAsset));
        }
        return keccak256(s.data);
    }
}
