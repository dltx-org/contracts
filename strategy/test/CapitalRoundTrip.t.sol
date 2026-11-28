// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CapitalRuleWorld} from "./CapitalRule.t.sol";
import {IHubOwner} from "./fixtures/HubWorld.sol";

/*
 * The capital round trip: once a strategy's earlier money is all paid out (whatever profit, payouts and
 * fees came before), capital C injected and paid back with no profit pays no fee and returns exactly C,
 * whether the strategy is running (an addition, paid out in two parts), unwinding (USDC sent to the hub,
 * paid back over two settlements) or idle (USDC sent to the hub, paid home twice). The performance fee at
 * 50 %, no management fee.
 */
contract CapitalRoundTripTest is CapitalRuleWorld {
    function testFuzz_capitalRoundTrip(uint8 state, uint256 c, uint256 gain, uint256 ahead) public {
        state %= 3;
        c = bound(c, 2, 100_000e6);
        gain = bound(gain, 0, 5_000e6);
        // the earlier money: $1,000, a gain, part of it paid out ahead, then the unwind to its end
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        if (gain > 0) usdc().mint(address(leg0), gain);
        leg0.sendToHub(1_000e6 + gain);
        _payout(bound(ahead, 1, 1_000e6 + gain));
        _stop();
        _relayMessages();
        _step();
        assertFalse(_unwinding(address(hub)), "the earlier money all paid out");
        assertEq(hub.free(), 0);
        uint256 owner0 = _ownerBalance();
        uint256 fees0 = _paid();
        uint256 half = c / 2;
        if (state == 0) {
            _allowHere(address(hub));
            _allowRemoteLegs();
            _fundHub(c);
            _payout(half);
            _payout(c - half);
        } else if (state == 1) {
            _allowHere(address(hub));
            _stop(); // allowed, then stopped: unwinding again
            leg0.setStatus(false, false, 0); // still selling: the unwind stays open between settlements
            usdc().mint(address(hub), half);
            _step();
            usdc().mint(address(hub), c - half);
            _step();
            assertTrue(_unwinding(address(hub)));
        } else {
            usdc().mint(address(hub), half);
            unwind.payHome();
            usdc().mint(address(hub), c - half);
            unwind.payHome();
        }
        assertEq(_paid() - fees0, 0, "no fee on the capital");
        assertEq(_ownerBalance() - owner0, c, "exactly the capital back");
    }
}
