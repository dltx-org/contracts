// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CapitalRuleWorld} from "./CapitalRule.t.sol";

/*
 * No management fee: the only fee DLTX takes from a strategy's value is the performance fee, on profit
 * above the mark. Its old entries are gone from the hub (a creation naming one is refused, in the hub's
 * creation suite), and a strategy held idle at its capital for a year pays nothing, by any path.
 */
contract NoManagementFeeTest is CapitalRuleWorld {
    /// The management fee's entries are gone: the hub refuses each as a selector it does not hold.
    function test_theManagementEntriesAreGone() public {
        bytes[2] memory calls = [
            abi.encodeWithSignature("setManagementFee(uint16)", uint16(100)),
            abi.encodeWithSignature("managementFee()")
        ];
        for (uint256 i; i < calls.length; ++i) {
            vm.prank(i == 0 ? ADMIN : OWNER);
            (bool ok,) = address(hub).call(calls[i]);
            assertFalse(ok, "refused");
        }
    }

    /// $1,000 held at its capital for a year: no charge, no payout, no settlement takes a fee.
    function test_aYearAtTheCapitalPaysNoFee() public {
        _fundHub(1_000e6);
        _send(2, 500e6);
        _warp(365 days);
        _instant();
        uint80[] memory r = _r();
        vm.prank(KEY);
        (bool ok,) = address(fee).call(abi.encodeWithSignature("crystallize(uint80[])", r));
        ok; // too soon or nothing to charge: either way no fee
        _payout(100e6);
        _stop();
        _relayMessages();
        _legBack(500e6);
        _step();
        assertEq(_paid(), 0, "no fee at all");
        assertEq(_ownerBalance(), 1_000e6, "the capital whole");
        assertFalse(_unwinding(address(hub)));
    }
}
