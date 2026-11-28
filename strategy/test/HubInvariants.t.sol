// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {CapitalRuleWorld} from "./CapitalRule.t.sol";
import {HubState} from "../src/HubState.sol";
import {IHubValue} from "../src/interfaces/IHub.sol";
import {Domains} from "./Helpers.sol";
import {IHubOwner} from "./fixtures/HubWorld.sol";
import {MockERC20, MockTokenMessenger} from "./mocks/Mocks.sol";
import {Kernel} from "../src/kernel/Kernel.sol";

/*
 * The hub's fee accounting under any order of its public actions (stateful fuzz campaigns). The actions:
 * every way capital is credited (an addition, USDC sent straight to the hub, a stranger's Circle mint at
 * the hub), sends to and returns from leg0 (the hub's chain) and leg19 (HyperEVM, its burns delivered or
 * not, its reports, a debt it states), their gains and losses, payouts, collects and the collect setting,
 * charges, the owner's Stop by call and signed, the hatch, the unwind's steps, anyone's finish, the payout
 * home, the end of a run, the owner's Allow and release of a debt's cash, fee transfers refused and
 * claimed, rate cuts and delayed raises, and time. Every figure below is tracked from the money itself,
 * never from the hub's mark:
 *   (a) the mark is never below 0, and an addition leaves it at least the amount added;
 *   (b) the performance fees (each `FeeCharged` and `PayoutFee` fee, set aside included) never exceed
 *       the highest rate in force (50 %) times the highest cumulative profit the strategy ever made
 *       before them: its legs' gains less their losses, each dollar counted once; and there is no
 *       other fee;
 *   (c) money is conserved exactly (the owner, the fees, the cash held and in flight against the capital
 *       credited and the gains), and once everything is home and settled the owner holds the capital and
 *       the gains but at most those fees.
 */
abstract contract HubInvariantsWorld is CapitalRuleWorld {
    uint256 internal capitalIn;
    int256 internal gains;
    bool internal additionBelow;
    int256 internal peakGains; // the highest cumulative profit before the performance fees
    uint256 internal perfFees; // every performance fee charged, from the hub's events

    /// Whether the campaign includes the rate's changes.
    function _ratesMove() internal pure virtual returns (bool);

    function setUp() public virtual override {
        super.setUp();
        _fundHub(1_000e6);
        capitalIn = 1_000e6;
        targetContract(address(this));
        bytes4[] memory s = new bytes4[](_ratesMove() ? 33 : 31);
        s[0] = this.actFund.selector;
        s[1] = this.actDirect.selector;
        s[2] = this.actMintAtHub.selector;
        s[3] = this.actSend.selector;
        s[4] = this.actGain.selector;
        s[5] = this.actLoss.selector;
        s[6] = this.actBack.selector;
        s[7] = this.actSend19.selector;
        s[8] = this.actDeliver19.selector;
        s[9] = this.actBack19.selector;
        s[10] = this.actDeliverHub.selector;
        s[11] = this.actGain19.selector;
        s[12] = this.actReport19.selector;
        s[13] = this.actDebt19.selector;
        s[14] = this.actPayout.selector;
        s[15] = this.actCollect.selector;
        s[16] = this.actSetCollect.selector;
        s[17] = this.actCrystallize.selector;
        s[18] = this.actStop.selector;
        s[19] = this.actSignedStop.selector;
        s[20] = this.actHatch.selector;
        s[21] = this.actStep.selector;
        s[22] = this.actFinish.selector;
        s[23] = this.actPayHome.selector;
        s[24] = this.actEndRun.selector;
        s[25] = this.actAllow.selector;
        s[26] = this.actRelease.selector;
        s[27] = this.actFreezeFees.selector;
        s[28] = this.actClaimFee.selector;
        s[29] = this.actWarp.selector;
        s[30] = this.actCollectPart.selector;
        if (_ratesMove()) {
            s[31] = this.actRateCut.selector;
            s[32] = this.actRateRaise.selector;
        }
        targetSelector(FuzzSelector(address(this), s));
    }

    // ── the accounting around every action ───────────────────────────────────────────────────────────

    /// Around an action: the performance fees its events say, and the peak of the profit.
    modifier tracked() {
        vm.recordLogs();
        _;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(hub) || logs[i].topics.length == 0) continue;
            bytes32 t = logs[i].topics[0];
            if (t == HubState.FeeCharged.selector) {
                (,,, uint256 f,,,,) =
                    abi.decode(logs[i].data, (int256, int256, uint256, uint256, int256, uint16, uint64, uint64[4]));
                perfFees += f;
            } else if (t == HubState.PayoutFee.selector) {
                (, uint256 f,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint16));
                perfFees += f;
            }
        }
        if (gains > peakGains) peakGains = gains;
    }

    function _credit(uint256 amount) internal {
        capitalIn += amount;
    }

    // ── the actions ──────────────────────────────────────────────────────────────────────────────────

    function actFund(uint256 amount) external tracked {
        amount = bound(amount, 1e6, 100_000e6);
        (,, bool active) = hub.runState();
        _credit(amount);
        _fund(amount, active ? _runGroup() : 3);
        if (_mark() < int256(amount)) additionBelow = true;
        _relayMessages();
    }

    function actDirect(uint256 amount) external tracked {
        amount = bound(amount, 1, 10_000e6);
        _credit(amount);
        usdc().mint(address(hub), amount);
    }

    function actMintAtHub(uint256 amount) external tracked {
        amount = bound(amount, 1, 10_000e6);
        _credit(amount);
        _donate(address(hub), Domains.ETHEREUM, amount, uint256(keccak256(abi.encode(amount, _now()))));
    }

    function actSend(uint256 amount) external tracked {
        uint256 free = hub.free();
        if (free == 0) return;
        _send(2, bound(amount, 1, free));
    }

    function actGain(uint256 amount) external tracked {
        amount = bound(amount, 1, 5_000e6);
        usdc().mint(address(leg0), amount);
        gains += int256(amount);
    }

    function actLoss(uint256 amount) external tracked {
        uint256 held = usdc().balanceOf(address(leg0));
        if (held == 0) return;
        amount = bound(amount, 1, held);
        usdc().burn(address(leg0), amount);
        gains -= int256(amount);
    }

    function actBack(uint256 amount) external tracked {
        uint256 held = usdc().balanceOf(address(leg0));
        if (held == 0) return;
        leg0.sendToHub(bound(amount, 1, held));
    }

    function actSend19(uint256 amount) external tracked {
        uint256 free = hub.free();
        if (free == 0) return;
        _send(1, bound(amount, 1, free));
    }

    function actDeliver19() external tracked {
        _mintAt(address(leg19));
    }

    function actBack19(uint256 amount) external tracked {
        uint256 held = _usdc19().balanceOf(address(leg19));
        if (held == 0) return;
        on(Domains.HYPEREVM);
        leg19.sendToHub(bound(amount, 1, held));
        on(Domains.ETHEREUM);
    }

    function actDeliverHub() external tracked {
        _mintAt(address(hub));
    }

    function actGain19(uint256 amount) external tracked {
        amount = bound(amount, 1, 5_000e6);
        _usdc19().mint(address(leg19), amount);
        gains += int256(amount);
    }

    function actReport19() external tracked {
        _report(leg19);
    }

    function actDebt19(uint256 owed) external tracked {
        owed = bound(owed, 0, 2_000e6);
        leg19.setStatus(owed == 0, false, owed);
    }

    function actPayout(uint256 amount) external tracked {
        uint256 free = hub.free();
        if (free == 0) return;
        _payout(bound(amount, 1, free));
    }

    function actCollect(uint256 amount) external tracked {
        vm.prank(KEY);
        fee.collect(bound(amount, 1, 10_000e6));
    }

    /// A collect within what is collectable: the profit charged and not yet collected.
    function actCollectPart(uint256 amount) external tracked {
        uint256 most = IHubValue(address(hub)).collectable();
        if (most == 0) return;
        vm.prank(KEY);
        fee.collect(amount == 0 ? most : bound(amount, 1, most)); // 0: all of it
    }

    function actSetCollect(bool on_) external tracked {
        vm.prank(OWNER);
        IHubOwner(address(hub)).setPayout(on_);
    }

    function actCrystallize() external tracked {
        _instant();
        _crystallize();
    }

    function actStop() external tracked {
        _stop();
        _relayMessages();
    }

    function actSignedStop() external tracked {
        _ownerStopSigned(address(hub), Domains.ETHEREUM);
        _relayMessages();
    }

    function actHatch() external tracked {
        uint64 g = _runGroup();
        reg.setStopped(g, true);
        vm.prank(STRANGER);
        hub.stopStopped();
        reg.setStopped(g, false);
        _relayMessages();
    }

    function actStep() external tracked {
        _step();
    }

    function actFinish() external tracked {
        vm.prank(STRANGER);
        unwind.finishIfSettled();
    }

    function actPayHome() external tracked {
        vm.prank(STRANGER);
        unwind.payHome();
    }

    function actEndRun() external tracked {
        hub.endRun();
    }

    function actAllow() external tracked {
        _allowHere(address(hub));
        _allowRemoteLegs();
    }

    function actRelease() external tracked {
        vm.prank(OWNER);
        IHubOwner(address(hub)).releaseDebtReserve();
    }

    function actFreezeFees(bool frozen) external tracked {
        usdc().setFrozen(FEES, frozen);
    }

    function actClaimFee() external tracked {
        fee.claimFee();
    }

    function actRateCut(uint16 bp) external tracked {
        _setRate(uint16(bound(bp, 0, _rate())));
    }

    function actRateRaise(uint16 bp) external tracked {
        _setRate(uint16(bound(bp, _rate(), 5_000)));
    }

    function actWarp(uint256 dt) external tracked {
        _warp(bound(dt, 1 minutes, 3 days));
    }

    // ── the figures ──────────────────────────────────────────────────────────────────────────────────

    function _runGroup() internal view returns (uint64 g) {
        (, g,) = hub.runState();
    }

    function _usdc19() internal pure returns (MockERC20) {
        return MockERC20(USDC_HYPEREVM);
    }

    function _fees() internal view returns (uint256) {
        return _paid() + _feeOwed();
    }

    /// What every burn not yet minted carries.
    function _inFlight() internal view returns (uint256 sum) {
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        uint256 n = mm.burnCount();
        for (uint256 i; i < n; ++i) {
            if (!minted[i]) sum += mm.burn(i).amount;
        }
    }

    /// The strategy's cash wherever it is: the hub (less the fees set aside), leg0, leg19, in flight.
    function _held() internal view returns (uint256) {
        return usdc().balanceOf(address(hub)) - _feeOwed() + usdc().balanceOf(address(leg0))
            + _usdc19().balanceOf(address(leg19)) + _inFlight();
    }

    /// The most performance fees the strategy may have paid: 50 % of its highest cumulative profit, each
    /// dollar once.
    function _perfAllowed() internal view returns (uint256) {
        return (peakGains > 0 ? uint256(peakGains) : 0) * 5_000 / 10_000 + 2;
    }

    /// The most fees: the performance fee is the only one.
    function _feesAllowed() internal view returns (uint256) {
        return _perfAllowed();
    }

    // ── the invariants ───────────────────────────────────────────────────────────────────────────────

    /// (a)
    /// forge-config: default.invariant.runs = 160
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_theMarkIsNeverNegative() public view {
        assertGe(_mark(), 0, "a negative mark");
        assertFalse(additionBelow, "an addition credited below its amount");
    }

    /// (b)
    /// forge-config: default.invariant.runs = 160
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_feesWithinTheirBounds() public view {
        assertLe(perfFees, _perfAllowed(), "a performance fee beyond the profit made");
        assertEq(_fees(), perfFees, "no fee but the performance fee");
    }

    /// (c)
    /// forge-config: default.invariant.runs = 160
    /// forge-config: default.invariant.depth = 60
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_moneyConservedAndTheOwnerPaid() public view {
        assertEq(int256(_ownerBalance() + _fees() + _held()), int256(capitalIn) + gains, "every dollar counted");
        (,, bool active) = hub.runState();
        bool home = _held() <= 10_000;
        if (!active && !_unwinding(address(hub)) && home) {
            assertGe(
                int256(_ownerBalance()) + 10_000,
                int256(capitalIn) + gains - int256(_feesAllowed()),
                "the owner paid all but the fees"
            );
        }
    }
}

/// Every action, rate cuts and raises among them.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 60
contract HubInvariantsTest is HubInvariantsWorld {
    function _ratesMove() internal pure override returns (bool) {
        return true;
    }
}

/// The rate fixed at 50 %, so no cut can hide a fee's exposure.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 60
contract HubInvariantsFixedRateTest is HubInvariantsWorld {
    function _ratesMove() internal pure override returns (bool) {
        return false;
    }

    /// The bound itself catches a double charge: $1,000, $100 made, everything paid out. The fee is $50,
    /// the bound $50; a fee of $100 on the same $100 (the profit counted twice) would be beyond it.
    function test_theBoundCatchesADoubleCharge() public {
        this.actSend(1_000e6);
        this.actGain(100e6);
        this.actBack(1_100e6);
        this.actPayout(1_100e6);
        assertEq(perfFees, 50e6, "half of the $100, once");
        assertLe(perfFees, _perfAllowed());
        assertGt(100e6, _perfAllowed(), "a double charge is beyond the bound");
    }

    /// Partial collects in a row, each within what is collectable, pay the fee once: $1,000, $100 made,
    /// counted by three weekly charges (the cap, 0.5 % of the mark a day over at most a week), collected
    /// in parts between them; nothing is collectable before the first charge.
    function test_partialCollectsPayTheFeeOnce() public {
        this.actSetCollect(true);
        this.actSend(1_000e6);
        this.actGain(100e6);
        this.actBack(1_100e6);
        this.actWarp(1 days);
        this.actCollectPart(30e6);
        assertEq(_ownerBalance(), 0, "nothing collectable before a charge");
        for (uint256 week; week < 3; ++week) {
            this.actWarp(3 days);
            this.actWarp(3 days);
            this.actWarp(1 days);
            this.actCrystallize();
            this.actCollectPart(10e6);
            this.actCollectPart(5e6);
        }
        this.actCollectPart(0); // the rest
        this.actCollectPart(1);
        assertEq(perfFees, 50e6, "half of the $100, once");
        assertEq(_ownerBalance(), 50e6);
        assertLe(perfFees, _perfAllowed());
    }
}

