// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {decodedReport} from "./fixtures/ReportDecoding.sol";
import {Domains, CrossChainWorld} from "./Helpers.sol";
import {Holding} from "../src/Types.sol";
import {StrategyMessages, LegReport, LegStatus} from "../src/lib/StrategyMessages.sol";
import {MockERC20, MockTransmitter, MockTokenMessenger} from "./mocks/Mocks.sol";

/// A later version's report: version 1's fields, then one appended field.
struct LegReportNext {
    uint64 seq;
    uint64 observedAt;
    uint64 observationBlock;
    uint64 lastMoveBlock;
    Holding[] holdings;
    uint256[4] sentTo;
    uint256[4] receivedFrom;
    uint256[4] feesFrom;
    LegStatus status;
    uint256 appended;
}

/// Sends a Circle message and a burn from wherever it is deployed.
contract SenderProbe {
    address internal constant TRANSMITTER = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    address internal constant MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;

    function send(uint32 to, address recipient, uint32 finality, bytes calldata body) external {
        MockTransmitter(TRANSMITTER)
            .sendMessage(to, bytes32(uint256(uint160(recipient))), bytes32(uint256(uint160(recipient))), finality, body);
    }

    /// A message anyone may relay (no destination caller).
    function sendOpen(uint32 to, address recipient, bytes calldata body) external {
        MockTransmitter(TRANSMITTER).sendMessage(to, bytes32(uint256(uint160(recipient))), bytes32(0), 2000, body);
    }

    function burn(address usdc, uint256 amount, uint32 to, address recipient, uint256 maxFee, uint32 finality)
        external
    {
        burnFor(usdc, amount, to, recipient, address(0), maxFee, finality);
    }

    function burnFor(
        address usdc,
        uint256 amount,
        uint32 to,
        address recipient,
        address caller,
        uint256 maxFee,
        uint32 finality
    ) public {
        MockERC20(usdc).approve(MESSENGER, amount);
        MockTokenMessenger(MESSENGER)
            .depositForBurn(
                amount,
                to,
                bytes32(uint256(uint160(recipient))),
                usdc,
                bytes32(uint256(uint160(caller))),
                maxFee,
                finality
            );
    }
}

/// Records every Circle delivery, with the chain it ran on.
contract RecorderProbe {
    struct Seen {
        uint32 sourceDomain;
        bytes32 sender;
        uint32 finality;
        bool finalized;
        uint256 chainId;
        bytes body;
    }

    Seen[] public seen;

    function count() external view returns (uint256) {
        return seen.length;
    }

    function seenAt(uint256 i) external view returns (Seen memory) {
        return seen[i];
    }

    function handleReceiveFinalizedMessage(uint32 s, bytes32 from, uint32 f, bytes calldata body)
        external
        returns (bool)
    {
        seen.push(Seen(s, from, f, true, block.chainid, body));
        return true;
    }

    function handleReceiveUnfinalizedMessage(uint32 s, bytes32 from, uint32 f, bytes calldata body)
        external
        returns (bool)
    {
        seen.push(Seen(s, from, f, false, block.chainid, body));
        return true;
    }
}

contract MessagesTest is CrossChainWorld {
    // ---- external wrappers, so a revert is caught and calldata is real ----

    function tag(bytes calldata body) external pure returns (bytes32) {
        return StrategyMessages.tagOf(body);
    }

    function decodeReport(bytes calldata body) external pure returns (LegReport memory) {
        return decodedReport(body);
    }

    function relayOne(uint256 i) external {
        relayAt(i);
    }

    function sampleReport() internal pure returns (LegReport memory r) {
        r.seq = 7;
        r.observedAt = 1_700_000_000;
        r.observationBlock = 123;
        r.lastMoveBlock = 100;
        r.holdings = new Holding[](2);
        r.holdings[0] = Holding(keccak256("dltx.asset.USD"), 5e18);
        r.holdings[1] = Holding(keccak256("dltx.asset.ETH"), -2e18);
        r.sentTo = [uint256(1), 2, 3, 4];
        r.receivedFrom = [uint256(5), 6, 7, 8];
        r.feesFrom = [uint256(9), 10, 11, 12];
        r.status = LegStatus(3, true, true, false, true, 42e6);
    }

    function _sameReport(LegReport memory a, LegReport memory b) internal pure {
        assertEq(a.seq, b.seq);
        assertEq(a.observedAt, b.observedAt);
        assertEq(a.observationBlock, b.observationBlock);
        assertEq(a.lastMoveBlock, b.lastMoveBlock);
        assertEq(a.holdings.length, b.holdings.length);
        for (uint256 i; i < a.holdings.length; ++i) {
            assertEq(a.holdings[i].asset, b.holdings[i].asset);
            assertEq(a.holdings[i].quantity, b.holdings[i].quantity);
        }
        for (uint256 i; i < 4; ++i) {
            assertEq(a.sentTo[i], b.sentTo[i]);
            assertEq(a.receivedFrom[i], b.receivedFrom[i]);
            assertEq(a.feesFrom[i], b.feesFrom[i]);
        }
        assertEq(a.status.runEpoch, b.status.runEpoch);
        assertEq(a.status.revoked, b.status.revoked);
        assertEq(a.status.unwinding, b.status.unwinding);
        assertEq(a.status.settled, b.status.settled);
        assertEq(a.status.quarantined, b.status.quarantined);
        assertEq(a.status.owed, b.status.owed);
    }

    // ---- messages ----

    function test_tagOfRefusesShortAndVersionZero() public {
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        this.tag(abi.encode(StrategyMessages.READY));
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        this.tag(abi.encode(StrategyMessages.READY, uint32(0)));
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        this.tag(abi.encode(StrategyMessages.READY, uint256(type(uint32).max) + 1));
        assertEq(this.tag(abi.encode(StrategyMessages.STOP, uint32(1), uint64(2), uint8(3))), StrategyMessages.STOP);
    }

    function test_theTagsAreTheirNames() public pure {
        assertEq(StrategyMessages.READY, keccak256("dltx.strategy.ready"));
        assertEq(StrategyMessages.STOP, keccak256("dltx.strategy.stop"));
        assertEq(StrategyMessages.REPORT, keccak256("dltx.strategy.report"));
    }

    function test_eachBodyIsItsEncoding() public pure {
        assertEq(StrategyMessages.ready(1), abi.encode(StrategyMessages.READY, uint32(1)));
        assertEq(StrategyMessages.stop(1, 5, 2), abi.encode(StrategyMessages.STOP, uint32(1), uint64(5), uint8(2)));
        assertEq(
            StrategyMessages.report(1, sampleReport()), abi.encode(StrategyMessages.REPORT, uint32(1), sampleReport())
        );
    }

    function test_aReportRoundTrips() public view {
        _sameReport(this.decodeReport(StrategyMessages.report(1, sampleReport())), sampleReport());
    }

    function test_aReportDecodeRefusesAnotherTag() public {
        vm.expectRevert(StrategyMessages.BadMessage.selector);
        this.decodeReport(abi.encode(StrategyMessages.STOP, uint32(1), sampleReport()));
    }

    /// A later version appends fields at the end of the report; version 1 reads its own layout from it.
    function test_aLaterVersionsReportDecodesByVersionOnesLayout() public view {
        LegReport memory r = sampleReport();
        LegReportNext memory nextReport = LegReportNext(
            r.seq,
            r.observedAt,
            r.observationBlock,
            r.lastMoveBlock,
            r.holdings,
            r.sentTo,
            r.receivedFrom,
            r.feesFrom,
            r.status,
            type(uint256).max
        );
        bytes memory body = abi.encode(StrategyMessages.REPORT, uint32(2), nextReport);
        // the appended field moves the holdings' tail: a layout that ignored it would misread them
        assertNotEq(body.length, StrategyMessages.report(2, r).length);
        assertEq(this.tag(body), StrategyMessages.REPORT);
        _sameReport(this.decodeReport(body), r);
    }

    // ---- the test world ----

    function test_onSetsTheChainAndTheLocalDomain() public {
        on(Domains.ARBITRUM);
        assertEq(block.chainid, 42161);
        assertEq(MockTransmitter(TRANSMITTER).localDomain(), 3);
        on(Domains.HYPEREVM);
        assertEq(block.chainid, 999);
        assertEq(MockTransmitter(TRANSMITTER).localDomain(), 19);
        on(Domains.ETHEREUM);
        assertEq(block.chainid, 1);
        assertEq(MockTransmitter(TRANSMITTER).localDomain(), 0);
    }

    function test_worldRelaysInOrderWithSourceDomain() public {
        SenderProbe hub = new SenderProbe();
        RecorderProbe probe = new RecorderProbe();
        on(Domains.ETHEREUM);
        hub.send(Domains.HYPEREVM, address(probe), 2000, "first");
        hub.send(Domains.HYPEREVM, address(probe), 1000, "second");
        MockERC20(USDC_ETHEREUM).mint(address(hub), 100e6);
        hub.burn(USDC_ETHEREUM, 100e6, Domains.HYPEREVM, address(probe), 0, 2000);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hub)), 0);
        assertEq(probe.count(), 0);

        relayAll();

        assertEq(probe.count(), 2);
        RecorderProbe.Seen memory a = probe.seenAt(0);
        assertEq(a.sourceDomain, 0);
        assertEq(a.sender, bytes32(uint256(uint160(address(hub)))));
        assertEq(a.finality, 2000);
        assertTrue(a.finalized);
        assertEq(a.chainId, 999);
        assertEq(a.body, bytes("first"));
        RecorderProbe.Seen memory b = probe.seenAt(1);
        assertEq(b.finality, 1000);
        assertFalse(b.finalized);
        assertEq(b.body, bytes("second"));
        // the burn minted on the destination's USDC, at standard finality without a fee
        assertEq(MockERC20(USDC_HYPEREVM).balanceOf(address(probe)), 100e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(probe)), 0);
        // the world comes back to the chain it was on
        assertEq(block.chainid, 1);
        assertEq(MockTransmitter(TRANSMITTER).localDomain(), 0);
        // nothing is delivered twice
        relayAll();
        assertEq(probe.count(), 2);
        vm.expectRevert(bytes("delivered"));
        this.relayOne(0);
    }

    function test_aFastBurnPaysCirclesFee() public {
        SenderProbe leg = new SenderProbe();
        RecorderProbe hub = new RecorderProbe();
        MockTokenMessenger(MESSENGER).setMinFeeBp(1);
        on(Domains.ARBITRUM);
        MockERC20(USDC_ARBITRUM).mint(address(leg), 10_000e6);
        leg.burn(USDC_ARBITRUM, 10_000e6, Domains.ETHEREUM, address(hub), 5e6, 1000);
        relayAll();
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hub)), 10_000e6 - 1e6);
    }

    function test_relayUnfinalizedPlaysAnEarlyDelivery() public {
        SenderProbe hub = new SenderProbe();
        RecorderProbe probe = new RecorderProbe();
        on(Domains.ETHEREUM);
        hub.send(Domains.ARBITRUM, address(probe), 2000, "ready");
        relayUnfinalized(0);
        RecorderProbe.Seen memory a = probe.seenAt(0);
        assertFalse(a.finalized);
        assertEq(a.finality, 1000);
        assertEq(a.chainId, 42161);
        assertEq(a.sourceDomain, 0);
    }

    function test_blockedCircleRefusesSends() public {
        SenderProbe hub = new SenderProbe();
        RecorderProbe probe = new RecorderProbe();
        on(Domains.ETHEREUM);
        hub.send(Domains.HYPEREVM, address(probe), 2000, "queued");
        MockERC20(USDC_ETHEREUM).mint(address(hub), 1e6);

        blockCircle(true);
        vm.expectRevert(bytes("Pausable: paused"));
        hub.send(Domains.HYPEREVM, address(probe), 2000, "refused");
        vm.expectRevert(bytes("Pausable: paused"));
        hub.burn(USDC_ETHEREUM, 1e6, Domains.HYPEREVM, address(probe), 0, 2000);
        relayAll();
        assertEq(probe.count(), 0);
        vm.expectRevert(bytes("Pausable: paused"));
        this.relayOne(0);

        blockCircle(false);
        relayAll();
        assertEq(probe.count(), 1);
        assertEq(probe.seenAt(0).body, bytes("queued"));
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(hub)), 1e6);
    }

    function test_groupKeysAreDistinctAndStable() public view {
        assertEq(GROUP_KEY(0), GROUP_KEY(0));
        assertNotEq(GROUP_KEY(0), GROUP_KEY(1));
        assertNotEq(GROUP_KEY(15), address(0));
        assertEq(GROUP_KEY(3), vm.addr(GROUP_PK(3)));
    }

    // ---- STOP ----

    function decodeStop(bytes calldata body) external pure returns (uint64, uint8) {
        return StrategyMessages.decodeStop(body);
    }

    function test_stopRoundTrips() public view {
        (uint64 se, uint8 by) = this.decodeStop(StrategyMessages.stop(1, type(uint64).max, 3));
        assertEq(se, type(uint64).max);
        assertEq(by, 3);
    }

    function test_aTruncatedBodyIsRefused() public {
        vm.expectRevert();
        this.decodeStop(abi.encode(StrategyMessages.STOP, uint32(1), uint64(9)));
        bytes memory r = StrategyMessages.report(1, sampleReport());
        bytes memory cut = new bytes(r.length - 32);
        for (uint256 i; i < cut.length; ++i) {
            cut[i] = r[i];
        }
        vm.expectRevert();
        this.decodeReport(cut);
    }

    function test_aLaterVersionsStopDecodesByVersionOnesLayout() public view {
        (uint64 se, uint8 by) =
            this.decodeStop(abi.encode(StrategyMessages.STOP, uint32(2), uint64(7), uint8(2), bytes32("appended")));
        assertEq(se, 7);
        assertEq(by, 2);
    }

    // ---- the mock Circle refuses what Circle refuses ----

    function test_aDestinationCallerAloneMayRelay() public {
        SenderProbe hub = new SenderProbe();
        RecorderProbe probe = new RecorderProbe();
        on(Domains.ETHEREUM);
        hub.send(Domains.HYPEREVM, address(probe), 2000, "named");
        MockERC20(USDC_ETHEREUM).mint(address(hub), 5e6);
        hub.burnFor(USDC_ETHEREUM, 5e6, Domains.HYPEREVM, address(probe), address(probe), 0, 2000);
        on(Domains.HYPEREVM);
        vm.expectRevert(bytes("Invalid caller for message"));
        MockTransmitter(TRANSMITTER).relay(0);
        vm.expectRevert(bytes("Invalid caller for message"));
        MockTransmitter(TRANSMITTER).relay(1);
        // the messenger mints only for its transmitter's relay by the named caller
        vm.prank(TRANSMITTER);
        vm.expectRevert(bytes("Invalid caller for message"));
        MockTokenMessenger(MESSENGER).mintOnRelay(0, STRANGER);
        on(Domains.ETHEREUM);
        relayAll(); // the world relays as the named caller
        assertEq(probe.count(), 1);
        assertEq(MockERC20(USDC_HYPEREVM).balanceOf(address(probe)), 5e6);
    }

    function test_anOpenMessageIsRelayedByAnyone() public {
        SenderProbe hub = new SenderProbe();
        RecorderProbe probe = new RecorderProbe();
        hub.sendOpen(Domains.ARBITRUM, address(probe), "open");
        on(Domains.ARBITRUM);
        vm.prank(STRANGER);
        MockTransmitter(TRANSMITTER).relay(0);
        assertEq(probe.count(), 1);
    }

    function test_aMessageToTheLocalDomainOrNobodyIsRefused() public {
        SenderProbe hub = new SenderProbe();
        vm.expectRevert(bytes("Domain is local domain"));
        hub.send(Domains.ETHEREUM, address(0x1234), 2000, "x");
        vm.expectRevert(bytes("Recipient must be nonzero"));
        hub.send(Domains.ARBITRUM, address(0), 2000, "x");
    }

    function test_aBurnOfAnotherTokenIsRefused() public {
        SenderProbe hub = new SenderProbe();
        MockERC20(USDC_ARBITRUM).mint(address(hub), 1e6);
        vm.expectRevert(bytes("Invalid burn token"));
        hub.burn(USDC_ARBITRUM, 1e6, Domains.HYPEREVM, address(0x1234), 0, 2000);
    }

    function test_aBurnOfNothingIsRefused() public {
        SenderProbe hub = new SenderProbe();
        vm.expectRevert(bytes("Amount must be nonzero"));
        hub.burn(USDC_ETHEREUM, 0, Domains.HYPEREVM, address(0x1234), 0, 2000);
    }

    function test_aBurnWhoseFeeIsItsWholeAmountIsRefused() public {
        SenderProbe hub = new SenderProbe();
        MockERC20(USDC_ETHEREUM).mint(address(hub), 1e6);
        vm.expectRevert(bytes("Max fee must be less than amount"));
        hub.burn(USDC_ETHEREUM, 1e6, Domains.HYPEREVM, address(0x1234), 1e6, 1000);
    }

    function test_aBurnToNobodyIsRefused() public {
        SenderProbe hub = new SenderProbe();
        MockERC20(USDC_ETHEREUM).mint(address(hub), 1e6);
        vm.expectRevert(bytes("Mint recipient must be nonzero"));
        hub.burn(USDC_ETHEREUM, 1e6, Domains.HYPEREVM, address(0), 0, 2000);
    }

    function test_aBurnToTheLocalDomainIsRefused() public {
        SenderProbe hub = new SenderProbe();
        MockERC20(USDC_ETHEREUM).mint(address(hub), 1e6);
        vm.expectRevert(bytes("Invalid destination domain"));
        hub.burn(USDC_ETHEREUM, 1e6, Domains.ETHEREUM, address(0x1234), 0, 2000);
    }
}
