// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CapitalRuleWorld} from "./CapitalRule.t.sol";

/*
 * The fee at payout. Every payout to the owner is the gross amount leaving the hub: the part up to the
 * mark goes to the owner fee-free; the part above it is profit, split at the performance rate in force
 * (the owner the rest, DLTX's fee address the fee); the mark falls by the amount, never below 0. No
 * valuation, no report, no daily interval or cap for this part: profit never leaves with its fee
 * deferred, so the mark is never negative. The periodic charge (`crystallize`) is unchanged. The
 * performance fee at 50 %, no management fee.
 */
contract PayoutFeeTest is CapitalRuleWorld {
    /// $1,000 at leg0, which makes `gain` and sends it all home.
    function _gainHome(uint256 gain) internal {
        _send(2, 1_000e6);
        usdc().mint(address(leg0), gain);
        leg0.sendToHub(1_000e6 + gain);
    }

    /// $1,000, $200 made, all $1,200 paid out on the first day: the $200 above the mark pays its $100 fee
    /// at once; the mark is 0. The owner stops and $50 reaches the hub during the unwind: capital, paid
    /// home fee-free.
    function test_capitalDuringTheUnwindAfterAPayoutIsNeverAFee() public {
        _fundHub(1_000e6);
        _gainHome(200e6);
        _payout(1_200e6);
        assertEq(_paid(), 100e6, "half of the $200 above the mark, at once");
        assertEq(_ownerBalance(), 1_100e6);
        assertEq(_mark(), 0);
        _stop();
        _relayMessages();
        usdc().mint(address(hub), 50e6);
        _step();
        assertFalse(_unwinding(address(hub)));
        assertEq(_paid(), 100e6, "nothing on the $50");
        assertEq(_ownerBalance(), 1_150e6);
    }

    /// A payout above the mark: the $100 above it is charged at once, whatever the time since the last fee.
    function test_aPayoutAboveTheMarkIsChargedAtOnce() public {
        _fundHub(1_000e6);
        _gainHome(100e6);
        _payout(1_100e6);
        assertEq(_paid(), 50e6);
        assertEq(_ownerBalance(), 1_050e6);
        assertEq(_mark(), 0);
    }

    /// A payout within the mark is fee-free and lowers the mark by its amount.
    function test_aPayoutWithinTheMarkIsFeeFree() public {
        _fundHub(1_000e6);
        _gainHome(100e6);
        _payout(500e6);
        assertEq(_paid(), 0);
        assertEq(_ownerBalance(), 500e6);
        assertEq(_mark(), 500e6);
        _payout(600e6); // $500 within the mark, $100 above it
        assertEq(_paid(), 50e6);
        assertEq(_ownerBalance(), 1_050e6);
        assertEq(_mark(), 0);
    }

    /// A charge a day in counts at most the day's cap; an hour later Withdraw all pays the rest of the
    /// profit's fee at once: on the part above the mark the charge left.
    function test_withdrawAllAnHourAfterACappedChargePaysTheRestOfTheFee() public {
        _fundHub(10_000e6);
        _send(2, 9_000e6); // $1,000 stays at the hub for the charge
        usdc().mint(address(leg0), 1_000e6);
        _warp(1 days);
        _instant();
        _crystallize();
        uint256 first = _paid();
        assertGt(first, 0, "the capped charge");
        int256 mark = _mark();
        leg0.sendToHub(10_000e6);
        _warp(1 hours);
        uint256 all = hub.free();
        _payout(all);
        uint256 above = all - uint256(mark);
        assertEq(_paid(), first + above / 2, "the part above the charge's mark, at once");
        assertEq(_ownerBalance(), all - above / 2);
        assertEq(_mark(), 0);
    }

    /// The preview counts USDC not yet synced as the charge will: its fee is the charge's fee.
    function test_thePreviewIsTheCharge() public {
        _fundHub(1_000e6);
        _gainHome(200e6);
        _payout(1_100e6);
        usdc().mint(address(hub), 200e6);
        _warp(1 days);
        _instant();
        (bool ok,,, int256 markSynced,,, uint256 fee,) = fee.preview(_r());
        assertTrue(ok);
        uint256 before = _paid();
        _crystallize();
        assertEq(_paid() - before, fee, "the preview's fee is the charge's");
        assertGe(_mark(), markSynced, "the charge starts from the preview's mark");
    }
}
