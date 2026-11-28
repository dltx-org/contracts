// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {LegOwner} from "../../src/LegOwner.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {ControlStore, MemberStore, TransferStore} from "../../src/MemberState.sol";
import {IERC20} from "../../src/interfaces/Protocols.sol";
import {ILeg} from "../../src/interfaces/IMember.sol";
import {LegStatus, StrategyMessages} from "../../src/lib/StrategyMessages.sol";
import {Assets, Holding, MemberInit, MemberTypes, StopBy} from "../../src/Types.sol";

/*
 * The member frame's test doubles: a minimal leg (member type 9 unless told otherwise, one USD holding, a
 * settable status, the legs' owner module routed) and a hub built on it that records what its legs tell it. Neither reads its profile
 * or its parameters.
 */

/// A minimal leg: its USDC as its one holding, its status settable, the frame's internals exposed.
contract TestLeg is MemberBase {
    uint16 public constant FAST_FEE_CAP_BP = 5;
    uint16 public constant FEE_BUDGET_BP = 50;

    bool public settledFlag;
    bool public quarantinedFlag;
    uint256 public owedAmount; // its debt
    /// How `runAdmissible()` answers: 0 admissible, 1 a position open, 2 a revert, 3 no answer.
    uint8 public exposure;

    event Worked();

    /// The legs' owner module, routed as a real leg routes it.
    address public immutable LEG_OWNER;

    constructor(address usdc, uint8 memberType) MemberBase(usdc, memberType) {
        LEG_OWNER = address(new LegOwner());
    }

    /// Every selector to the owner module, which refuses one it does not know.
    function _module(bytes4) internal view virtual override returns (address) {
        return LEG_OWNER;
    }

    function _initMember(MemberInit memory) internal virtual override {}

    function work() external onlyExecution counted {
        emit Worked();
    }

    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external onlyExecution nonReentrant returns (uint256 paid) {
        uint256 before = IERC20(USDC).balanceOf(address(this));
        paid = _send(k, amount, fast, maxFee, FAST_FEE_CAP_BP);
        _chargeFee(paid, before, FEE_BUDGET_BP);
    }

    function ownerOnly() external view returns (bool) {
        _fromOwner();
        return true;
    }

    function payOwner(uint256 amount) external {
        _payOwner(amount);
    }

    function permissionless() external view returns (bool) {
        return _permissionless();
    }

    function sendToHub(uint256 amount) external {
        _toHub(amount);
    }

    function report() external nonReentrant {
        _report();
    }

    function receiveMint(bytes calldata message, bytes calldata attestation) external nonReentrant {
        _receiveMint(message, attestation);
    }

    function setStatus(bool settled_, bool quarantined_, uint256 owed_) external {
        settledFlag = settled_;
        quarantinedFlag = quarantined_;
        owedAmount = owed_;
    }

    function setExposure(uint8 mode) external {
        exposure = mode;
    }

    /// Whether it may take a run, as `exposure` says.
    function runAdmissible() external view returns (bool) {
        uint8 mode = exposure;
        if (mode == 2) revert BadMessage();
        if (mode == 3) {
            assembly ("memory-safe") {
                return(0, 0)
            }
        }
        return mode == 0;
    }

    function status() external view virtual returns (LegStatus memory) {
        return _status();
    }

    /// The USDC it needs from its hub to repay its debt: the debt net of its own USDC, as its status says.
    function owed() external view virtual returns (uint256) {
        return _owedNet();
    }

    function _owedNet() internal view returns (uint256) {
        uint256 own = _usdcHeld();
        return owedAmount > own ? owedAmount - own : 0;
    }

    /// Its unwind cleared (or not), as its own end would leave it.
    function setUnwinding(bool on) external {
        ControlStore.get().unwinding = on;
    }

    function opCount() external view returns (uint64) {
        return TransferStore.get().opCount;
    }

    function stopBy() external view returns (uint8) {
        return ControlStore.get().stopBy;
    }

    function booked() external view returns (uint256) {
        return TransferStore.get().booked;
    }

    function tellPending() external view returns (uint8) {
        return ControlStore.get().tellPending;
    }

    /// A stop taken here directly, as a member type's own code may take one.
    function stopHere(uint64 epoch) external {
        _stop(epoch, StopBy.OWNER);
    }

    function _holdings() internal view virtual override returns (Holding[] memory h, uint64 observationBlock, uint64 lastMove) {
        h = new Holding[](1);
        h[0] = Holding(Assets.USD, int256(_usdcHeld()) * 1e12);
        return (h, uint64(block.number), TransferStore.get().lastMoveBlock);
    }

    function _status() internal view virtual override returns (LegStatus memory) {
        return _legStatus(settledFlag, quarantinedFlag, _owedNet());
    }

}

/// A hub on the frame: it sends STOP and allows to its legs, and records what they tell it.
contract TestHub is TestLeg {
    bytes public lastReport;
    uint8 public lastReportFrom;
    uint8 public lastStopFrom;
    uint64 public lastStopEpoch;
    uint256 public stopsHeard;

    constructor(address usdc) TestLeg(usdc, MemberTypes.HUB) {}

    /// The money a creation funds this hub in.
    function fundingToken() external view returns (address) {
        return USDC;
    }

    /// Money to leg `k`, standard finality, without the execution gate.
    function push(uint8 k, uint256 amount) external {
        _send(k, amount, false, 0, FAST_FEE_CAP_BP);
    }

    function setRunActive(bool on) external {
        ControlStore.get().runActive = on;
    }

    function stopLeg(uint8 k, uint64 epoch, uint8 by) external {
        if (_isLocal(k)) ILeg(_links(k)).stopFromHub(by);
        else _message(k, StrategyMessages.stop(1, epoch, by), FINALITY_FAST, false);
    }

    function receiveReport(bytes calldata body) external {
        uint8 k = _linkOf(msg.sender);
        if (!_isLocal(k)) revert BadMessage();
        _onReport(k, body);
    }

    function legStopped(uint64 epoch) external {
        uint8 k = _linkOf(msg.sender);
        if (!_isLocal(k)) revert BadMessage();
        _onStopMessage(k, epoch);
    }

    function _onReport(uint8 k, bytes calldata body) internal override {
        lastReport = body;
        lastReportFrom = k;
    }

    function _onStopMessage(uint8 k, uint64 epoch) internal override {
        lastStopFrom = k;
        lastStopEpoch = epoch;
        stopsHeard++;
    }


    function _links(uint8 k) internal view returns (address) {
        return MemberStore.get().links[k];
    }
}

/// A test leg of a chosen member type.
contract TestTypedLeg is TestLeg {
    constructor(address usdc, uint8 memberType) TestLeg(usdc, memberType) {}
}
