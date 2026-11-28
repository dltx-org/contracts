// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IHubFee, IHubUnwind, IHubValue} from "./interfaces/IHub.sol";
import {IERC20} from "./interfaces/Protocols.sol";
import {FeeMath} from "./lib/FeeMath.sol";
import {ControlStore, TransferStore} from "./MemberState.sol";
import {MemberBase} from "./MemberBase.sol";
import {HubFeeStore, HubReportStore, HubKindStore, HubState} from "./HubState.sol";
import {HubParams, MAX_MEMBERS, MemberInit, MemberTypes, Settings} from "./Types.sol";

/*
 * A strategy's HUB, on the chain its kind names: the strategy's account, with no market position and no market call of
 * any kind. It holds the owner's money between its legs, sends the legs their money, stores their
 * reports and pays the owner. Its legs are its links: on this chain reached by a call, on another by
 * Circle's messages. A leg's links are every other member in member order, the hub first.
 *
 * WHO MAY CALL WHAT.
 *   - The owner (the address the kernel holds, nothing else): the owner module's `addCapital`,
 *     `requestWithdraw`, `allow`, `setSetting`, `setPayout`, `resetReports` and
 *     `releaseDebtReserve`; its upgrades, its Stop and the transfer of its ownership are the kernel's
 *     (the Stop stops the hub's run, every leg told). The hub's Allow and settings act at the hub
 *     alone; each leg takes its own, but for the profile switch, which also reaches every AAVE V3
 *     family leg on this chain at the hub's owner and owner generation.
 *   - Anyone with the owner's signed message: the owner module's signed forms of `allow`,
 *     `requestWithdraw` and `setSetting`.
 *   - The run's execution key (the registry's key for the run's group), while the strategy is neither
 *     revoked nor unwinding: `send`, the value module's snapshot, and the fee module's charges, payouts
 *     and collects.
 *   - Anyone: `endRun`, `claimFee`, `receiveMint`, the unwind's steps, and the escape hatch
 *     once the registry stopped the run's group.
 *   - A leg: its report and its stop, on this chain by a call from that leg only, from another chain by
 *     Circle's message from that leg only.
 *
 * WHERE MONEY GOES. The hub pays only its legs (counted per leg), its owner, and DLTX's fee address as
 * the registry names it, within the fee's compiled caps. No key, message or listing names any other
 * recipient.
 *
 * RUNS. The hub's creation is funded: it books the creation's amount and starts run 1 in the group the
 * creation names. A strategy is reusable: it stores no open or closed state. Capital added to an empty
 * strategy (no run active, or the run active is settled) starts a new run, numbered one above the last,
 * in the execution group the owner's addition names; adding money to a run that holds money keeps its
 * group and refuses another. A strategy's group therefore changes only while it is empty. A run that
 * settled may also be closed by anyone (`endRun`). Adding capital is refused while the strategy is
 * unwinding or revoked. Capital added is the owner's capital: it raises the fee's mark and carries no
 * fee. The hub tells no leg its run: each leg records the owner's signed run, so a leg and its hub may
 * be one run apart. Every stop still reaches the leg, which stops the run it records, and the hub acts
 * on a leg's stop of its own run or a later one.
 *
 * SETTLED. `settled()` is true once no unwind is under way, nothing but dust is left in the hub, every
 * leg is settled, and nothing is in flight between any two members (each pair's counts of what one sent
 * and the other received agree).
 *
 * SHAPES. A hub has 1 to 4 legs (`MAX_MEMBERS`, the hub included), any number of them on its own chain.
 */
contract Hub is MemberBase, HubState {
    /// The fee module, the unwind module, the owner module and the value module, each its code hash
    /// checked here.
    address public immutable FEE;
    address public immutable UNWIND;
    address public immutable OWNER_MODULE;
    address public immutable VALUE;

    constructor(
        address usdc,
        address feeModule,
        bytes32 feeHash,
        address unwindModule,
        bytes32 unwindHash,
        address ownerModule,
        bytes32 ownerHash,
        address valueModule,
        bytes32 valueHash
    ) MemberBase(usdc, MemberTypes.HUB) {
        _checkModule(feeModule, feeHash);
        _checkModule(unwindModule, unwindHash);
        _checkModule(ownerModule, ownerHash);
        _checkModule(valueModule, valueHash);
        FEE = feeModule;
        UNWIND = unwindModule;
        OWNER_MODULE = ownerModule;
        VALUE = valueModule;
    }

    /// The fee module's, the unwind module's and the value module's selectors; every other selector goes
    /// to the owner module, which refuses one it does not hold.
    function _module(bytes4 s) internal view override returns (address) {
        if (
            s == IHubFee.claimFee.selector || s == IHubFee.crystallize.selector || s == IHubFee.payout.selector
                || s == IHubFee.setFeeRate.selector || s == IHubFee.collect.selector
        ) return FEE;
        if (
            s == IHubValue.snapshot.selector || s == IHubValue.valuation.selector
                || s == IHubValue.preview.selector || s == IHubValue.payoutPreview.selector
                || s == IHubValue.collectable.selector
        ) return VALUE;
        if (
            s == IHubUnwind.receiveMint.selector || s == IHubUnwind.tellStop.selector || s == IHubUnwind.unwindStep.selector
                || s == IHubUnwind.unwindRoute.selector || s == IHubUnwind.unwindSettle.selector
                || s == IHubUnwind.finishIfSettled.selector || s == IHubUnwind.payHome.selector
                || s == IHubUnwind.unwindState.selector
        ) return UNWIND;
        return OWNER_MODULE;
    }

    // ── creation ─────────────────────────────────────────────────────────────────────────────────────

    /// The kind's member types kept; `HubParams`, exactly, within the hub's bounds (else `BadParams`);
    /// the profile and its price pins, by the fee module; the payout setting as signed. Then the
    /// creation's funding, already transferred here:
    /// exactly `init.amount` booked as the owner's capital (any USDC that was at this address before
    /// stays unbooked, the owner's capital at the next sync, never profit), and the first run started
    /// in `init.group` (the fee's clock from now).
    function _initMember(MemberInit memory init) internal override {
        uint256 n = init.members.length;
        uint8[MAX_MEMBERS] storage types = HubKindStore.get().memberTypes;
        for (uint256 j = 1; j < n; ++j) {
            types[j] = init.members[j].memberType;
        }
        bytes memory params = init.params;
        if (params.length != 128) revert BadParams();
        HubParams memory p = abi.decode(params, (HubParams));
        _checkHubSetting(Settings.HUB_FAST_FEE_CAP, p.fastFeeCapBp);
        _checkHubSetting(Settings.HUB_FEE_BUDGET, p.feeBudgetBp);
        if (p.feeRateBp > FeeMath.MAX_FEE_BP) revert BadParams();
        _delegateTo(FEE, abi.encodeCall(IHubFee.initProfile, (init.profile)));
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        f.fastFeeCapBp = p.fastFeeCapBp;
        f.feeBudgetBp = p.feeBudgetBp;
        f.feeRateBp = p.feeRateBp;
        f.collect = p.collect;
        uint256 amount = init.amount;
        if (amount == 0) revert ZeroAmount();
        if (IERC20(USDC).balanceOf(address(this)) < amount) revert NeedUsdc();
        _startRun(init.group);
        TransferStore.get().booked += amount;
        _capital(amount);
        emit CapitalAdded(amount, init.group, ControlStore.get().runEpoch);
    }

    // ── the kernel's hooks ───────────────────────────────────────────────────────────────────────────

    /// The owner's Stop through the kernel: the unwind module's stop of the hub's run, every leg told.
    function _kernelStop() internal override nonReentrant {
        _delegateTo(UNWIND, abi.encodeCall(IHubUnwind.ownerStopped, ()));
    }

    // ── runs ─────────────────────────────────────────────────────────────────────────────────────────

    /// Anyone: a run that settled, not unwinding, is closed; otherwise nothing changes.
    function endRun() external nonReentrant {
        ControlStore.ControlLayout storage c = ControlStore.get();
        if (!c.runActive || c.unwinding || !_settledNow()) return;
        c.runActive = false;
        emit RunEnded(c.runEpoch);
    }

    // ── the execution key ────────────────────────────────────────────────────────────────────────────

    /// USDC to leg `k`, once it is ready: the fee module's, which holds this call's checks.
    function send(uint8, uint256, bool, uint256) external {
        _delegate(FEE);
    }

    // ── what legs tell the hub ───────────────────────────────────────────────────────────────────────

    /// A leg on this chain hands its report.
    function receiveReport(bytes calldata body) external nonReentrant {
        _store(_localLink(), body);
        _tryFinish();
    }

    /// A leg on this chain stopped its run.
    function legStopped(uint64 runEpoch) external nonReentrant {
        _legStop(_localLink(), runEpoch);
    }

    function _onReport(uint8 k, bytes calldata body) internal override {
        _store(k, body);
        _tryFinish();
    }

    /// Link `k`'s report, stored by the value module.
    function _store(uint8 k, bytes calldata body) internal {
        _delegateTo(VALUE, abi.encodeCall(IHubValue.storeReport, (k, body)));
    }

    function _onStopMessage(uint8 k, uint64 runEpoch) internal override {
        _legStop(k, runEpoch);
    }

    /// The caller, a link on this chain.
    function _localLink() internal view returns (uint8 k) {
        k = _linkOf(msg.sender);
        if (!_isLocal(k)) revert BadMessage();
    }

    /// A leg's stop counts for the hub's current run or a later one: a leg records a later run only by
    /// the owner's signed run, which may reach it before the hub's own start. A stop of an earlier run is
    /// a late one and changes nothing. The unwind module begins the unwind.
    function _legStop(uint8 k, uint64 runEpoch) internal {
        if (runEpoch < ControlStore.get().runEpoch) return;
        _delegateTo(UNWIND, abi.encodeCall(IHubUnwind.memberStopped, (k)));
    }

    /// While unwinding, a report may be the one that settles the strategy: the unwind is tried to its
    /// end, and a failure leaves it for anyone to finish.
    function _tryFinish() internal {
        if (!ControlStore.get().unwinding) return;
        try IHubUnwind(address(this)).finishIfSettled() {} catch {}
    }

    // ── the escape hatch ─────────────────────────────────────────────────────────────────────────────

    /// The unwind module's, so that the hub's unwind begins one way whoever begins it.
    function stopStopped() external override {
        _delegateTo(UNWIND, abi.encodeCall(IHubUnwind.stopStopped, ()));
    }

    // ── views ────────────────────────────────────────────────────────────────────────────────────────

    /// The money this logic is built for, its chain's USDC: a strategy's creation reads it here, at the
    /// hub's named logic, and funds the new hub in it.
    function fundingToken() external view returns (address) {
        return USDC;
    }

    // Each of the others the value module's, run there in this hub's storage.

    /// What the hub may spend now: its USDC less the fees set aside.
    function free() external view returns (uint256) {
        _delegateView(VALUE);
    }

    /// Whether the strategy is settled (see the header), quarantined residue excepted.
    function settled() external view returns (bool) {
        _delegateView(VALUE);
    }

    /// Every member, the hub first, then its legs in member order.
    function members() external view returns (address[] memory) {
        _delegateView(VALUE);
    }

    function reportOf(uint8) external view returns (HubReportStore.StoredReport memory) {
        _delegateView(VALUE);
    }

    function runState() external view returns (uint64, uint64, bool) {
        _delegateView(VALUE);
    }

    /// The mark, the USDC the hub's counted moves explain, and the fees set aside.
    function books() external view returns (int256, uint256, uint256) {
        _delegateView(VALUE);
    }
}
