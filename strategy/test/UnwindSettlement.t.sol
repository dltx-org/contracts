// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CapitalRuleWorld} from "./CapitalRule.t.sol";
import {Domains} from "./Helpers.sol";
import {IHubOwner} from "./fixtures/HubWorld.sol";
import {MockERC20, MockTokenMessenger} from "./mocks/Mocks.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";

/*
 * The unwind's settlement accounting. Each settlement is a payout: fee-free up to the mark, the part
 * above it paying the fee then, the mark falling by the cash and never below 0; so no profit is counted
 * twice, a payout ahead of a charge never leaves a fee owed, and money sent to the hub and paid back never
 * raises the mark. And a settlement never pays the cash a leg still needs to repay its debt: what each leg
 * owes stays at the hub across a failed route. The
 * performance fee at 50 %, no management fee. leg3 is link 0 (Arbitrum), leg19 link 1 (HyperEVM), leg0
 * link 2 (the hub's chain).
 */
contract UnwindSettlementTest is CapitalRuleWorld {
    /// The owner allows execution again at the hub and at every leg.
    function _allowAll() internal {
        _allowHere(address(hub));
        _allowRemoteLegs();
    }

    /// A new run of `amount` stopped with no profit: the fee it pays.
    function _profitlessRun(uint256 amount) internal returns (uint256 fee) {
        uint256 paid = _paid();
        _allowAll();
        _fundHub(amount);
        _stop();
        _relayMessages();
        _step();
        assertFalse(_unwinding(address(hub)), "settled");
        fee = _paid() - paid;
    }

    // ── the mark: no profit counted twice ────────────────────────────────────────────────────────────

    /// $10,000 at leg0, which makes $200 and sends $10,200 home; on the first day the key pays the owner
    /// $10,100: its $100 above the mark pays $50 at once, the mark 0. The stop's settlement charges the
    /// $100 left $50: half of the $200 made in all; a later $50 run with no profit pays nothing.
    function test_aPayoutAheadOfTheFeeNeverChargesTheNextDeposit() public {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        usdc().mint(address(leg0), 200e6);
        leg0.sendToHub(10_200e6);
        _payout(10_100e6);
        assertEq(_mark(), 0, "the payout's fee taken: never below 0");
        assertEq(_paid(), 50e6);
        _stop();
        _relayMessages();
        _step();
        assertFalse(_unwinding(address(hub)));
        assertEq(_paid(), 100e6, "half of the $200 made");
        assertEq(_mark(), 0, "nothing left to recover");
        assertEq(_profitlessRun(50e6), 0, "nothing on the $50");
        assertEq(_ownerBalance(), 10_100e6 + 50e6);
    }

    /// The same with a payout of $10,150: $75 at once, $25 on the $50 left; half of the $200 made in all,
    /// the mark at 0 and the next run paying nothing.
    function test_aPayoutAheadAndTheSettlementPayTheWholeFee() public {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        usdc().mint(address(leg0), 200e6);
        leg0.sendToHub(10_200e6);
        _payout(10_150e6);
        _stop();
        _relayMessages();
        _step();
        assertFalse(_unwinding(address(hub)));
        assertEq(_paid(), 100e6, "half of the $200, nothing forgone");
        assertEq(_mark(), 0);
        assertEq(_profitlessRun(50e6), 0, "nothing on the $50");
    }

    // ── the mark: money sent to the hub and paid back ────────────────────────────────────────────────

    /// $100 at leg19, which makes $100; the unwind's first settlement pays the owner $150 and DLTX $50,
    /// leg19's report still to come. The owner sends $100 to the hub and the next settlement pays it
    /// back: no fee, and the mark stays 0.
    function test_aDepositPaidBackDuringTheUnwindNeverRaisesTheMark() public {
        _toLeg19AndBack();
        assertEq(_paid(), 50e6);
        _recycle(1);
        assertEq(_mark(), 0, "the deposit came back: nothing to recover");
        assertEq(_paid(), 50e6, "no fee on it");
        _endAndRunAgain();
    }

    /// The same 399 times: the empty strategy's mark stays 0, never $39,900.
    function test_399DepositsPaidBackNeverRaiseTheMark() public {
        _toLeg19AndBack();
        _recycle(399);
        assertEq(_mark(), 0);
        assertEq(_paid(), 50e6);
        _endAndRunAgain();
    }

    /// $100 of capital sent to leg19, $100 made there, $200 home; the unwind settles it, leg19's last
    /// report not yet in.
    function _toLeg19AndBack() internal {
        _fundHub(100e6);
        _send(1, 100e6);
        _mintAt(address(leg19));
        _report(leg19);
        _stop();
        _relayMessages();
        on(Domains.HYPEREVM);
        MockERC20(USDC_HYPEREVM).mint(address(leg19), 100e6);
        leg19.sendToHub(200e6);
        _mintAt(address(hub));
        _step();
        assertTrue(_unwinding(address(hub)), "leg19's report still to come");
        assertEq(_ownerBalance(), 150e6);
        assertEq(_mark(), 0);
    }

    /// The owner sends $100 to the hub and a step pays it back, `n` times.
    function _recycle(uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            vm.prank(OWNER);
            usdc().transfer(address(hub), 100e6);
            _step();
        }
        assertEq(_ownerBalance(), 150e6, "every deposit paid back");
    }

    /// Leg19's report ends the unwind; a new run of $100 that makes $100 pays its $50 fee.
    function _endAndRunAgain() internal {
        _report(leg19);
        assertFalse(_unwinding(address(hub)));
        _allowAll();
        _fundHub(100e6);
        _send(2, 100e6);
        _stop();
        _legBack(200e6);
        _step();
        assertEq(_paid(), 100e6, "the new run's $50 fee, charged");
    }

    // ── the cash a leg owes stays ────────────────────────────────────────────────────────────────────

    /// leg3 on Arbitrum reports $5,006 owed after the stop; the hub holds $6,000 and Circle pauses: the
    /// route fails and the settlement pays the owner only the $994 above the debt. Circle resumes: the
    /// next step sends the $5,006, the leg repays, and its money home is the owner's after.
    function test_aFailedRouteKeepsTheDebtsCash() public {
        _fundHub(6_000e6);
        _stop();
        _relayMessages();
        leg3.setStatus(false, false, 5_006e6);
        _report(leg3);
        MockTokenMessenger(MESSENGER).setPaused(true);
        _step();
        assertEq(_ownerBalance(), 994e6, "the surplus only");
        assertEq(usdc().balanceOf(address(hub)), 5_006e6, "the debt's cash stays");
        _step();
        assertEq(usdc().balanceOf(address(hub)), 5_006e6, "still: the route still fails");
        MockTokenMessenger(MESSENGER).setPaused(false);
        _step();
        assertEq(_sentTo(0), 5_006e6, "routed on resume");
        assertEq(_ownerBalance(), 994e6);
        _mintAt(address(leg3));
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).burn(address(leg3), 5_000e6); // repaid
        leg3.setStatus(true, false, 0);
        leg3.sendToHub(6e6);
        _report(leg3);
        _mintAt(address(hub));
        _step();
        assertEq(_ownerBalance(), 1_000e6, "the headroom home, the owner's after");
        assertFalse(_unwinding(address(hub)));
    }

    /// leg0 on the hub's chain owes $100: its route refused (USDC freezes the leg) and then its debt
    /// unreadable, the $100 stays at the hub; once both clear, the route sends it.
    function test_aLocalLegsDebtStaysWhileItsRouteFailsOrItsReadingFails() public {
        _fundHub(1_000e6);
        leg0.setStatus(false, false, 100e6);
        _stop();
        _relayMessages();
        usdc().setFrozen(address(leg0), true);
        _step();
        assertEq(_ownerBalance(), 900e6, "the route refused: its $100 stays");
        usdc().setFrozen(address(leg0), false);
        leg0.setOwedUnreadable(true);
        _step();
        assertEq(usdc().balanceOf(address(hub)), 100e6, "unreadable: the last reading stays");
        leg0.setOwedUnreadable(false);
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 100e6, "routed");
        assertEq(_ownerBalance(), 900e6);
    }

    // ── the mark at every end of the unwind ──────────────────────────────────────────────────────────

    /// $10,000 at leg0, $200 made, all $10,200 paid out on the first day, its $100 fee at once: no cash
    /// for the unwind, a mark of 0. The unwind ends (`how`: 0 by its step, 1 by anyone's finish, 2 by
    /// leg19's report) with no settlement paying anything, and a later $50 run with no profit pays
    /// nothing.
    function _zeroCashEnd(uint8 how) internal {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        usdc().mint(address(leg0), 200e6);
        leg0.sendToHub(10_200e6);
        _payout(10_200e6);
        assertEq(_mark(), 0);
        assertEq(_paid(), 100e6, "half of the $200, at once");
        if (how == 2) {
            leg19.setStatus(false, false, 0);
            _report(leg19);
        }
        if (how == 1) leg0.setStatus(false, false, 0);
        _stop();
        _relayMessages();
        _step();
        assertEq(_unwinding(address(hub)), how != 0, "ended by the step only when it can");
        if (how == 1) {
            leg0.setStatus(true, false, 0);
            vm.prank(STRANGER);
            unwind.finishIfSettled();
        }
        if (how == 2) {
            leg19.setStatus(true, false, 0);
            _report(leg19);
        }
        assertFalse(_unwinding(address(hub)), "ended");
        assertEq(_mark(), 0);
        assertEq(_paid(), 100e6);
        assertEq(_profitlessRun(50e6), 0, "nothing on the $50");
    }

    function test_aZeroCashEndByTheStepLeavesNoNegativeMark() public {
        _zeroCashEnd(0);
    }

    function test_aZeroCashEndByAnyonesFinishLeavesNoNegativeMark() public {
        _zeroCashEnd(1);
    }

    function test_aZeroCashEndByAReportLeavesNoNegativeMark() public {
        _zeroCashEnd(2);
    }

    /// $1,000 sent to leg19 and all of it lost: the unwind ends with no cash and keeps the $1,000 it did
    /// not recover as the mark.
    function test_aZeroCashEndKeepsTheUnrecoveredCapital() public {
        _fundHub(1_000e6);
        _send(1, 1_000e6);
        _mintAt(address(leg19));
        on(Domains.HYPEREVM);
        MockERC20(USDC_HYPEREVM).burn(address(leg19), 1_000e6);
        _stop();
        _relayMessages();
        _report(leg19); // the report that settles ends it
        assertFalse(_unwinding(address(hub)));
        assertEq(_mark(), 1_000e6, "the capital not recovered");
    }

    // ── the owner's release of the debt's cash ───────────────────────────────────────────────────────

    /// leg3 reports $5,006 owed and Circle goes down: $5,006 is kept. The debt is repaid elsewhere, its
    /// report cannot cross: only the owner may release the $5,006, and the next settlement pays it. A
    /// later report of a debt keeps cash again.
    function test_theOwnerReleasesTheDebtsCash() public {
        _fundHub(6_000e6);
        _stop();
        _relayMessages();
        leg3.setStatus(false, false, 5_006e6);
        _report(leg3);
        MockTokenMessenger(MESSENGER).setPaused(true);
        _step();
        assertEq(_ownerBalance(), 994e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotOwner.selector);
        IHubOwner(address(hub)).releaseDebtReserve();
        vm.expectEmit(address(hub));
        emit HubState.DebtReserveReleased(5_006e6);
        vm.prank(OWNER);
        IHubOwner(address(hub)).releaseDebtReserve();
        _step();
        assertEq(_ownerBalance(), 6_000e6, "released: paid");
        assertTrue(_unwinding(address(hub)), "no leg declared settled");
        // a later report of a debt keeps cash again
        leg3.setStatus(false, false, 100e6);
        _report(leg3);
        vm.prank(OWNER);
        usdc().transfer(address(hub), 200e6);
        _step();
        assertEq(_ownerBalance(), 6_000e6 - 100e6, "the new report's $100 kept");
        assertEq(usdc().balanceOf(address(hub)), 100e6);
    }

    // ── round 4: a released debt routes nothing; no run starts on a negative mark ─────────────────────

    /// The owner releases leg3's $5,006; Circle's burns work again but nothing is delivered: the next
    /// step burns nothing for the released debt and pays the owner the $5,006.
    function test_aReleasedDebtIsNeverRouted() public {
        _fundHub(6_000e6);
        _stop();
        _relayMessages();
        leg3.setStatus(false, false, 5_006e6);
        _report(leg3);
        MockTokenMessenger(MESSENGER).setPaused(true);
        _step();
        vm.prank(OWNER);
        IHubOwner(address(hub)).releaseDebtReserve();
        MockTokenMessenger(MESSENGER).setPaused(false);
        _step();
        assertEq(_sentTo(0), 0, "nothing burned for a released debt");
        assertEq(_ownerBalance(), 6_000e6, "paid to the owner");
        // a later report of the debt routes again
        leg3.setStatus(false, false, 100e6);
        _report(leg3);
        vm.prank(OWNER);
        usdc().transfer(address(hub), 200e6);
        _step();
        assertEq(_sentTo(0), 100e6, "routed again after the next report");
    }

    /// An unwind ends at a mark of 0; then $200 of residue comes home from leg0 and anyone pays it home:
    /// the mark stays 0, and a later $50 run with no profit pays nothing.
    function test_aLatePayHomeLeavesNoNegativeMark() public {
        _fundHub(100e6);
        _send(2, 100e6);
        _stop();
        _legBack(100e6);
        _step();
        assertFalse(_unwinding(address(hub)));
        assertEq(_mark(), 0);
        _legBack(200e6); // the residue, sold late
        vm.prank(STRANGER);
        unwind.payHome();
        assertEq(_mark(), 0, "no negative mark from a late payout");
        assertEq(_profitlessRun(50e6), 0, "nothing on the $50");
    }

    /// No unwind: everything paid out on the first day (its fee at once, a mark of 0), the run then closed
    /// by anyone's `endRun`; a new $50 run with no profit pays nothing.
    function test_aRunEndedOnANegativeMarkNeverChargesTheNextDeposit() public {
        _paidAheadNoUnwind();
        hub.endRun();
        (,, bool active) = hub.runState();
        assertFalse(active);
        assertEq(_mark(), 0);
        assertEq(_newRunStoppedFee(), 0, "nothing on the $50");
    }

    /// The same with the next addition starting the new run itself (the run settled).
    function test_aRolloverOnANegativeMarkNeverChargesTheNextDeposit() public {
        _paidAheadNoUnwind();
        assertEq(_newRunStoppedFee(), 0, "nothing on the $50");
    }

    function _paidAheadNoUnwind() internal {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        usdc().mint(address(leg0), 200e6);
        leg0.sendToHub(10_200e6);
        _payout(10_200e6);
        assertEq(_mark(), 0);
        assertEq(_paid(), 100e6);
    }

    /// $50 added (a new run), stopped with no profit: the fee it pays.
    function _newRunStoppedFee() internal returns (uint256) {
        uint256 paid = _paid();
        _fundHub(50e6);
        assertEq(_mark(), 50e6, "the new capital on a mark of 0");
        _stop();
        _relayMessages();
        _step();
        return _paid() - paid;
    }

    // ── round 6: a refused approval keeps the debt's cash ──────────────────────────────────────────────

    /// $1,000 free, leg0 on the hub's chain owing $100, no reading before; USDC blacklists leg0, so even
    /// the hub's approval of it is refused. The debt reading stays, the settlement keeps the $100.
    function test_aRefusedApprovalKeepsTheDebtsCash() public {
        _fundHub(1_000e6);
        leg0.setStatus(false, false, 100e6);
        _stop();
        _relayMessages();
        usdc().setFrozen(address(leg0), true);
        _step();
        assertEq(_ownerBalance(), 900e6, "the $100 the leg owes kept");
        usdc().setFrozen(address(leg0), false);
        _step();
        assertEq(usdc().balanceOf(address(leg0)), 100e6, "routed once the leg is free");
    }
}
