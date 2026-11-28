// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {HubUnwindWorld} from "./HubUnwind.t.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {FeeMath} from "../src/lib/FeeMath.sol";
import {StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Holding, HubParams} from "../src/Types.sol";

/// A leg's standing with one word more at its end: what a forger may append to a report's status.
struct WideStatus {
    uint64 runEpoch;
    bool revoked;
    bool unwinding;
    bool settled;
    bool quarantined;
    uint256 owed;
    uint256 extra;
}

/// A report with a word appended after its status beside the status's own extra word: whatever a
/// forger writes there, the hub reads the fields it knows and nothing else.
struct WideReport {
    uint64 seq;
    uint64 observedAt;
    uint64 observationBlock;
    uint64 lastMoveBlock;
    Holding[] holdings;
    uint256[4] sentTo;
    uint256[4] receivedFrom;
    uint256[4] feesFrom;
    WideStatus status;
    uint256 extra;
}

/*
 * Capital only as the hub sees it. Capital is what the hub sees arrive on its own chain: the owner's
 * addition, or USDC that reaches the hub outside its counted moves. Every other dollar of the strategy,
 * wherever it lands, is the strategy's cash, valued in its holdings: profit above the mark. No report
 * from any leg moves the mark. leg3 is link 0 (Arbitrum), leg19 link 1 (HyperEVM), leg0 link 2 (the
 * hub's chain). The performance fee at 50 %, no management fee unless said.
 */
abstract contract CapitalRuleWorld is HubUnwindWorld {

    function hubParams() internal view override returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 5_000, false));
    }

    /// Completes the latest burn at its recipient.
    function _mintLast() internal {
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        uint256 i = mm.burnCount() - 1;
        MockTokenMessenger.Burn memory b = mm.burn(i);
        minted[i] = true;
        uint32 back = domain;
        on(b.destinationDomain);
        address member = address(uint160(uint256(b.mintRecipient)));
        if (member == address(hub)) IHubUnwind(address(hub)).receiveMint(_mintMessage(b, i), "");
        else WorldLeg(member).receiveMint(_mintMessage(b, i), "");
        on(back);
    }

    /// A wide report from leg19, next in sequence, observed now and settled, both extra words `extra`.
    function _wide(uint256 extra) internal view returns (WideReport memory r) {
        r.seq = hub.reportOf(1).seq + 1;
        r.observedAt = uint64(_now());
        r.observationBlock = uint64(vm.getBlockNumber());
        r.status.settled = true;
        r.status.extra = extra;
        r.extra = extra;
    }

    function _deliverWide(WideReport memory r) internal {
        _deliverBody(abi.encode(StrategyMessages.REPORT, uint32(1), r));
    }

    /// `body` delivered to the hub as Circle would deliver it from leg19.
    function _deliverBody(bytes memory body) internal {
        on(Domains.ETHEREUM);
        MockTransmitter(TRANSMITTER).deliver(address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), body);
    }

    /// The same delivery as an external call, so a body the hub refuses can be caught.
    function deliverBody(bytes memory body) external {
        _deliverBody(body);
    }

    function _usdcAt(address member, uint32 d) internal view returns (MockERC20) {
        if (member == address(hub) || member == address(leg0) || d == Domains.ETHEREUM) return usdc();
        return MockERC20(d == Domains.ARBITRUM ? USDC_ARBITRUM : USDC_HYPEREVM);
    }
}

contract CapitalRuleTest is CapitalRuleWorld {
    // ── 1: recycled principal never raises the fee's cap ─────────────────────────────────────────────

    /// $10,000 of capital goes round hub → leg3 → leg19 → hub 399 times: the hub has received
    /// $3,990,000 from leg19 and sent it nothing. A forged report from leg19 then claims that much as
    /// outside money and a $4,020,000 valuation. The mark stays $10,000, and a day later the charge
    /// counts at most the daily cap on $10,000: the principal stays at the hub.
    function test_recycledPrincipalAndAForgedReportRaiseNoMark() public {
        uint256 a = 10_000e6;
        _fundHub(a);
        vm.pauseGasMetering(); // 399 circuits of three moves each
        for (uint256 i; i < 399; ++i) {
            _send(0, a);
            _mintLast();
            on(Domains.ARBITRUM);
            vm.prank(KEY);
            leg3.send(1, a, false, 0);
            _mintLast();
            on(Domains.HYPEREVM);
            leg19.sendToHub(a);
            _mintLast();
        }
        vm.resumeGasMetering();
        (, uint256[4] memory received,) = hub.counters();
        assertEq(received[1], 399 * a);
        assertEq(_mark(), int256(a));
        _warp(1 days);
        _ethPrice(price);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        vm.roll(vm.getBlockNumber() + 5);
        WideReport memory r = _wide(399 * a);
        r.holdings = _usd(4_010_000e18);
        r.sentTo[0] = 399 * a;
        r.receivedFrom[1] = 399 * a;
        _deliverWide(r);
        assertEq(hub.reportOf(1).seq, r.seq, "stored");
        assertEq(_mark(), int256(a), "no report moves the mark");
        _crystallize();
        uint256 cap = FeeMath.profitCap(int256(a), 1_700_000_000, _now());
        assertEq(_paid(), cap / 2, "the fee on the daily cap of $10,000 alone");
        assertEq(usdc().balanceOf(address(hub)), a - cap / 2, "the principal stays");
    }

    // ── 2: no forged and corrected report leaves a later deposit to the fee ──────────────────────────

    /// $100 of capital at leg0, which makes $200. A forged report from leg19 claims $100 of outside
    /// money; the owner stops; leg0's $300 comes home in two settlements with an honest report from
    /// leg19 between them. The unwind charges half the $200 made, the mark ends at 0, and a new run of
    /// $50 stopped with no profit pays no fee.
    function test_aForgedThenCorrectedReportNeverChargesTheNextDeposit() public {
        _fundHub(100e6);
        _send(2, 100e6);
        usdc().mint(address(leg0), 200e6); // the profit
        _deliverWide(_wide(100e6));
        leg0.setStatus(false, false, 0); // still selling
        _stop();
        _relayMessages();
        _legBack(200e6);
        _step();
        _report(leg19); // the honest report
        _legBack(100e6);
        leg0.setStatus(true, false, 0);
        _step();
        assertFalse(_unwinding(address(hub)), "settled");
        assertEq(_paid(), 100e6, "half of the $200 made");
        assertEq(_ownerBalance(), 200e6);
        assertEq(_mark(), 0, "what a payout of the same cash leaves");
        _allowHere(address(hub));
        _allowRemoteLegs();
        _fundHub(50e6);
        _stop();
        _relayMessages();
        _step();
        assertFalse(_unwinding(address(hub)), "settled");
        assertEq(_paid(), 100e6, "nothing on the $50");
        assertEq(_ownerBalance(), 250e6);
    }

    // ── 5: money straight to the hub is capital ──────────────────────────────────────────────────────

    /// A stranger's mint at the hub and a plain transfer to it raise the mark by both, and a charge a
    /// day later finds no profit in them.
    function test_moneyStraightToTheHubIsCapitalNeverCharged() public {
        _fundHub(1_000e6);
        _donate(address(hub), Domains.ETHEREUM, 100e6, 501);
        usdc().mint(address(hub), 50e6);
        _warp(1 days);
        _instant();
        _crystallize();
        assertEq(_mark(), 1_150e6, "capital");
        assertEq(_paid(), 0, "never charged");
    }

    // ── 6: no report word moves the mark ─────────────────────────────────────────────────────────────

    /// Leg19 has sent $1,000 of its own home (the hub received it, sent it nothing). Every word of a
    /// report's head, and the words a forger appends, set in turn to 1, $500 and the figures' most: the
    /// mark never moves, whether the hub keeps, drops or refuses the report.
    function test_noReportWordMovesTheMark() public {
        _homeFrom19(1_000e6);
        int256 mark = _mark();
        uint256[3] memory xs = [uint256(1), 500e6, FeeMath.MAX_FIGURE];
        for (uint256 w; w < 27; ++w) {
            for (uint256 j; j < 3; ++j) {
                _tryWord(w, xs[j]);
                assertEq(_mark(), mark, "the mark never moves");
            }
        }
    }

    /// The same for any word and any value.
    function testFuzz_noReportWordMovesTheMark(uint256 w, uint256 x) public {
        _homeFrom19(1_000e6);
        int256 mark = _mark();
        _tryWord(w % 27, x);
        assertEq(_mark(), mark);
    }

    /// $50 of capital, and `amount` of leg19's own cash sent home and minted at the hub.
    function _homeFrom19(uint256 amount) internal {
        _fundHub(50e6);
        on(Domains.HYPEREVM);
        MockERC20(USDC_HYPEREVM).mint(address(leg19), amount);
        leg19.sendToHub(amount);
        _mintLast();
        assertEq(_mark(), 50e6);
    }

    /// A wide report from leg19 with word `w` of its head (from the report's first) set to `x`.
    function _tryWord(uint256 w, uint256 x) internal {
        WideReport memory r = _wide(0);
        r.sentTo[0] = 1_000e6;
        bytes memory body = abi.encode(StrategyMessages.REPORT, uint32(1), r);
        uint256 position = 32 * (3 + w) + 32;
        assembly ("memory-safe") {
            mstore(add(body, position), x)
        }
        try this.deliverBody(body) {} catch {}
    }

    // ── 7: the rate cut's checkpoint in its plain form ───────────────────────────────────────────────

    /// $1,000 at leg0; a forged report from leg19 claims $300 of outside money; the owner stops. Leg0
    /// sends home $1,100: half the $100 made is charged at its settlement. The rate is cut to 0, leg0
    /// sends $200 more: nothing more is charged.
    function test_aRateCutAppliesFromTheNextSettlement() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        _deliverWide(_wide(300e6));
        leg0.setStatus(false, false, 0);
        _stop();
        _relayMessages();
        _legBack(1_100e6);
        _step();
        assertEq(_paid(), 50e6, "half of the $100 made");
        _setRate(0);
        assertEq(_mark(), 0, "the $100 above the mark paid its fee at the old rate");
        _legBack(200e6);
        leg0.setStatus(true, false, 0);
        _step();
        assertEq(_paid(), 50e6, "the cut: nothing more");
        assertEq(_ownerBalance(), 1_300e6 - 50e6);
        assertFalse(_unwinding(address(hub)));
    }

    // ── 4: no stranger's money holds a settlement ────────────────────────────────────────────────────

    /// During the unwind, a tiny Circle mint whose forward Circle's fee would refuse (0.0005 USDC, a
    /// minimum fee of one unit) and a plain transfer of $3 reach each leg. Nothing waits on either:
    /// each leg sends its whole USDC home, the strategy settles, and the owner is paid all of it but the
    /// fee: it is the strategy's profit (half of it at 50 %).
    function test_strangersMoneyAtTheLegsNeverHoldsTheSettlement() public {
        _fundHub(100e6);
        _stop();
        _relayMessages();
        MockTokenMessenger(MESSENGER).setMinFeeBp(1);
        MockTokenMessenger(MESSENGER).setMinFeeFloor(1);
        WorldLeg[3] memory legs = [leg0, leg3, leg19];
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i; i < 3; ++i) {
            _donate(address(legs[i]), ds[i], 500, 600 + i);
            on(ds[i]);
            _usdcAt(address(legs[i]), ds[i]).mint(address(legs[i]), 3e6);
            legs[i].sendToHub(_usdcAt(address(legs[i]), ds[i]).balanceOf(address(legs[i])));
        }
        _mintAt(address(hub));
        _report(leg3);
        _report(leg19);
        _step();
        assertFalse(_unwinding(address(hub)), "settled: nothing waits");
        uint256 profit = 3 * (3e6 + 500);
        assertEq(_paid(), profit / 2, "profit, never capital");
        assertEq(_ownerBalance(), 100e6 + profit - profit / 2, "the rest to the owner");
    }
}

