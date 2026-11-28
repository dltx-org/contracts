// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Test.sol";
import {Domains} from "./Helpers.sol";
import {HubWorld, IHubOwner, WorldLeg} from "./fixtures/HubWorld.sol";
import {MockTransmitter} from "./mocks/Mocks.sol";
import {MockAggregator} from "./mocks/MockAggregator.sol";
import {Hub} from "../src/Hub.sol";
import {HubValue} from "../src/HubValue.sol";
import {HubState} from "../src/HubState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubFee, IHubUnwind} from "../src/interfaces/IHub.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {FeeMath} from "../src/lib/FeeMath.sol";
import {PriceSource} from "../src/lib/PriceSource.sol";
import {LegReport, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Assets, Holding, HubParams, MemberTypes} from "../src/Types.sol";

/*
 * The hub's fee module in the hub's world: the hub on Ethereum with legs on Arbitrum (link 0, leg3) and
 * HyperEVM (link 1, leg19), whose figures reach it by their reports, and a leg on its own chain (link 2,
 * leg0), recorded by the snapshot. ETH / USD is a Chainlink double (8 decimals). The fee address is
 * `FEES`, the registry's admin key `ADMIN`, the run's key group 3's. A usable value is a snapshot,
 * leg3's report 60 s later and leg19's 90 s later; the charge then lands 90 s after the snapshot.
 * Amounts are USDC units (6 decimals); expected figures are computed by hand beside them.
 */
abstract contract HubFeeWorld is HubWorld {
    address internal KEY;
    IHubFee internal fee; // the hub, through its fee module's selectors
    uint256 internal snapAt;
    int256 internal price = 2_500e8;

    function hubParams() internal view virtual override returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 1_500, false));
    }

    function setUp() public virtual override {
        vm.warp(1_700_000_000);
        vm.roll(1_000);
        super.setUp();
        KEY = GROUP_KEY(3);
        fee = IHubFee(address(hub));
        reg.setFeeAddress(FEES);
    }

    // ── time ─────────────────────────────────────────────────────────────────────────────────────────

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _warp(uint256 dt) internal {
        vm.warp(_now() + dt);
        vm.roll(vm.getBlockNumber() + dt / 12 + 1);
    }

    // ── driving ──────────────────────────────────────────────────────────────────────────────────────

    /// The owner adds capital to the hub (group 3), every leg told of the run.
    function _fundHub(uint256 amount) internal {
        _fund(amount, 3);
        _relayMessages();
    }

    /// The hints: the ETH / USD feed's latest round.
    function _r() internal view returns (uint80[] memory r) {
        r = new uint80[](1);
        r[0] = ethUsd.latest();
    }

    function _r(uint80 id) internal pure returns (uint80[] memory r) {
        r = new uint80[](1);
        r[0] = id;
    }

    function _snap() internal {
        vm.prank(KEY);
        fee.snapshot();
        snapAt = _now();
    }

    /// `leg` reports at time `t`, a few blocks on.
    function _reportAt(WorldLeg leg, uint256 t) internal {
        vm.warp(t);
        vm.roll(vm.getBlockNumber() + 5);
        _report(leg);
    }

    /// A usable value: a fresh round at `price`, a snapshot now, leg3's report 60 s later, leg19's 90 s.
    function _instant() internal {
        _ethPrice(price);
        _snap();
        _reportAt(leg3, snapAt + 60);
        _reportAt(leg19, snapAt + 90);
    }

    /// Leg19's USD position set to `usd` whole dollars, then a usable value.
    function _value(int256 usd) internal {
        int256 d = usd * 1e18 - leg19.usdPosition();
        if (d != 0) leg19.trade(0, d);
        _instant();
    }

    function _v() internal view returns (bool ok, int256 v, bytes32 why) {
        return _valueAt(_r());
    }


    function _refused(bytes4 why) internal view {
        (bool ok, int256 v, bytes32 w) = _v();
        assertFalse(ok, "refused");
        assertEq(v, 0);
        assertEq(bytes4(w), why, "the reason");
    }

    function _crystallize() internal {
        uint80[] memory r = _r();
        vm.prank(KEY);
        fee.crystallize(r);
    }

    function _payout(uint256 amount) internal {
        uint80[] memory r = _r();
        vm.prank(KEY);
        fee.payout(amount);
    }

    function _setRate(uint16 bp) internal {
        vm.prank(ADMIN);
        fee.setFeeRate(bp);
    }

    /// The owner stops the strategy: revoked and unwinding.
    function _stopHub() internal {
        vm.prank(OWNER);
        _ownerStop(address(hub));
    }

    /// Leg19's forged report, as Circle would deliver one from it: the next sequence number, observed at
    /// `observedAt`, its counters toward the hub.
    function _forge19(Holding[] memory h, uint256 sentToHub, uint256 fromHub, uint256 observedAt) internal {
        LegReport memory r;
        r.seq = hub.reportOf(1).seq + 1;
        r.observedAt = uint64(observedAt);
        r.observationBlock = uint64(vm.getBlockNumber());
        r.holdings = h;
        r.sentTo[0] = sentToHub;
        r.receivedFrom[0] = fromHub;
        r.status.settled = true;
        on(Domains.ETHEREUM);
        MockTransmitter(TRANSMITTER).deliver(
            address(hub), Domains.HYPEREVM, bytes32(uint256(uint160(address(leg19)))), StrategyMessages.report(1, r)
        );
    }

    function _usd(int256 usd18) internal pure returns (Holding[] memory h) {
        h = new Holding[](1);
        h[0] = Holding(Assets.USD, usd18);
    }

    /// A stranger's mint of `amount` at `member` on chain `d`: money from outside the strategy.
    function _donate(address member, uint32 d, uint256 amount, uint256 nonce) internal {
        uint32 back = domain;
        on(d);
        bytes memory m = abi.encodePacked(
            abi.encodePacked(
                uint32(1), uint32(3), d, bytes32(nonce), _b(MESSENGER), _b(MESSENGER), _b(member), uint32(1000), uint32(1000)
            ),
            abi.encodePacked(uint32(1), _b(USDC_ARBITRUM), _b(member), amount, _b(STRANGER), uint256(0), uint256(0), uint256(0))
        );
        if (member == address(hub)) IHubUnwind(address(hub)).receiveMint(m, "");
        else WorldLeg(member).receiveMint(m, "");
        on(back);
    }

    /// The worked example: $10,000 of capital added; $4,000 to leg3, $3,000 to leg19, $2,000 to leg0; leg3 long
    /// 1 ETH bought at $2,500, leg19 short 1 ETH sold at $2,620: at $2,500 the strategy is worth $10,120.
    function _worked() internal {
        _fundHub(10_000e6);
        _send(0, 4_000e6);
        _send(1, 3_000e6);
        _send(2, 2_000e6);
        _mintAt(address(leg3));
        _mintAt(address(leg19));
        leg3.trade(1e18, -2_500e18);
        leg19.trade(-1e18, 2_620e18);
    }

    // ── reading ──────────────────────────────────────────────────────────────────────────────────────

    function _lastFeeAt() internal view returns (uint64) {
        return uint64(uint256(_feeWord(0)) >> 48);
    }

    function _rate() internal view returns (uint16) {
        return uint16(uint256(_feeWord(0)) >> 32);
    }

    function _pending() internal view returns (uint16) {
        return uint16(uint256(_feeWord(3)));
    }

    /// Each link's report sequence the latest value used: leg3's, leg19's, none for leg0.
    function _seqs() internal view returns (uint64[4] memory s) {
        s[0] = hub.reportOf(0).seq;
        s[1] = hub.reportOf(1).seq;
    }

    function _paid() internal view returns (uint256) {
        return usdc().balanceOf(FEES);
    }

    function _countEvents(Vm.Log[] memory logs, bytes32 topic) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic) ++n;
        }
    }
}

/// The performance fee at 15 %.
contract HubFeeTest is HubFeeWorld {

    // ── the valuation from every remote leg ──────────────────────────────────────────────────────────

    /// Two remote reports: the value at the later one's instant, every asset priced at the round in
    /// effect then. Leg3 long 1 ETH; ETH moves from $2,500 to $2,600 between the two reports: valued at
    /// $2,600, $10,100; the snapshot's round, no longer in effect at that instant, is refused.
    function test_twoRemoteReportsValueAtTheLatestInstant() public {
        _fundHub(10_000e6);
        _send(0, 4_000e6);
        _mintAt(address(leg3));
        leg3.trade(1e18, -2_500e18);
        _warp(1 days);
        uint80 before = _ethPrice(2_500e8);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 75);
        uint80 inEffect = _ethPrice(2_600e8);
        _reportAt(leg19, snapAt + 90);
        (bool ok, int256 v,) = _valueAt(_r(inEffect));
        assertTrue(ok);
        assertEq(v, 10_100e6, "6,000 at the hub + 4,000 - 2,500 + 2,600 at leg3");
        bytes32 why;
        (ok, v, why) = _valueAt(_r(before));
        assertFalse(ok);
        assertEq(bytes4(why), PriceSource.BadRound.selector);
    }

    /// Every remote report must be observed 60 to 180 s after the snapshot: 59 s or 181 s refuses the
    /// value, whichever leg it is.
    function test_aReportOutsideTheWindowRefusesTheValue() public {
        _fundHub(1_000e6);
        _snap();
        _reportAt(leg3, snapAt + 59);
        _reportAt(leg19, snapAt + 90);
        _refused(HubState.SnapshotIncomplete.selector);
        _reportAt(leg3, snapAt + 100);
        (bool ok, int256 v,) = _v();
        assertTrue(ok);
        assertEq(v, 1_000e6);
        _reportAt(leg19, snapAt + 180);
        (ok,,) = _v();
        assertTrue(ok, "180 s after");
        _reportAt(leg19, snapAt + 181);
        _refused(HubState.SnapshotIncomplete.selector);
    }

    /// A report observed before the snapshot never completes it, however recent.
    function test_aReportBeforeTheSnapshotNeverCompletesIt() public {
        _fundHub(1_000e6);
        _report(leg3);
        _report(leg19);
        _warp(1);
        _snap();
        _refused(HubState.SnapshotIncomplete.selector);
    }

    /// A remote leg that never reported, or whose report is older than 40 minutes, refuses the value.
    function test_aMissingReportRefusesTheValue() public {
        _fundHub(1_000e6);
        _snap();
        _reportAt(leg3, snapAt + 60);
        _refused(HubState.StaleReport.selector); // leg19 never reported
        _reportAt(leg19, snapAt + 90);
        (bool ok,,) = _v();
        assertTrue(ok);
        vm.warp(snapAt + 60 + 40 minutes + 1);
        // a report that old is always after a snapshot older still: the snapshot's age refuses first
        _refused(HubState.NoSnapshot.selector);
    }

    /// The snapshot's age is checked before any leg is read: a stale snapshot is refused as such even
    /// while a leg's report is missing.
    function test_aStaleSnapshotIsRefusedBeforeAnyLegIsRead() public {
        _fundHub(1_000e6);
        _snap();
        vm.warp(snapAt + 40 minutes + 1);
        _refused(HubState.NoSnapshot.selector);
    }

    /// A leg on the hub's chain answering a reading the value cannot use (the wrong shape, a count beyond
    /// `uint64`, a quantity whose comparison with the snapshot's would overflow) refuses the value as moved:
    /// `payout` pays and defers the fee, never reverts; once the leg answers well again the fee is charged.
    function test_aSameChainReadingOfTheWrongShapeDefersThePayout() public {
        _malformedDefers(1);
    }

    function test_aSameChainReadingBeyondUint64DefersThePayout() public {
        _malformedDefers(2);
    }

    function test_aSameChainReadingThatWouldOverflowTheComparisonDefersThePayout() public {
        _malformedDefers(3);
    }

    function _malformedDefers(uint8 mode) internal {
        _fundHub(10_000e6);
        _send(2, 2_000e6);
        leg0.trade(1e18, -2_500e18);
        leg19.trade(0, 120e18); // $120 of profit
        _warp(3 days);
        _instant();
        (bool ok, int256 v,) = _v();
        assertTrue(ok);
        assertEq(v, 10_120e6);
        leg0.setHoldingsMode(mode);
        _refused(HubState.PositionMoved.selector);
        uint80[] memory rounds = _r();
        vm.prank(KEY);
        vm.expectRevert(HubState.PositionMoved.selector);
        fee.crystallize(rounds);
        _payout(10e6); // within the mark: paid, no value needed
        assertEq(usdc().balanceOf(OWNER), 10e6, "paid");
        assertEq(_paid(), 0);
        leg0.setHoldingsMode(0);
        _crystallize();
        assertEq(_paid(), 18e6, "the leg answers well again: 15 % of the $120");
        // a snapshot refuses such a reading outright
        leg0.setHoldingsMode(mode);
        vm.prank(KEY);
        vm.expectRevert(HubState.PositionMoved.selector);
        fee.snapshot();
    }

    /// A same-chain reading runs within `STATUS_GAS` and answers within the encoding of 16 holdings: a
    /// leg that burns its gas, or answers 200 kB, reads as moved within a bounded cost, never taking
    /// the caller's gas with it, and an answer that long is never copied.
    function test_aSameChainReadingIsCappedInGasAndSize() public {
        _fundHub(10_000e6);
        _send(2, 2_000e6);
        _instant();
        uint80[] memory r = _r();
        uint256 g = gasleft();
        (bool ok,, bytes32 why) = _valueAt(r);
        uint256 usual = g - gasleft();
        assertTrue(ok);
        leg0.setHoldingsMode(4);
        bytes4 w;
        (ok,, w,) = fee.valuation{gas: 2_000_000}(r);
        why = bytes32(w);
        assertFalse(ok);
        assertEq(bytes4(why), HubState.PositionMoved.selector, "a burnt read is a moved position");
        leg0.setHoldingsMode(5);
        g = gasleft();
        (ok,, why) = _valueAt(r);
        uint256 used = g - gasleft();
        assertFalse(ok);
        assertEq(bytes4(why), HubState.PositionMoved.selector);
        // the leg pays for its own 200 kB (about 95,000 gas); the hub copies none of it
        assertLt(used, usual + 140_000, "a 200 kB answer is never copied");
    }

    /// A same-chain reading holds at most 16 holdings, as a report does: 17 refuse the snapshot.
    function test_aSameChainReadingHoldsAtMostSixteenHoldings() public {
        _fundHub(1_000e6);
        leg0.trade(1e18, 0);
        leg0.setExtraHoldings(15); // USD, ETH and 15 more
        vm.prank(KEY);
        vm.expectRevert(HubState.PositionMoved.selector);
        fee.snapshot();
        leg0.setExtraHoldings(14);
        _snap();
        assertEq(uint256(_feeWord(6)), _now());
    }

    // ── a report that takes a finalized message's time to arrive ─────────────────────────────────────

    /// A usable value whose Arbitrum leg's report is observed 90 s after the snapshot and reaches the hub
    /// `delay` later (a finalized message from that chain takes 13 to 19 minutes); leg19's is at once.
    function _slowInstant(uint256 delay) internal {
        _ethPrice(price);
        _snap();
        _reportAt(leg19, snapAt + 60);
        vm.warp(snapAt + 90);
        vm.roll(vm.getBlockNumber() + 5);
        on(Domains.ARBITRUM);
        leg3.report();
        on(Domains.ETHEREUM);
        _warp(delay);
        _relayMessages();
    }

    /// The Arbitrum leg's report relayed 19 minutes after it was observed still values the strategy, and a
    /// fee is charged and paid on that value.
    function test_aReportRelayedNineteenMinutesLaterStillValues() public {
        _worked();
        _warp(3 days);
        _slowInstant(19 minutes);
        (bool ok, int256 v,) = _v();
        assertTrue(ok, "a 19 minute old report");
        assertEq(v, 10_120e6);
        _crystallize();
        assertEq(_paid(), 18e6, "the fee on that value");
        _warp(3 days);
        _slowInstant(19 minutes);
        _payout(102e6);
        assertEq(_mark(), 10_000e6, "paid out on a slow report");
    }

    /// The snapshot, and with it every report taken after it, serves for 40 minutes: a report that
    /// reaches the hub later than that is refused, because the snapshot it completes is by then too old.
    function test_aReportRelayedAfterFortyMinutesIsRefused() public {
        _fundHub(1_000e6);
        _slowInstant(40 minutes - 90);
        (bool ok,,) = _v();
        assertTrue(ok, "the snapshot is exactly 40 minutes old");
        _warp(1);
        _refused(HubState.NoSnapshot.selector);
        _slowInstant(41 minutes);
        _refused(HubState.NoSnapshot.selector);
    }

    /// A report from the future is refused, so a forgery can't stay fresh for ever.
    function test_aReportFromTheFutureIsRefused() public {
        _fundHub(1_000e6);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        _forge19(_usd(0), 0, 0, _now() + 61);
        _refused(HubState.FutureReport.selector);
    }

    /// A report taken within 3 blocks of its leg's move between its chain and its venue is refused.
    function test_aReportWithinThreeBlocksOfAMoveIsRefused() public {
        _fundHub(1_000e6);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        leg19.setLastMove(uint64(vm.getBlockNumber() - 2));
        _report(leg19);
        _refused(HubState.MoveSettling.selector);
        vm.warp(snapAt + 95);
        leg19.setLastMove(uint64(vm.getBlockNumber() - 3));
        _report(leg19);
        (bool ok,,) = _v();
        assertTrue(ok, "3 blocks after: settled");
    }

    function test_anAssetNoPinPricesIsRefused() public {
        _fundHub(1_000e6);
        leg19.setExtraHoldings(1);
        _instant();
        _refused(HubState.UnknownAsset.selector);
    }

    /// No snapshot, or one older than 40 minutes, refuses the value.
    function test_noSnapshotOrAStaleOneRefusesTheValue() public {
        _fundHub(1_000e6);
        _refused(HubState.NoSnapshot.selector);
        _instant();
        (bool ok,,) = _v();
        assertTrue(ok);
        vm.warp(snapAt + 40 minutes + 1);
        _refused(HubState.NoSnapshot.selector);
    }

    /// The pair terms: the hub's $100 burn to leg3 counts while in flight, and once landed; leg3's $50
    /// back, landed at the hub before leg3 reports it, cancels its double count. Every dollar once.
    function test_moneyInFlightCountsOnceInEitherOrder() public {
        _fundHub(1_000e6);
        _send(0, 100e6);
        _instant();
        (, int256 v,) = _v();
        assertEq(v, 1_000e6, "in flight: 900 at the hub, 100 in the pair term");
        _mintAt(address(leg3));
        _warp(10 minutes);
        _instant();
        (, v,) = _v();
        assertEq(v, 1_000e6, "landed");
        _warp(10 minutes);
        _instant();
        on(Domains.ARBITRUM);
        vm.prank(KEY);
        leg3.send(0, 50e6, false, 0);
        on(Domains.ETHEREUM);
        _mintAt(address(hub)); // landed after leg3's report
        (, v,) = _v();
        assertEq(v, 1_000e6, "the negative term cancels the double count");
        _warp(10 minutes);
        _instant();
        (, v,) = _v();
        assertEq(v, 1_000e6);
    }

    /// Every product and quotient toward −∞: a wei of ETH owed is a whole USDC unit off the value.
    function test_theValueRoundsTowardMinusInfinity() public {
        _fundHub(5e6);
        leg0.trade(-1, 0);
        _instant();
        (, int256 v,) = _v();
        assertEq(v, 5e6 - 1);
    }

    /// A leg on the hub's chain that sells and buys back the same ETH after the snapshot is refused by its
    /// count of operations, its quantities equal.
    function test_aSellAndBuyBackIsRefusedByTheOperationCount() public {
        _fundHub(1_000e6);
        leg0.trade(1e18, 0);
        _instant();
        (bool ok,,) = _v();
        assertTrue(ok);
        leg0.trade(-1e18, 1_000e18);
        leg0.trade(1e18, -1_010e18);
        assertEq(leg0.ethPosition(), 1e18, "the same ETH");
        _refused(HubState.PositionMoved.selector);
    }

    /// What no call of the leg does (a liquidation) is caught by the 1 bp re-read; an interest-sized
    /// change within 1 bp, and moves between members, are not, and count once.
    function test_aLiquidationIsRefusedInterestAndMemberMovesAreNot() public {
        _fundHub(1_000e6);
        _send(2, 500e6);
        leg0.trade(4e18, -10_000e18);
        _instant();
        (, int256 before,) = _v();
        assertEq(before, 1_000e6);
        leg0.liquidate(0.0004e18 - 1); // within 1 bp of 4 ETH
        (bool ok,,) = _v();
        assertTrue(ok, "interest-sized");
        _send(2, 100e6); // a member move: counted by the pair terms, no operation
        vm.prank(KEY);
        leg0.send(0, 40e6, false, 0);
        (bool ok2, int256 after_,) = _v();
        assertTrue(ok2);
        assertEq(after_, before, "the moves count once; the snapshot's quantities are the value's");
        leg0.liquidate(-1e18);
        _refused(HubState.PositionMoved.selector);
    }

    /// The caller's round hints: only the round in effect at the instant, one hint per feed, within the
    /// pin's hour at that instant; the latest round when none later exists.
    function test_priceHintsBeforeAfterStaleAndLatest() public {
        _fundHub(1_000e6);
        leg3.trade(1e18, -2_500e18);
        _ethPrice(2_500e8);
        _snap();
        vm.warp(snapAt + 30);
        uint80 inEffect = _ethPrice(2_510e8);
        _reportAt(leg3, snapAt + 60);
        _reportAt(leg19, snapAt + 90);
        vm.warp(snapAt + 95);
        uint80 after_ = _ethPrice(2_520e8);
        (bool ok,, bytes32 why) = _valueAt(_r(inEffect - 1));
        assertEq(bytes4(why), PriceSource.BadRound.selector, "a round before the one in effect");
        (ok,, why) = _valueAt(_r(after_));
        assertEq(bytes4(why), PriceSource.BadRound.selector, "a round after");
        (ok,,) = _valueAt(_r(inEffect));
        assertTrue(ok);
        (ok,, why) = _valueAt(new uint80[](0));
        assertEq(bytes4(why), PriceSource.BadRound.selector, "one hint per feed");
        uint80[] memory two = new uint80[](2);
        (two[0], two[1]) = (inEffect, inEffect);
        (ok,, why) = _valueAt(two);
        assertEq(bytes4(why), PriceSource.BadRound.selector, "no more either");
        // fresh at the snapshot, past the pin's hour at the reports' instant
        vm.warp(snapAt + 95 + ETH_MAX_AGE - 1);
        _snap();
        _reportAt(leg3, snapAt + 60);
        _reportAt(leg19, snapAt + 90);
        (ok,, why) = _valueAt(_r(after_));
        assertEq(bytes4(why), PriceSource.StalePrice.selector, "older than the pin's hour at the instant");
        uint80 latest = _ethPrice(2_530e8);
        _snap();
        _reportAt(leg3, snapAt + 60);
        _reportAt(leg19, snapAt + 90);
        (ok,,) = _valueAt(_r(latest));
        assertTrue(ok, "the latest round");
    }

    /// A stale price refuses the snapshot itself.
    function test_aStalePriceRefusesTheSnapshot() public {
        _fundHub(1_000e6);
        _warp(ETH_MAX_AGE + 1);
        vm.prank(KEY);
        vm.expectRevert(PriceSource.StalePrice.selector);
        fee.snapshot();
        _ethPrice(2_500e8);
        _snap();
        assertEq(uint256(_feeWord(6)), _now(), "the snapshot's time");
    }

    /// Only the run's key takes a snapshot.
    function test_onlyTheRunsKeySnapshots() public {
        _fundHub(1_000e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.snapshot();
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.snapshot();
    }

    /// The sequencer check reads the value module's own feed: zero on Ethereum (none to check, as every
    /// test here). With one, a sequencer down refuses the snapshot, and one restarted within the grace
    /// hour before the instant refuses the value.
    function test_aSequencerFeedRefusesTheSnapshotAndTheValueWhenDown() public {
        assertEq(valueModule.SEQUENCER(), address(0));
        MockAggregator seq = new MockAggregator(0);
        HubValue withSeq = new HubValue(USDC_ETHEREUM, address(seq));
        // a hub logic that pins that value module; the world's strategy created anew on it
        hubImpl = new Hub(
            USDC_ETHEREUM, address(feeModule), address(feeModule).codehash, address(unwindModule), address(unwindModule).codehash, address(ownerModule), address(ownerModule).codehash, address(withSeq), address(withSeq).codehash
        );
        _rebuild("with a sequencer");
        fee = IHubFee(address(hub));
        assertEq(HubValue(Hub(address(hub)).VALUE()).SEQUENCER(), address(seq));
        _fundHub(1_000e6);
        seq.setStatus(seq.id(1, 1), 1, _now()); // down
        vm.prank(KEY);
        vm.expectRevert(PriceSource.SequencerDown.selector);
        fee.snapshot();
        seq.setStatus(seq.id(1, 2), 0, _now() - 2 hours);
        _instant();
        (bool ok,,) = _v();
        assertTrue(ok);
        seq.setStatus(seq.id(1, 3), 0, _now() - 10 minutes); // restarted since the instant less an hour
        _refused(PriceSource.SequencerDown.selector);
    }

    // ── crystallize ──────────────────────────────────────────────────────────────────────────────────

    /// The worked example three days after creation: the cap allows $150, above the $120 of profit;
    /// `crystallize` charges 15 % × 120 = $18 (mark $10,102), as `preview` said; a `payout` of $102 the
    /// same day (within the mark: fee-free) brings the strategy back to its starting value.
    function test_theWorkedExampleChargesEighteenDollars() public {
        _worked();
        _warp(3 days);
        _instant();
        (bool ok, int256 v,) = _v();
        assertTrue(ok);
        assertEq(v, 10_120e6);
        (, bytes32 why,,, uint256 profit, uint256 capped, uint256 f, uint256 chargeableAt) = fee.preview(_r());
        assertEq(why, bytes32(0));
        assertEq(profit, 120e6);
        assertEq(capped, 120e6);
        assertEq(f, 18e6, "preview: what crystallize will charge");
        assertLe(chargeableAt, _now());
        _crystallize();
        assertEq(_paid(), 18e6, "to the cent");
        assertEq(_mark(), 10_102e6);
        assertEq(_lastFeeAt(), _now());
        _payout(102e6);
        assertEq(_paid(), 18e6, "within the mark: no fee");
        assertEq(_mark(), 10_000e6);
        (, v,) = _v();
        assertEq(v, 10_000e6, "back to the starting value");
    }

    /// One day after creation the cap is $50 of a $10,000 mark: $7.50, the rest above the mark.
    function test_oneDayLaterTheChargeIsCapped() public {
        _worked();
        _warp(1 days - 90);
        _instant();
        _crystallize();
        assertEq(_paid(), 7.5e6);
        assertEq(_mark(), 10_042.5e6);
    }

    /// The fee's events carry the sequence number of every link's report the value used: leg3's and
    /// leg19's, none for the leg on the hub's chain.
    function test_feeEventsCarryEveryLinksSequence() public {
        _worked();
        _report(leg3); // leg3 at sequence 2 in the value below, leg19 at 1
        _warp(3 days);
        _instant();
        uint64[4] memory s = [uint64(2), uint64(1), uint64(0), uint64(0)];
        assertEq(abi.encode(_seqs()), abi.encode(s));
        vm.expectEmit(address(hub));
        emit HubState.FeeCharged(10_120e6, 10_000e6, 120e6, 18e6, 10_102e6, 1_500, uint64(snapAt), s);
        _crystallize();
    }

    function test_crystallizeOnlyByTheKeyAndAtMostOnceADay() public {
        _fundHub(1_000e6);
        uint80[] memory r = _r();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.crystallize(r);
        vm.prank(KEY);
        vm.expectRevert(HubState.TooSoon.selector);
        fee.crystallize(r);
    }

    /// After a day with no new profit nothing is charged and the time of the last fee stays; a negative
    /// value too.
    function test_noProfitOrANegativeValueChangesNothing() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        uint64 created = _lastFeeAt();
        _warp(2 days);
        _instant();
        _crystallize();
        assertEq(_mark(), 1_000e6);
        assertEq(_lastFeeAt(), created);
        leg0.trade(0, -3_000e18);
        _warp(1 days);
        _instant();
        (, int256 v,) = _v();
        assertLt(v, 0);
        _crystallize();
        assertEq(_paid(), 0);
        assertEq(_lastFeeAt(), created);
    }

    /// A profit whose fee rounds to zero leaves the mark and the time of the last fee; a later, larger
    /// profit is charged in full.
    function test_aSubUnitFeeWaitsThenIsChargedInFull() public {
        _fundHub(10_000e6);
        _send(2, 9_900e6);
        uint64 created = _lastFeeAt();
        _warp(2 days);
        leg0.trade(0, 6e12);
        _instant();
        _crystallize();
        assertEq(_mark(), 10_000e6);
        assertEq(_lastFeeAt(), created);
        leg0.trade(0, (40e6 - 6) * 1e12);
        _warp(1 days);
        _instant();
        _crystallize();
        assertEq(_paid(), 6e6, "15 % of the whole $40");
        assertEq(_mark(), 10_034e6);
    }

    /// With no fee address the charge is deferred: the mark stays, the profit stays above it.
    function test_noFeeAddressDefers() public {
        reg.setFeeAddress(address(0));
        _worked();
        _warp(3 days);
        _instant();
        (, bytes32 why,,,,, uint256 f,) = fee.preview(_r());
        assertEq(bytes4(why), HubState.NoFeeAddress.selector);
        assertEq(f, 0);
        vm.expectEmit(address(hub));
        emit HubState.FeeDeferred(HubState.NoFeeAddress.selector);
        _crystallize();
        assertEq(_mark(), 10_000e6);
    }

    /// The daily cap and its 7-day window on the MARK: a forged report inflating leg19 is capped at
    /// 0.525 % of the mark after 100 idle days, whatever it claims and however much the hub holds; the
    /// excess is never charged once the forgery is gone.
    function test_aForgedReportIsCappedOnTheMark() public {
        _fundHub(30_000e6);
        _send(2, 10_000e6);
        _warp(100 days);
        _ethPrice(2_500e8);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        _forge19(_usd(int256(uint256(type(uint120).max))), 0, 0, _now());
        _crystallize();
        uint256 taken = _paid();
        assertEq(taken, 157.5e6, "15 % x 0.5 % x 7 days of $30,000");
        // the forgery gone: leg19's own reports are again the latest; the value is below the new mark
        _report(leg19);
        _warp(1 days);
        _instant();
        assertEq(hub.reportOf(1).seq, 2, "the forged 1 superseded");
        _crystallize();
        assertEq(_paid(), taken, "the excess never charged");
    }

    /// A payout beyond the capital pays the fee on its part above the mark at once, even on the first day,
    /// and leaves the mark at 0; a mark of 0 then caps every charge at zero.
    function test_aPayoutBeyondTheCapitalLeavesAMarkOfZero() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        usdc().mint(address(leg0), 100e6); // $100 of profit, in cash at the leg
        vm.prank(KEY);
        leg0.send(0, 1_050e6, false, 0);
        _payout(1_050e6);
        assertEq(_paid(), 7.5e6, "15 % of the $50 above the mark");
        assertEq(_mark(), 0, "never below 0");
        _warp(2 days);
        _instant();
        (, int256 v,) = _v();
        assertEq(v, 50e6);
        _crystallize();
        assertEq(_paid(), 7.5e6, "a mark of 0 caps the charge at 0");
    }

    /// The hub short of USDC for the fee: `crystallize` refuses (`NeedUsdc`).
    function test_crystallizeShortOfUsdcRefuses() public {
        _fundHub(10_000e6);
        _send(2, 10_000e6);
        leg0.trade(0, 120e18);
        _warp(3 days);
        _instant();
        uint80[] memory r = _r();
        vm.prank(KEY);
        vm.expectRevert(HubState.NeedUsdc.selector);
        fee.crystallize(r);
    }

    /// A fee transfer refused (the fee address frozen by USDC's issuer) is set aside, outside the value;
    /// `claimFee` pays it later, to the fee address only.
    function test_aFrozenFeeAddressSetsTheFeeAside() public {
        _worked();
        _warp(3 days);
        _instant();
        usdc().setFrozen(FEES, true);
        vm.expectEmit(address(hub));
        emit HubState.FeeSetAside(18e6);
        _crystallize();
        assertEq(_feeOwed(), 18e6);
        assertEq(_mark(), 10_102e6);
        (, int256 v,) = _v();
        assertEq(v, 10_102e6, "the fee set aside is outside the value");
        fee.claimFee(); // still frozen: nothing, no revert
        assertEq(_feeOwed(), 18e6);
        usdc().setFrozen(FEES, false);
        vm.prank(STRANGER);
        fee.claimFee();
        assertEq(_paid(), 18e6);
        assertEq(_feeOwed(), 0);
        assertEq(_booked(), 982e6);
    }

    // ── payout ───────────────────────────────────────────────────────────────────────────────────────

    /// USDC goes to the owner's account and to no one else; only the run's key pays out, never what is
    /// set aside.
    function test_payoutPaysTheOwnerOnly() public {
        _fundHub(100e6);
        vm.expectEmit(address(hub));
        emit HubState.Payout(OWNER, 10e6);
        _payout(10e6);
        assertEq(usdc().balanceOf(OWNER), 10e6);
        assertEq(usdc().balanceOf(address(hub)), 90e6);
        assertEq(usdc().balanceOf(FEES), 0);
        assertEq(usdc().balanceOf(KEY), 0);
        assertEq(_mark(), 90e6);
        assertEq(_booked(), 90e6);
        uint80[] memory r = _r();
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.payout(1e6);
        vm.prank(OWNER);
        vm.expectRevert(MemberState.NotExecution.selector);
        fee.payout(1e6);
        _setFeeOwed(5e6);
        vm.prank(KEY);
        vm.expectRevert(HubState.NeedUsdc.selector);
        fee.payout(86e6);
        // the module itself, outside a hub, refuses
        vm.prank(KEY);
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.payout(1);
    }

    /// A payout needs no value: within the mark it pays at once, fee-free, whatever the time or the
    /// readings; the profit above the mark stays for the next `crystallize`.
    function test_aPayoutWithinTheMarkNeedsNoValueAndKeepsTheProfit() public {
        _worked();
        _payout(1e6); // the first day
        _warp(3 days);
        _ethPrice(2_500e8);
        _payout(1e6); // no snapshot
        _instant();
        _payout(990e6);
        assertEq(_paid(), 0);
        assertEq(_mark(), 10_000e6 - 992e6);
        (, int256 v,) = _v();
        assertEq(v - _mark(), 120e6, "the profit above the mark unchanged");
        assertEq(usdc().balanceOf(OWNER), 992e6);
        vm.prank(KEY);
        leg0.send(0, 30e6, false, 0);
        _crystallize();
        assertEq(_paid(), 18e6);
    }

    /// No fee address: a payout's fee on its part above the mark is forgiven, the owner keeping it.
    function test_aPayoutWithNoFeeAddressForgivesItsFee() public {
        _fundHub(1_000e6);
        _send(2, 1_000e6);
        usdc().mint(address(leg0), 100e6);
        leg0.sendToHub(1_100e6);
        reg.setFeeAddress(address(0));
        vm.expectEmit(address(hub));
        emit HubState.PayoutFee(100e6, 0, 15e6, 1_500);
        _payout(1_100e6);
        assertEq(usdc().balanceOf(OWNER), 1_100e6);
        assertEq(_paid(), 0);
        assertEq(_mark(), 0);
    }

    function test_payoutAboveTheFreeUsdcIsRefused() public {
        _fundHub(10e6);
        uint80[] memory r = _r();
        vm.prank(KEY);
        vm.expectRevert(HubState.NeedUsdc.selector);
        fee.payout(11e6);
    }

    /// Whatever a forged report claims (any holdings, any counters), `payout` pays and never reverts: the
    /// fee is charged within its bound or deferred.
    function testFuzz_payoutNeverRevertsOnAForgedReport(int256 usd, int256 eth, uint256 sent, uint256 received, bytes32 asset)
        public
    {
        _fundHub(10_000e6);
        _send(2, 5_000e6);
        _warp(3 days);
        _ethPrice(2_500e8);
        _snap();
        _reportAt(leg3, snapAt + 60);
        vm.warp(snapAt + 90);
        Holding[] memory h = new Holding[](2);
        h[0] = Holding(Assets.USD, usd);
        h[1] = Holding(uint256(asset) % 2 == 0 ? Assets.ETH : asset, eth);
        _forge19(h, sent, received, _now());
        _payout(1_000e6);
        assertEq(usdc().balanceOf(OWNER), 1_000e6, "paid");
        assertLe(_paid(), 10_000e6 * 50 * 4 / 10_000 * 1_500 / 10_000, "within the cap (3 days and 90 s)");
    }

    // ── capital only as the hub sees it, in the views too ───────────────────────────────────────────

    /// Money straight to the hub is capital, and `preview` counts it in the mark before any charge takes
    /// it in; money at a leg (a stranger's mint at leg0) is the strategy's cash, profit above the mark.
    function test_onlyMoneyAtTheHubIsCapitalInTheViews() public {
        _fundHub(10_000e6);
        _warp(3 days);
        usdc().mint(address(hub), 50e6);
        _donate(address(leg0), Domains.ETHEREUM, 30e6, 701);
        _instant();
        assertEq(_mark(), 10_000e6, "not taken in yet");
        (bool ok,, int256 v, int256 markSynced, uint256 profit,, uint256 f,) = fee.preview(_r());
        assertTrue(ok);
        assertEq(v, 10_080e6);
        assertEq(markSynced, 10_050e6, "the hub's $50 only");
        assertEq(profit, 30e6, "leg0's $30: profit");
        assertEq(f, 4.5e6, "15 % of it");
        _crystallize();
        assertEq(_paid(), 4.5e6);
        assertEq(_mark(), 10_080e6 - 4.5e6, "the mark after the charge");
    }

    /// The preview counts unexplained USDC as the capital a sync takes in.
    function test_unexplainedUsdcIsCapitalInThePreview() public {
        _fundHub(1_000e6);
        usdc().mint(address(hub), 5e6);
        (,,, int256 markSynced,,,,) = fee.preview(_r());
        assertEq(markSynced, 1_005e6);
    }

    // ── the rates ────────────────────────────────────────────────────────────────────────────────────

    /// Only the registry's admin key sets the rate, within its compiled cap, whatever the owner signed;
    /// the module itself refuses outside a hub.
    function test_ratesOnlyByAdminWithinTheCaps() public {
        address[3] memory others = [STRANGER, KEY, OWNER];
        for (uint256 i; i < 3; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotAllowed.selector);
            fee.setFeeRate(100);
        }
        vm.prank(ADMIN);
        vm.expectRevert(HubState.BadRate.selector);
        fee.setFeeRate(5_001);
        _setRate(FeeMath.MAX_FEE_BP);
        assertEq(_pending(), 5_000, "a raise waits");
        assertEq(_rate(), 1_500);
        vm.prank(ADMIN);
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.setFeeRate(1);
    }

    /// A raise waits for the next charge, which takes the profit to it at the CURRENT rate, then switches:
    /// $10,000, raised to 30 %; +$50 two days later (the cap $100): 15 % = $7.50, the rate 30 % from
    /// there; a day later $30 more above the mark $10,042.50 (the cap $50.21): 30 % = $9.
    function test_aRaiseChargesTheOldRateToTheChargeThenTheNew() public {
        _fundHub(10_000e6);
        vm.expectEmit(address(hub));
        emit HubState.FeeRatePending(1_500, 3_000, ADMIN);
        _setRate(3_000);
        assertEq(_rate(), 1_500, "nothing applied yet");
        _warp(2 days - 90);
        _value(50);
        vm.expectEmit(address(hub));
        emit HubState.FeeRateSet(1_500, 3_000, address(hub));
        _crystallize();
        assertEq(_paid(), 7_500_000, "15 % on what was earned before the switch");
        assertEq(_rate(), 3_000);
        assertEq(_pending(), 0);
        assertEq(_mark(), 10_042_500_000);
        _warp(1 days - 90);
        _value(80); // $9,992.50 + $80: $30 above the mark
        _crystallize();
        assertEq(_paid(), 7_500_000 + 9_000_000, "30 % only on what came after");
    }

    /// A capped charge leaves earlier profit above the mark: the raise waits until a charge counts it all.
    /// $10,000, raised to 50 %, +$200 a day later: capped at $50, 15 % = $7.50, still waiting; 7 days later
    /// the $150 left at 15 % = $22.50, then 50 %.
    function test_aRaiseWaitsWhileACapLeavesEarlierProfit() public {
        _fundHub(10_000e6);
        _setRate(5_000);
        _warp(1 days - 90);
        _value(200);
        _crystallize();
        assertEq(_paid(), 7_500_000);
        assertEq(_rate(), 1_500, "capped: profit earned before the raise is left");
        assertEq(_pending(), 5_000);
        _warp(7 days - 90);
        _value(200);
        _crystallize();
        assertEq(_paid(), 30e6, "15 % of the whole $200");
        assertEq(_rate(), 5_000);
        assertEq(_pending(), 0);
    }

    /// A later raise replaces the one waiting, a cut applies at once and clears it, the current rate
    /// again clears it.
    function test_raisesAndCutsInSequence() public {
        _fundHub(10_000e6);
        _setRate(3_000);
        _setRate(2_000);
        assertEq(_pending(), 2_000, "replaced");
        vm.expectEmit(address(hub));
        emit HubState.FeeRateSet(1_500, 1_000, ADMIN);
        _setRate(1_000);
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_000), uint16(0)));
        _setRate(4_000);
        _setRate(1_000);
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_000), uint16(0)));
        _setRate(2_500);
        _warp(2 days - 90);
        _value(50);
        _crystallize();
        assertEq(_paid(), 5e6, "10 % to the switch");
        assertEq(_rate(), 2_500);
    }

    /// At a rate of 0 the switch still takes the profit to it at 0: the mark moves to the value, so the
    /// new rate never reaches it.
    function test_aRaiseFromZeroMovesTheMarkAtTheSwitch() public {
        _setRate(0);
        _fundHub(10_000e6);
        _setRate(2_000);
        _warp(2 days - 90);
        _value(50);
        vm.expectEmit(address(hub));
        emit HubState.FeeCharged(10_050e6, 10_000e6, 50e6, 0, 10_050e6, 0, uint64(snapAt), _seqs());
        _crystallize();
        assertEq(_paid(), 0);
        assertEq(_mark(), 10_050e6, "the profit to here taken at 0 %");
        assertEq(_rate(), 2_000);
        _warp(1 days - 90);
        _value(80);
        _crystallize();
        assertEq(_paid(), 6e6);
    }

    /// No fee address: the charge defers, the raise waits; the address back, the next charge takes it at
    /// the old rate and switches.
    function test_aRaiseWaitsThroughADeferral() public {
        _fundHub(10_000e6);
        _setRate(3_000);
        _warp(2 days - 90);
        _value(50);
        reg.setFeeAddress(address(0));
        _crystallize();
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_500), uint16(3_000)));
        reg.setFeeAddress(FEES);
        _value(50);
        _crystallize();
        assertEq(_paid(), 7_500_000);
        assertEq(_rate(), 3_000);
    }

    /// A raise applies only on a valuation after its due, never on a snapshot taken before the request.
    function test_aRaiseNeedsAValuationAfterTheRequest() public {
        _fundHub(10_000e6);
        _warp(2 days);
        _value(0);
        _warp(60);
        _setRate(3_000);
        _warp(30);
        _crystallize();
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(1_500), uint16(3_000)), "not switched");
        assertEq(_paid(), 0);
        _warp(1 days);
        _value(30);
        _crystallize();
        assertEq(_paid(), 4_500_000, "15 % on the $30 earned before the raise");
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(3_000), uint16(0)));
    }

    /// A capped charge at 0 % never holds a raise for good: each charge counts its capped profit at 0 %
    /// (the mark rises, the time of the last fee moves) until the profit before the switch is all
    /// counted.
    function test_zeroRateCappedChargesAdvanceTheMark() public {
        _setRate(0);
        _fundHub(10_000e6);
        _setRate(2_000);
        _warp(7 days - 90);
        _value(1_000);
        vm.expectEmit(address(hub));
        emit HubState.FeeCharged(11_000e6, 10_000e6, 350e6, 0, 10_350e6, 0, uint64(snapAt), _seqs());
        _crystallize();
        assertEq(_mark(), 10_350e6);
        assertEq(_lastFeeAt(), _now());
        assertEq(_rate(), 0, "capped: the raise waits");
        _warp(7 days - 90);
        _value(1_000);
        _crystallize();
        assertEq(_mark(), 10_712_250_000);
        _warp(7 days - 90);
        _value(1_000);
        _crystallize();
        assertEq(_mark(), 11_000e6, "all the profit before the switch counted at 0 %");
        assertEq(abi.encode(_rate(), _pending()), abi.encode(uint16(2_000), uint16(0)));
        assertEq(_paid(), 0);
        _warp(7 days - 90);
        _value(1_050);
        _crystallize();
        assertEq(_paid(), 10e6, "20 % only on what came after");
    }

    /// While unwinding a raise is refused (the unwind keeps its rate); a cut applies.
    function test_whileUnwindingARaiseIsRefusedACutApplies() public {
        _fundHub(1_000e6);
        _warp(1 days);
        _stopHub();
        vm.prank(ADMIN);
        vm.expectRevert(HubState.BadRate.selector);
        fee.setFeeRate(1_501);
        _setRate(1_000);
        assertEq(_rate(), 1_000);
        assertEq(_pending(), 0);
    }

    // ── the profile ──────────────────────────────────────────────────────────────────────────────────

    /// The hub's profile call answers the hub's own creation only: never through the hub, whoever calls,
    /// and never on the module.
    function test_theProfileCallsAnswerTheHubOnly() public {
        bytes memory p = abi.encode(profile(ETH_MAX_AGE));
        address[4] memory callers = [STRANGER, OWNER, KEY, address(hub)];
        for (uint256 i; i < 4; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(MemberState.Unsupported.selector);
            fee.initProfile(p);
        }
        vm.expectRevert(MemberState.NotAllowed.selector);
        feeModule.initProfile(p);
        assertEq(_feeWord(4), PROFILE);
    }

    /// The price pins stored at creation: the profile's one pin, on the hub's chain.
    function test_thePriceSourcesAreTheProfilesPins() public view {
        // the dynamic array's length in the namespace's word 5, its first pin at keccak(slot) (3 words)
        bytes32 slot = bytes32(uint256(0xcb360f0f081006e5bf7530a54c9b45ee76442efc620728072ddee89ff58d0200) + 5);
        assertEq(uint256(vm.load(address(hub), slot)), 1);
        uint256 first = uint256(keccak256(abi.encode(slot)));
        assertEq(vm.load(address(hub), bytes32(first)), Assets.ETH);
        uint256 w1 = uint256(vm.load(address(hub), bytes32(first + 1)));
        assertEq(uint8(w1), PriceSource.KIND_FEED);
        assertEq(address(uint160(w1 >> 8)), address(ethUsd));
    }
}
