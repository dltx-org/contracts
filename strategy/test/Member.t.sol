// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {decodedReport} from "./fixtures/ReportDecoding.sol";
import {Domains} from "./Helpers.sol";
import {ContractsWorld} from "./fixtures/ContractsWorld.sol";
import {TestHub, TestLeg, TestTypedLeg} from "./fixtures/TestLeg.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "./mocks/Mocks.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {Registry} from "../src/registry/Registry.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {LegReport, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Assets, MemberInit, MemberTypes, PricePin, Profile, StopBy, StrategyConfig} from "../src/Types.sol";

/*
 * The member frame, on test members: a hub on Ethereum, legs on Arbitrum and HyperEVM, and a leg on the
 * hub's chain, each created by the builder behind the kernel. Initialisation, readiness, runs and stops,
 * the execution gate, money between members counted per pair, mints, reports, the hatch and the telling
 * of the hub.
 */
contract MemberTest is ContractsWorld {
    TestHub internal hubImpl;
    TestLeg internal impl0;
    TestLeg internal impl3;
    TestLeg internal impl19;

    TestHub internal hub; // on 0: links leg (3), leg19 (19), leg0 (0)
    TestLeg internal leg; // on 3: links hub, leg19, leg0
    TestLeg internal leg19; // on 19: links hub, leg, leg0
    TestLeg internal leg0; // on 0: links hub, leg, leg19

    StrategyConfig internal config;

    function setUp() public override {
        super.setUp();
        on(Domains.ETHEREUM);
        hubImpl = new TestHub(USDC_ETHEREUM);
        impl0 = new TestLeg(USDC_ETHEREUM, 9);
        on(Domains.ARBITRUM);
        impl3 = new TestLeg(USDC_ARBITRUM, 9);
        on(Domains.HYPEREVM);
        impl19 = new TestLeg(USDC_HYPEREVM, 9);
        on(Domains.ETHEREUM);
        Part[] memory parts = _parts(address(impl0));
        config = _list(parts, _profile(), "strategy", RELEASE);
        address[] memory m = _create(parts, config);
        (hub, leg, leg19, leg0) = (TestHub(m[0]), TestLeg(m[1]), TestLeg(m[2]), TestLeg(m[3]));
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The kind: the hub, then legs on Arbitrum, HyperEVM and Ethereum (`legOnEthereum` its logic).
    function _parts(address legOnEthereum) internal view returns (Part[] memory p) {
        p = new Part[](4);
        p[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), "");
        p[1] = part(9, Domains.ARBITRUM, address(impl3), "");
        p[2] = part(9, Domains.HYPEREVM, address(impl19), "");
        p[3] = part(9, Domains.ETHEREUM, legOnEthereum, "");
    }

    /// A profile the test members never read.
    function _profile() internal pure returns (Profile memory p) {
        p.underlying = bytes32("ETH");
        p.pins[0] = PricePin(keccak256("dltx.asset.ETH"), 1, address(0xFEED), address(0), 1 hours);
    }

    function _ready() internal {
        relayAll();
    }

    /// Delivers item `i` unfinalized, expecting the handler's refusal `err`.
    function _expectUnfinalizedRefused(uint256 i, bytes4 err) internal {
        uint32 back = domain;
        MockTransmitter.Item memory it = MockTransmitter(TRANSMITTER).item(i);
        on(it.destinationDomain);
        vm.expectRevert(err);
        MockTransmitter(TRANSMITTER).relayUnfinalized(i);
        on(back);
    }

    /// The owner's signed Run(epoch, group), relayed to `leg` (link 0 of the hub) alone.
    function _deliverRun(uint64 epoch, uint64 group) internal {
        _runAtLink(address(hub), 0, epoch, group);
    }

    function _deliverStop(uint64 epoch, uint8 by) internal {
        on(Domains.ETHEREUM);
        hub.stopLeg(0, epoch, by);
        relayAt(MockTransmitter(TRANSMITTER).itemCount() - 1);
    }

    function _control(TestLeg m)
        internal
        view
        returns (uint64 epoch, uint64 group, bool runActive, bool revoked, bool unwinding, uint64 startedAt)
    {
        (epoch, group, runActive, revoked, unwinding, startedAt,) = m.control();
    }

    function _epoch(TestLeg m) internal view returns (uint64 e) {
        (e,,,,,) = _control(m);
    }

    function _group(TestLeg m) internal view returns (uint64 g) {
        (, g,,,,) = _control(m);
    }

    function _revoked(TestLeg m) internal view returns (bool r) {
        (,,, r,,) = _control(m);
    }

    function _unwinding(TestLeg m) internal view returns (bool u) {
        (,,,, u,) = _control(m);
    }

    function _sentTo(TestLeg m, uint256 k) internal view returns (uint256) {
        (uint256[4] memory s,,) = m.counters();
        return s[k];
    }

    function _receivedFrom(TestLeg m, uint256 k) internal view returns (uint256) {
        (, uint256[4] memory r,) = m.counters();
        return r[k];
    }

    function _feesFrom(TestLeg m, uint256 k) internal view returns (uint256) {
        (,, uint256[4] memory f) = m.counters();
        return f[k];
    }

    function _lastSent() internal view returns (MockTransmitter.Sent memory) {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        return t.sent(t.sentCount() - 1);
    }

    function _b(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// A CCTP V2 burn message: a 148-byte header, then BurnMessageV2.
    function _mintMessage(
        uint32 source,
        uint32 dest,
        uint256 nonce,
        address recipient,
        address caller,
        address mintRecipient,
        uint256 amount,
        address sender,
        uint256 fee
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1), source, dest, bytes32(nonce), _b(MESSENGER), _b(recipient), _b(caller), uint32(1000), uint32(1000)
            ),
            abi.encodePacked(
                uint32(1), _b(USDC_ARBITRUM), _b(mintRecipient), amount, _b(sender), fee, fee, uint256(0)
            )
        );
    }

    // ── initialisation ───────────────────────────────────────────────────────────────────────────────

    /// A logic never initialises itself: its own storage has no kernel owner, so `kernelInit` refuses
    /// there; through the kernel the hook is the kernel's own, refused from outside.
    function test_implementationCannotBeInitialised() public {
        MemberInit memory mi;
        vm.expectRevert(MemberState.NotAllowed.selector);
        impl3.kernelInit(abi.encode(mi));
        vm.expectRevert(MemberState.NotAllowed.selector);
        hubImpl.kernelInit(abi.encode(mi));
        on(Domains.ARBITRUM);
        vm.expectRevert(Kernel.Reserved.selector);
        leg.kernelInit(abi.encode(mi));
        vm.expectRevert(Kernel.AlreadyInitialised.selector);
        Kernel(payable(address(leg))).initialize(OWNER, address(reg), bytes32(0), bytes32(0), "");
    }

    /// The builder makes every member behind the kernel: the kernel holds the owner, the registry and the
    /// release; the member its links, in the kind's order, a leg's hub first.
    function test_init_through_builder() public {
        Kernel k = Kernel(payable(address(leg)));
        assertEq(k.owner(), OWNER);
        assertEq(k.registry(), address(reg));
        assertEq(k.number(), RELEASE);
        assertEq(k.logic(), address(impl3));
        (address o, address r, uint32 v, uint8 t, address[] memory links, uint32[] memory domains) = leg.memberInfo();
        assertEq(o, OWNER);
        assertEq(r, address(reg));
        assertEq(v, RELEASE);
        assertEq(t, 9);
        assertEq(links.length, 3);
        assertEq(links[0], address(hub));
        assertEq(links[1], address(leg19));
        assertEq(links[2], address(leg0));
        assertEq(domains[0], Domains.ETHEREUM);
        assertEq(domains[1], Domains.HYPEREVM);
        assertEq(domains[2], Domains.ETHEREUM);
        (,,, uint8 ht, address[] memory hubLinks,) = hub.memberInfo();
        assertEq(ht, MemberTypes.HUB);
        assertEq(hubLinks.length, 3);
        assertEq(hubLinks[0], address(leg));
        assertEq(hubLinks[1], address(leg19));
        assertEq(hubLinks[2], address(leg0));
        assertEq(Kernel(payable(address(hub))).owner(), OWNER);
    }

    /// A release whose logic is another member type than the kind's member at that place: the creation
    /// reverts.
    function test_init_refuses_wrong_member_type() public {
        on(Domains.ETHEREUM);
        TestTypedLeg hyper = new TestTypedLeg(USDC_ETHEREUM, MemberTypes.HYPERCORE);
        Part[] memory parts = new Part[](2);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), "");
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(hyper), "");
        StrategyConfig memory c = _list(parts, _profile(), "wrong type", RELEASE);
        vm.expectRevert(MemberState.WrongMember.selector);
        this.createHome(c);
        // the right type at that place is accepted
        TestTypedLeg aave = new TestTypedLeg(USDC_ETHEREUM, MemberTypes.AAVE_V3_ETHEREUM);
        parts[1] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(aave), "");
        this.createHome(_list(parts, _profile(), "right type", RELEASE));
    }

    /// A logic built on another chain, listed for a member of this chain: the creation reverts.
    function test_init_refuses_wrong_chain() public {
        on(Domains.ARBITRUM);
        TestLeg built = new TestLeg(USDC_ETHEREUM, 9);
        on(Domains.ETHEREUM);
        assertEq(built.CHAIN_ID(), 42161);
        StrategyConfig memory c = _list(_parts(address(built)), _profile(), "wrong chain", RELEASE);
        vm.expectRevert(MemberState.WrongChain.selector);
        this.createHome(c);
    }

    function createHome(StrategyConfig memory c) external returns (address) {
        return _createHome(c);
    }

    /// The owner is the kernel's: its call passes, any other is refused, and a leg follows the same owner.
    function test_owner_read_from_kernel() public {
        vm.expectRevert(MemberState.NotOwner.selector);
        hub.ownerOnly();
        vm.prank(OWNER);
        assertTrue(hub.ownerOnly());
        on(Domains.ARBITRUM);
        vm.prank(address(builder));
        vm.expectRevert(MemberState.NotOwner.selector);
        leg.ownerOnly();
        vm.prank(OWNER);
        assertTrue(leg.ownerOnly());
    }

    /// After the owner moves a member to a successor registry, its execution key is the new registry's.
    function test_registry_followed_after_migration() public {
        on(Domains.ETHEREUM);
        Registry next = new Registry(ADMIN);
        vm.prank(ADMIN);
        next.setExecutionKey(5, STRANGER);
        _list(registryOf[Domains.ETHEREUM], 4, bytes32(0), abi.encode(address(next), address(next).codehash));
        _runAtLink(address(hub), 2, 2, 5);
        vm.prank(GROUP_KEY(5));
        leg0.work();
        vm.prank(OWNER);
        Kernel(payable(address(leg0))).migrate(address(next));
        assertEq(Kernel(payable(address(leg0))).registry(), address(next));
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.NotExecution.selector);
        leg0.work();
        vm.prank(STRANGER);
        leg0.work();
        (, address r,,,,) = leg0.memberInfo();
        assertEq(r, address(next));
    }

    /// A group is any `uint64`: the owner's run carries it whole, and that group's key is the one that acts.
    function test_group_u64() public {
        uint64 g = type(uint64).max;
        reg.setKey(g, STRANGER);
        _deliverRun(1, g);
        assertEq(_group(leg), g);
        on(Domains.ARBITRUM);
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.NotExecution.selector);
        leg.work();
        vm.prank(STRANGER);
        leg.work();
    }

    /// An unknown selector is refused.
    function test_theFallbackRefusesUnknownSelectors() public {
        (bool ok, bytes memory ret) = address(leg).call(abi.encodeWithSignature("nothing()"));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.Unsupported.selector);
    }

    // ── readiness ────────────────────────────────────────────────────────────────────────────────────

    function test_legsAnnounceReadyTheHubNever() public {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        // leg 3 and leg 19 to their three links; leg 0 to its two links on other chains
        assertEq(t.sentCount(), 8);
        for (uint256 i; i < t.sentCount(); ++i) {
            MockTransmitter.Sent memory s = t.sent(i);
            assertTrue(s.sender != address(hub), "the hub sends no READY");
            assertEq(s.minFinalityThreshold, 2000);
            (bytes32 tag,) = abi.decode(s.body, (bytes32, uint32));
            assertEq(tag, StrategyMessages.READY);
        }
        assertTrue(leg.ready(0), "a leg's hub at once");
        assertFalse(leg.ready(1));
        assertFalse(hub.ready(0));
        assertTrue(hub.ready(2), "a member on this chain: its code is there");
        assertTrue(leg0.ready(0));
        assertFalse(leg0.ready(1));
        assertFalse(leg.ready(3), "no link 3");
        _ready();
        assertTrue(hub.ready(0));
        assertTrue(hub.ready(1));
        assertTrue(leg.ready(1));
        assertTrue(leg.ready(2));
        assertTrue(leg19.ready(1));
        assertTrue(leg0.ready(1));
        assertTrue(leg0.ready(2));
        // resend: a leg to a link on another chain, never the hub
        on(Domains.ARBITRUM);
        leg.announceReady(1);
        assertEq(_lastSent().recipient, _b(address(leg19)));
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg0.announceReady(0); // on this chain
        on(Domains.ETHEREUM);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hub.announceReady(0);
    }

    function test_aReadyCircleRefusedIsPendingThenResent() public {
        StrategyConfig memory c = _list(_parts(address(impl0)), _profile(), "late", RELEASE);
        on(Domains.ARBITRUM);
        blockCircle(true);
        vm.expectEmit();
        emit MemberState.ReadyPending(0);
        TestLeg late = TestLeg(builder.createRemote(OWNER, c, 1));
        vm.expectRevert("Pausable: paused");
        late.announceReady(0);
        blockCircle(false);
        vm.expectEmit(address(late));
        emit MemberState.ReadySent(0);
        late.announceReady(0);
    }

    function test_readyAndReportsOnlyFinalized() public {
        // item 0: leg 3's READY to the hub
        assertEq(MockTransmitter(TRANSMITTER).item(0).destinationDomain, Domains.ETHEREUM);
        _expectUnfinalizedRefused(0, StrategyMessages.BadMessage.selector);
        vm.expectEmit(address(hub));
        emit MemberState.LinkReady(0);
        MockTransmitter(TRANSMITTER).relay(0); // the world is on the hub's chain
        assertTrue(hub.ready(0));
        // a report early: refused
        on(Domains.ARBITRUM);
        leg.report();
        uint256 i = MockTransmitter(TRANSMITTER).itemCount() - 1;
        _expectUnfinalizedRefused(i, StrategyMessages.BadMessage.selector);
        relayAt(i);
        assertEq(hub.lastReportFrom(), 0);
        assertGt(hub.lastReport().length, 0);
    }

    function test_aMessageFromANonLinkOrWrongDomainIsRefused() public {
        bytes memory ready = StrategyMessages.ready(1);
        // a sender not among the links
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(STRANGER), 2000, ready);
        // a link from another domain than its own
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.HYPEREVM, _b(address(leg)), 2000, ready);
        // a link on this chain never speaks by message
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ETHEREUM, _b(address(leg0)), 2000, ready);
        // a caller not the transmitter
        vm.prank(STRANGER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(address(leg)), 2000, ready);
        // a sender word with high bits
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(address(leg)) | bytes32(uint256(1) << 200), 2000, ready);
        // an unknown tag, a body too short
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(address(leg)), 2000, abi.encode(keccak256("x"), uint32(1)));
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(address(leg)), 2000, abi.encode(StrategyMessages.READY));
        // the right one
        vm.prank(TRANSMITTER);
        hub.handleReceiveFinalizedMessage(Domains.ARBITRUM, _b(address(leg)), 2000, ready);
        assertTrue(hub.ready(0));
    }

    // ── runs and stops ───────────────────────────────────────────────────────────────────────────────

    /// The owner's run moves a leg forward by any step, its group with it.
    function test_runRecordedOnlyForward() public {
        _deliverRun(1, 5);
        _deliverRun(3, 3); // any run above the one recorded
        assertEq(_epoch(leg), 3);
        assertEq(_group(leg), 3);
        assertFalse(_revoked(leg));
        assertFalse(_unwinding(leg));
    }

    /// No Circle message carries a run: a body tagged as the hub's old run message is refused, even from
    /// the hub, and records nothing.
    function test_noMessageCarriesARun() public {
        on(Domains.ARBITRUM);
        bytes memory body = abi.encode(keccak256("dltx.strategy.run"), uint32(1), uint64(1), uint64(5));
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.handleReceiveFinalizedMessage(Domains.ETHEREUM, _b(address(hub)), 2000, body);
        assertEq(_epoch(leg), 0);
    }

    function test_aStopFromTheHubAtAnyFinality() public {
        _deliverRun(1, 5);
        (,,,,,, uint64 q0) = leg.control();
        assertEq(q0, 0, "no stop counted");
        // fast: delivered unfinalized
        vm.warp(1_000_000);
        on(Domains.ETHEREUM);
        hub.stopLeg(0, 1, StopBy.OWNER);
        uint256 i = MockTransmitter(TRANSMITTER).itemCount() - 1;
        assertEq(MockTransmitter(TRANSMITTER).sent(MockTransmitter(TRANSMITTER).sentCount() - 1).minFinalityThreshold, 1000);
        on(Domains.ARBITRUM);
        vm.expectEmit(address(leg));
        emit MemberState.Stopped(1, StopBy.OWNER);
        MockTransmitter(TRANSMITTER).relay(i); // fast: delivered unfinalized
        (uint64 e,,, bool revoked, bool unwinding, uint64 begunAt) = _control(leg);
        assertEq(e, 1);
        assertTrue(revoked);
        assertTrue(unwinding);
        assertEq(begunAt, 1_000_000);
        assertEq(leg.stopBy(), StopBy.OWNER);
        (,,,,,, uint64 q) = leg.control();
        assertEq(q, 1, "one stop counted");
        // a later run's stop never moves the epoch: it changes nothing
        vm.warp(2_000_000);
        _deliverStop(3, StopBy.MEMBER);
        (e,,,,, begunAt) = _control(leg);
        assertEq(e, 1);
        assertEq(begunAt, 1_000_000, "begun once");
        assertEq(leg.stopBy(), StopBy.OWNER, "the unwind's first stop");
        (,,,,,, q) = leg.control();
        assertEq(q, 1);
        // the same stop again changes nothing: no event, the queue left alone
        vm.recordLogs();
        _deliverStop(1, StopBy.MEMBER);
        assertEq(vm.getRecordedLogs().length, 0);
        (,,,,,, q) = leg.control();
        assertEq(q, 1, "a repeated stop counts nothing");
        // a stop from a sister leg at a leg
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.handleReceiveUnfinalizedMessage(Domains.HYPEREVM, _b(address(leg19)), 1000, StrategyMessages.stop(1, 3, 1));
    }

    function test_aSameChainLegFollowsItsHubOnly() public {
        _runAtLink(address(hub), 2, 2, 4);
        on(Domains.ETHEREUM);
        assertEq(_epoch(leg0), 2);
        assertEq(_group(leg0), 4);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg0.stopFromHub(1);
        // a remote leg takes no stop by call, even from its hub's address
        vm.prank(address(hub));
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg.stopFromHub(1);
        // the hub's stop, then the owner's Allow at the leg itself: revoked lifted, the unwind left to
        // clear itself (the hub lifts no leg's stop)
        hub.stopLeg(2, 1, StopBy.OWNER);
        assertTrue(_revoked(leg0));
        assertTrue(_unwinding(leg0));
        (,,,,,, uint64 stops) = leg0.control();
        vm.expectEmit(address(leg0));
        emit MemberState.ExecutionAllowed(2);
        vm.prank(OWNER);
        LegOwner(address(leg0)).allow(2, stops);
        assertFalse(_revoked(leg0));
        assertTrue(_unwinding(leg0));
    }

    // ── the execution gate ───────────────────────────────────────────────────────────────────────────

    function test_executionNeedsARecordedRunAndItsGroupKey() public {
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.NoRun.selector);
        leg.work();
        _deliverRun(1, 5);
        vm.prank(GROUP_KEY(4));
        vm.expectRevert(MemberState.NotExecution.selector);
        leg.work();
        vm.prank(GROUP_KEY(5));
        leg.work();
        assertEq(leg.opCount(), 1, "counted");
        // the registry's key moves: the group's new key acts
        reg.setKey(5, STRANGER);
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.NotExecution.selector);
        leg.work();
        vm.prank(STRANGER);
        leg.work();
        // stopped: no key acts
        _deliverStop(1, StopBy.OWNER);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.Unwinding.selector);
        leg.work();
    }

    function test_theHubAlsoNeedsAnActiveRun() public {
        // the hub's own run, recorded by the hub itself in its own module; here set directly
        on(Domains.ETHEREUM);
        vm.prank(GROUP_KEY(0));
        vm.expectRevert(MemberState.NoRun.selector);
        hub.work();
        vm.store(address(hub), _controlSlot(), bytes32(uint256(1))); // runEpoch 1, group 0
        vm.prank(GROUP_KEY(0));
        vm.expectRevert(MemberState.NoRun.selector);
        hub.work(); // not active
        hub.setRunActive(true);
        vm.prank(GROUP_KEY(0));
        hub.work();
    }

    function _controlSlot() internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256("dltx.strategy.control")) - 1)) & ~bytes32(uint256(0xff));
    }

    // ── money between members ────────────────────────────────────────────────────────────────────────

    function test_sendCountsPerPairAndChargesTheFeeBudget() public {
        _deliverRun(1, 5);
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(address(leg), 2_000e6);
        MockTokenMessenger m = MockTokenMessenger(MESSENGER);
        // not ready yet: leg 19's READY not arrived
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.NotReady.selector);
        leg.send(1, 10e6, false, 0);
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.ZeroAmount.selector);
        leg.send(0, 0, false, 0);
        _ready();
        on(Domains.ARBITRUM);
        // fast to the hub: fee within 5 bp of the amount
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.FeeAboveCap.selector);
        leg.send(0, 1_000e6, true, 0.51e6);
        vm.prank(GROUP_KEY(5));
        uint256 paid = leg.send(0, 1_000e6, true, 0.5e6);
        assertEq(paid, 0.5e6);
        MockTokenMessenger.Burn memory b = m.burn(m.burnCount() - 1);
        assertEq(b.amount, 1_000e6);
        assertEq(b.destinationDomain, Domains.ETHEREUM);
        assertEq(b.mintRecipient, _b(address(hub)));
        assertEq(b.destinationCaller, _b(address(hub)), "only the hub completes the mint");
        assertEq(b.maxFee, 0.5e6);
        assertEq(b.minFinalityThreshold, 1000);
        assertEq(_sentTo(leg, 0), 1_000e6);
        // standard to leg 19: Circle's minimum only, whatever maxFee says
        vm.prank(GROUP_KEY(5));
        leg.send(1, 100e6, false, 0.05e6);
        b = m.burn(m.burnCount() - 1);
        assertEq(b.maxFee, 0);
        assertEq(b.minFinalityThreshold, 2000);
        assertEq(b.mintRecipient, _b(address(leg19)));
        assertEq(b.destinationCaller, _b(address(leg19)));
        assertEq(_sentTo(leg, 1), 100e6);
        // Circle's minimum: raised to it, refused above 10 bp
        m.setMinFeeBp(1);
        vm.prank(GROUP_KEY(5));
        leg.send(1, 100e6, true, 0.001e6);
        assertEq(m.burn(m.burnCount() - 1).maxFee, 0.01e6, "a fast fee below the minimum is raised to it");
        m.setMinFeeBp(11);
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.FeeAboveCap.selector);
        leg.send(1, 100e6, false, 0);
        m.setMinFeeBp(0);
        // the budget, 50 bp a day of the value before: 0.51 paid of 800's 4.00, then 0.35 more
        vm.prank(GROUP_KEY(5));
        leg.send(0, 700e6, true, 0.35e6);
        // 100 left: 0.50 of budget, 0.865 with the next fee
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        leg.send(0, 10e6, true, 0.005e6);
        // a standard send pays no fee: the budget does not hold it
        vm.prank(GROUP_KEY(5));
        leg.send(0, 10e6, false, 0);
        assertEq(_sentTo(leg, 0), 1_710e6);
    }

    function test_theFeeBudgetCoversAny24Hours() public {
        _deliverRun(1, 5);
        _ready();
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(address(leg), 10_000e6);
        vm.warp(10 days + 23 hours);
        // late on day 10: 4.95 paid against 50 bp of 10,000 = 50
        vm.prank(GROUP_KEY(5));
        leg.send(0, 9_900e6, true, 4.95e6);
        // early on day 11, 100 left: 50 bp = 0.50, and yesterday's 4.95 still counts
        vm.warp(11 days + 1 hours);
        vm.prank(GROUP_KEY(5));
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        leg.send(0, 10e6, true, 0.005e6);
        // day 12 without a fee: on day 13 the budget is whole again
        vm.warp(13 days);
        vm.prank(GROUP_KEY(5));
        leg.send(0, 10e6, true, 0.005e6);
        assertEq(_sentTo(leg, 0), 9_910e6);
    }

    function test_aSameChainMoveCountedOnBothSides() public {
        on(Domains.ETHEREUM);
        _runAtLink(address(hub), 2, 2, 5);
        MockERC20(USDC_ETHEREUM).mint(address(leg0), 300e6);
        vm.prank(GROUP_KEY(5));
        leg0.send(0, 120e6, false, 0);
        assertEq(_sentTo(leg0, 0), 120e6);
        assertEq(_receivedFrom(hub, 2), 120e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hub)), 120e6);
        assertEq(MockERC20(USDC_ETHEREUM).allowance(address(leg0), address(hub)), 0, "no allowance left");
        // receiveLocal from anyone but a link on this chain
        vm.prank(STRANGER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.receiveLocal(1);
        vm.prank(address(leg));
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        hub.receiveLocal(1);
    }

    function test_sendToHubNeverReverts() public {
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(address(leg), 3_000_000e6);
        blockCircle(true);
        leg.sendToHub(10e6);
        assertEq(_sentTo(leg, 0), 0, "Circle refused: nothing counted");
        blockCircle(false);
        MockTokenMessenger(MESSENGER).setMinFeeBp(11);
        leg.sendToHub(10e6);
        assertEq(_sentTo(leg, 0), 0, "above the fee cap: waits");
        MockTokenMessenger(MESSENGER).setMinFeeBp(0);
        leg.sendToHub(2_000_000e6);
        assertEq(_sentTo(leg, 0), 1_000_000e6, "in parts under Circle's limit");
        MockTokenMessenger.Burn memory b = MockTokenMessenger(MESSENGER).burn(0);
        assertEq(b.destinationCaller, _b(address(hub)));
        assertEq(b.minFinalityThreshold, 2000);
        leg.sendToHub(0);
        // on the hub's chain: a counted transfer
        on(Domains.ETHEREUM);
        MockERC20(USDC_ETHEREUM).mint(address(leg0), 50e6);
        leg0.sendToHub(50e6);
        assertEq(_sentTo(leg0, 0), 50e6);
        assertEq(_receivedFrom(hub, 2), 50e6);
        // the self-call is the member's own only
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg0.localToHub(1);
    }

    function test_receiveMintChecksWhatCircleDoesNot() public {
        on(Domains.ARBITRUM);
        address me = address(leg);
        // too short
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(new bytes(375), "");
        // wrong destination
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(_mintMessage(19, 0, 1, MESSENGER, me, me, 100e6, address(leg19), 0), "");
        // a general message to another recipient than the messenger
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(_mintMessage(19, 3, 1, me, me, me, 100e6, address(leg19), 0), "");
        // another destination caller
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(_mintMessage(19, 3, 1, MESSENGER, STRANGER, me, 100e6, address(leg19), 0), "");
        // another mint recipient
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(_mintMessage(19, 3, 1, MESSENGER, me, STRANGER, 100e6, address(leg19), 0), "");
        // a fee above the amount
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(_mintMessage(19, 3, 1, MESSENGER, me, me, 100e6, address(leg19), 101e6), "");
        // short: Circle said yes but minted nothing
        bytes memory good = _mintMessage(19, 3, 1, MESSENGER, me, me, 100e6, address(leg19), 0.1e6);
        vm.mockCall(TRANSMITTER, abi.encodeWithSelector(MockTransmitter.receiveMessage.selector), abi.encode(true));
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(good, "");
        vm.mockCall(TRANSMITTER, abi.encodeWithSelector(MockTransmitter.receiveMessage.selector), abi.encode(false));
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.receiveMint(good, "");
        vm.clearMockedCalls();
        // a member's burn: counted per link, gross, the fee apart
        vm.expectEmit(address(leg));
        emit MemberState.ReceivedFromLink(1, 100e6, 0.1e6);
        leg.receiveMint(good, "");
        assertEq(_receivedFrom(leg, 1), 100e6);
        assertEq(_feesFrom(leg, 1), 0.1e6);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(me), 99.9e6);
        // relayed once only
        vm.expectRevert("Nonce already used");
        leg.receiveMint(good, "");
        // a burn from a member's address on another domain than its own, and a stranger's: not a member's
        // move here, the leg's cash, nothing counted and nothing sent on
        uint256 burns = MockTokenMessenger(MESSENGER).burnCount();
        leg.receiveMint(_mintMessage(0, 3, 2, MESSENGER, me, me, 40e6, address(leg19), 0), "");
        vm.expectEmit(address(leg));
        emit MemberState.ReceivedFromOutside(STRANGER, 19, 10e6);
        leg.receiveMint(_mintMessage(19, 3, 3, MESSENGER, me, me, 10e6, STRANGER, 0), "");
        assertEq(_receivedFrom(leg, 1), 100e6);
        assertEq(MockTokenMessenger(MESSENGER).burnCount(), burns, "nothing sent on");
        assertEq(_sentTo(leg, 0), 0);
        assertEq(MockERC20(USDC_ARBITRUM).balanceOf(me), 149.9e6, "the leg's cash");
    }

    // ── reports ──────────────────────────────────────────────────────────────────────────────────────

    function test_aLegReportCarriesItsStatus() public {
        _deliverRun(1, 5);
        _ready();
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(address(leg), 500e6);
        vm.prank(GROUP_KEY(5));
        leg.send(1, 200e6, false, 0);
        leg.setStatus(true, true, 307e6);
        vm.warp(5_000);
        vm.roll(77);
        leg.report();
        MockTransmitter.Sent memory s = _lastSent();
        assertEq(s.recipient, _b(address(hub)));
        assertEq(s.minFinalityThreshold, 2000);
        relayAll();
        assertEq(hub.lastReportFrom(), 0);
        (bytes32 tag, uint32 version) = abi.decode(hub.lastReport(), (bytes32, uint32));
        assertEq(tag, StrategyMessages.REPORT);
        assertEq(version, 1);
        LegReport memory r = this.decode(hub.lastReport());
        assertEq(r.seq, 1);
        assertEq(r.observedAt, 5_000);
        assertEq(r.observationBlock, 77);
        assertEq(r.holdings.length, 1);
        assertEq(r.holdings[0].asset, Assets.USD);
        assertEq(r.holdings[0].quantity, 300e18);
        assertEq(r.sentTo[1], 200e6);
        assertEq(r.receivedFrom[0], 0);
        assertEq(r.status.runEpoch, 1);
        assertFalse(r.status.revoked);
        assertFalse(r.status.unwinding);
        assertTrue(r.status.settled);
        assertTrue(r.status.quarantined);
        assertEq(r.status.owed, 7e6, "its debt net of its own USDC");
        // the next one's sequence; on the hub's chain, directly
        on(Domains.ARBITRUM);
        leg.report();
        relayAll();
        assertEq(this.decode(hub.lastReport()).seq, 2);
        on(Domains.ETHEREUM);
        leg0.report();
        assertEq(hub.lastReportFrom(), 2);
        assertEq(this.decode(hub.lastReport()).seq, 1);
        // at a leg, a report is refused
        bytes memory body = hub.lastReport();
        vm.prank(TRANSMITTER);
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        leg.handleReceiveFinalizedMessage(Domains.HYPEREVM, _b(address(leg19)), 2000, body);
    }

    function decode(bytes calldata body) external pure returns (LegReport memory) {
        return decodedReport(body);
    }

    // ── the hatch and the telling of the hub ─────────────────────────────────────────────────────────

    function test_theHatchStopsAndTellsTheHub() public {
        on(Domains.ARBITRUM);
        vm.expectRevert(MemberState.NoRun.selector);
        leg.stopStopped();
        _deliverRun(1, 5);
        on(Domains.ARBITRUM);
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        leg.stopStopped();
        reg.setStopped(6, true); // another group's hatch: not this one's
        vm.expectRevert(MemberState.GroupNotStopped.selector);
        leg.stopStopped();
        reg.setStopped(5, true);
        vm.expectEmit(address(leg));
        emit MemberState.Stopped(1, StopBy.HATCH);
        vm.prank(STRANGER);
        leg.stopStopped();
        assertTrue(_revoked(leg));
        assertTrue(_unwinding(leg));
        assertEq(leg.stopBy(), StopBy.HATCH);
        MockTransmitter.Sent memory s = _lastSent();
        assertEq(s.recipient, _b(address(hub)));
        assertEq(s.minFinalityThreshold, 1000, "a stop goes fast");
        (uint64 e, uint8 by) = this.decodeStop(s.body);
        assertEq(e, 1);
        assertEq(by, StopBy.HATCH);
        relayAll();
        assertEq(hub.stopsHeard(), 1);
        assertEq(hub.lastStopFrom(), 0);
        assertEq(hub.lastStopEpoch(), 1);
        // again: nothing new, the hub not told twice
        uint256 before = MockTransmitter(TRANSMITTER).sentCount();
        on(Domains.ARBITRUM);
        leg.stopStopped();
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), before);
        // a leg on the hub's chain tells it directly
        on(Domains.ETHEREUM);
        _runAtLink(address(hub), 2, 2, 7); // group 6 stopped above: a run may not start there
        reg.setStopped(7, true);
        leg0.stopStopped();
        assertEq(hub.stopsHeard(), 2);
        assertEq(hub.lastStopFrom(), 2);
    }

    function decodeStop(bytes calldata body) external pure returns (uint64, uint8) {
        return StrategyMessages.decodeStop(body);
    }

    function test_aStopUpCircleRefusedIsPendingThenRetried() public {
        _deliverRun(1, 5);
        reg.setStopped(5, true);
        on(Domains.ARBITRUM);
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg.tellHub(); // nothing pending
        blockCircle(true);
        vm.expectEmit(address(leg));
        emit MemberState.HubToldPending();
        leg.stopStopped();
        assertTrue(_unwinding(leg), "the local stop commits whatever Circle does");
        assertEq(leg.tellPending(), StopBy.HATCH);
        vm.expectRevert("Pausable: paused");
        leg.tellHub();
        blockCircle(false);
        vm.expectEmit(address(leg));
        emit MemberState.HubTold();
        vm.prank(STRANGER);
        leg.tellHub();
        assertEq(leg.tellPending(), 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg.tellHub();
        relayAll();
        assertEq(hub.stopsHeard(), 1);
        on(Domains.ETHEREUM);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hub.tellHub();
    }

    /// A soft message never goes silently: too little gas for its try reverts the whole call.
    function test_aSoftTellShortOfGasReverts() public {
        _deliverRun(1, 5);
        reg.setStopped(5, true);
        on(Domains.ARBITRUM);
        (bool ok, bytes memory ret) = address(leg).call{gas: 140_000}(abi.encodeCall(MemberBase.stopStopped, ()));
        assertFalse(ok);
        assertEq(bytes4(ret), MemberState.GasTooLow.selector);
        assertFalse(_unwinding(leg));
    }

    /// Anyone may call the hatch again and again: once the run is stopped, a repeat changes nothing.
    function test_aRepeatedHatchVoidsNothingProposedAfterIt() public {
        _deliverRun(1, 5);
        reg.setStopped(5, true);
        on(Domains.ARBITRUM);
        leg.stopStopped();
        (,,,,,, uint64 q) = leg.control();
        assertEq(q, 1);
        uint256 sent = MockTransmitter(TRANSMITTER).sentCount();
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 8 hours);
            vm.recordLogs();
            vm.prank(STRANGER);
            leg.stopStopped();
            assertEq(vm.getRecordedLogs().length, 0, "no event");
        }
        (,,,,,, q) = leg.control();
        assertEq(q, 1, "no stop counted");
        assertEq(MockTransmitter(TRANSMITTER).sentCount(), sent, "the hub not told again");
        // a later run's stop is no change: it never moves the epoch, nor counts
        _deliverStop(2, StopBy.OWNER);
        (,,,,,, q) = leg.control();
        assertEq(q, 1);
    }

    // ── the hub's own money ──────────────────────────────────────────────────────────────────────────

    /// The hub books what its members send it, keeps money from outside the strategy unbooked (the
    /// owner's capital at its next sync, never sent on), and never reports.
    function test_theHubBooksCreditsAndKeepsOthers() public {
        on(Domains.ETHEREUM);
        _runAtLink(address(hub), 2, 2, 5);
        MockERC20(USDC_ETHEREUM).mint(address(leg0), 100e6);
        vm.prank(GROUP_KEY(5));
        leg0.send(0, 60e6, false, 0);
        assertEq(hub.booked(), 60e6);
        address me = address(hub);
        bytes memory m = _mintMessage(3, 0, 77, MESSENGER, me, me, 30e6, STRANGER, 0);
        uint256 burns = MockTokenMessenger(MESSENGER).burnCount();
        vm.expectEmit(address(hub));
        emit MemberState.ReceivedFromOutside(STRANGER, 3, 30e6);
        hub.receiveMint(m, "");
        assertEq(MockTokenMessenger(MESSENGER).burnCount(), burns, "nothing sent on");
        assertEq(hub.booked(), 60e6, "capital, not booked");
        hub.receiveMint(_mintMessage(3, 0, 78, MESSENGER, me, me, 20e6, address(leg), 0.1e6), "");
        assertEq(hub.booked(), 60e6 + 19.9e6, "a member's mint booked net");
        vm.expectRevert(MemberState.NotAllowed.selector);
        hub.report();
    }

    /// Everything that leaves the hub leaves `booked`: a send to a leg on its chain, a burn to a leg on
    /// another, a payment to its owner. An outflow beyond it spends unexplained money and stops it at zero.
    function test_whatLeavesTheHubLeavesBooked() public {
        _ready();
        on(Domains.ETHEREUM);
        _runAtLink(address(hub), 2, 2, 5);
        MockERC20(USDC_ETHEREUM).mint(address(leg0), 100e6);
        vm.prank(GROUP_KEY(5));
        leg0.send(0, 60e6, false, 0);
        address me = address(hub);
        hub.receiveMint(_mintMessage(3, 0, 70, MESSENGER, me, me, 30e6, STRANGER, 0), "");
        assertEq(hub.booked(), 60e6);
        hub.push(2, 10e6); // to the leg on its chain
        assertEq(hub.booked(), 50e6);
        hub.push(0, 20e6); // a burn to the leg on Arbitrum
        assertEq(hub.booked(), 30e6);
        hub.payOwner(5e6);
        assertEq(hub.booked(), 25e6);
        // 55 held, 25 explained: paying 50 spends 25 of the unexplained 30 too
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(me), 55e6);
        hub.payOwner(50e6);
        assertEq(hub.booked(), 0, "never below zero");
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(me), 5e6, "the rest still unexplained");
        // a leg keeps no book
        assertEq(leg0.booked(), 0);
    }

    /// On the hub's chain a leg's send home is a counted move that can fail without reverting: what it
    /// tried stays at the leg and leaves at the next try, counted on both sides.
    function test_aRefusedSameChainSendHomeStaysAtTheLeg() public {
        on(Domains.ETHEREUM);
        address me = address(leg0);
        leg0.receiveMint(_mintMessage(3, 0, 90, MESSENGER, me, me, 25e6, STRANGER, 0), "");
        MockERC20(USDC_ETHEREUM).setFrozen(address(hub), true);
        leg0.sendToHub(25e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(me), 25e6, "refused: still at the leg");
        assertEq(_sentTo(leg0, 0), 0, "refused: nothing counted");
        MockERC20(USDC_ETHEREUM).setFrozen(address(hub), false);
        leg0.sendToHub(25e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hub)), 25e6);
        assertEq(_sentTo(leg0, 0), 25e6);
        assertEq(_receivedFrom(hub, 2), 25e6);
        assertEq(hub.booked(), 25e6, "a member's move, booked at the hub");
    }

    // ── the owner ────────────────────────────────────────────────────────────────────────────────────

    /// The owner's authority is a call from the owner; only the hub ever pays it.
    function test_onlyTheOwnersCallAndOnlyTheHubPaysIt() public {
        vm.expectRevert(MemberState.NotOwner.selector);
        hub.ownerOnly();
        vm.prank(OWNER);
        assertTrue(hub.ownerOnly());
        on(Domains.ETHEREUM);
        MockERC20(USDC_ETHEREUM).mint(address(hub), 10e6);
        MockERC20(USDC_ETHEREUM).mint(address(leg0), 10e6);
        hub.payOwner(4e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(OWNER), 4e6);
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg0.payOwner(1e6);
        // the unwind's rules are open to anyone once stopped
        assertFalse(leg0.permissionless());
        hub.stopLeg(2, 0, StopBy.OWNER);
        assertTrue(leg0.permissionless());
    }
}
