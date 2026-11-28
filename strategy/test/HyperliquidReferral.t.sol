// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockCoreWriter} from "./mocks/Mocks.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegState, HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {MemberState} from "../src/MemberState.sol";
import {IHubOwner, IHubUnwind} from "../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {KeylessReferral} from "../src/lib/KeylessReferral.sol";
import {Domains} from "./Helpers.sol";
import {HyperliquidLegParams} from "../src/Types.sol";

/// What the referral tests share: the run, the account on HyperCore, a growth order.
abstract contract ReferralWorld is HyperCoreWorld {
    uint64 internal constant USDE = 235;
    uint64 internal constant HYPE = 150;
    uint32 internal constant HYPE_PERP = 159;
    bytes32 internal constant SALT = bytes32(uint256(0x5a17));
    bytes32 internal constant CODE = bytes32("DLTX");

    /// The hub with capital added (the leg's run recorded), the leg's HyperCore account known, the
    /// referral code set on HyperEVM's registry, the world on HyperEVM at a fixed time.
    function _ready() internal {
        _run(hubH);
        on(Domains.HYPEREVM);
        core.setExists(address(legH), true);
        _setCode(CODE);
        vm.warp(1_794_347_942);
    }

    /// The admin sets HyperEVM's registry's referral code.
    function _setCode(bytes32 code) internal {
        vm.prank(ADMIN);
        registryOf[Domains.HYPEREVM].setReferralCode(code);
    }

    function _prepare() internal returns (uint256 attempt, address agent) {
        vm.prank(_key());
        return mg(legH).prepareAndApproveReferral(SALT);
    }

    function _refused(bytes4 err) internal {
        vm.prank(_key());
        vm.expectRevert(err);
        mg(legH).prepareAndApproveReferral(SALT);
    }

    /// A growth sale on the perp, the leg's first order.
    function _firstOrder() internal {
        core.setL1Block(core.l1Block() + 1_000);
        vm.prank(_key());
        r(legH).order(false, 1_000 * STEP, false, 0);
    }
}

/*
 * The keyless referral on a leg whose owner opted in: one call prepares an attempt and approves its
 * agent under `dltx-referral`; at most 3 attempts, by the execution key, once HyperCore knows the
 * account and before the leg's first order; each attempt its own agent; the views rebuild the signed
 * action.
 */
contract HyperliquidReferralTest is ReferralWorld {
    function hcReferral() internal pure override returns (bool) {
        return true;
    }

    function test_theOptInIsStoredFromTheSignedParams() public view {
        HyperliquidLegParams memory p = hcParams();
        assertTrue(p.hyperliquidReferral);
        assertEq(abi.encode(p).length, 256);
        assertEq(mg(legH).referralAttempts(), 0);
        // in the leg's storage with the owner's bounds: slot 2, byte 14
        uint256 w = uint256(vm.load(address(legH), bytes32(uint256(HyperliquidStore.SLOT) + 2)));
        assertEq((w >> 112) & 0xff, 1);
    }

    function test_oneCallPreparesAndApproves() public {
        _ready();
        uint256 n = _count();
        uint64 nonce = uint64(block.timestamp) * 1000;
        bytes32 s = KeylessReferral.sOf(block.chainid, address(legH), 0, SALT);
        address want = KeylessReferral.agentOf(KeylessReferral.digest(CODE, nonce, nonce + 600_000), s);
        vm.expectEmit(address(legH));
        emit HyperliquidLegState.ReferralApprovalSubmitted(0, want, nonce, nonce + 600_000, s, CODE);
        (uint256 attempt, address agent) = _prepare();
        assertEq(attempt, 0);
        assertEq(agent, want);
        // CoreWriter 9, exactly: version 1, the action id, the agent and the reserved name
        assertEq(_count(), n + 1, "one CoreWriter action");
        (uint24 id, bytes memory body) = _action(n);
        assertEq(id, 9);
        assertEq(body, abi.encode(agent, "dltx-referral"));
        // the whole payload as CoreWriter received it, the version byte included
        assertEq(
            MockCoreWriter(CORE_WRITER).action(n).data,
            abi.encodePacked(uint8(1), uint24(9), abi.encode(agent, "dltx-referral"))
        );
        assertEq(MockCoreWriter(CORE_WRITER).action(n).user, address(legH));
        // the views: enough to rebuild the public signed action
        assertEq(mg(legH).referralAttempts(), 1);
        (address a, uint64 vn, uint64 ve, bytes32 vs, bytes32 vc) = mg(legH).referralAttempt(0);
        assertEq(a, agent);
        assertEq(vn, nonce);
        assertEq(ve, nonce + 600_000);
        assertEq(vs, s);
        assertEq(vc, CODE, "the code read");
        assertEq(ecrecover(KeylessReferral.digest(vc, vn, ve), 27, KeylessReferral.R, vs), agent);
    }

    /// No code at the registry (the admin turned the referral off): refused, nothing recorded or sent;
    /// once a code is set again, the attempt goes, as attempt 0.
    function test_noCodeAtTheRegistryIsRefused() public {
        _ready();
        _setCode(0);
        uint256 n = _count();
        _refused(HyperliquidLegState.NoReferralCode.selector);
        assertEq(_count(), n, "nothing sent");
        assertEq(mg(legH).referralAttempts(), 0, "nothing recorded");
        _setCode(CODE);
        (uint256 attempt,) = _prepare();
        assertEq(attempt, 0);
    }

    /// A registry that answers a code the rule refuses, or fails to answer: refused the same way.
    function test_aMalformedOrUnreadCodeIsRefused() public {
        _ready();
        bytes32[4] memory bad = [bytes32("dltx"), bytes32("DL\x00TX"), bytes32("ABCDEFGHIJ0123456789X"), bytes32("DL-X")];
        address registry = address(registryOf[Domains.HYPEREVM]);
        for (uint256 i; i < bad.length; ++i) {
            vm.mockCall(registry, abi.encodeWithSignature("referralCode()"), abi.encode(bad[i]));
            _refused(HyperliquidLegState.NoReferralCode.selector);
        }
        vm.mockCallRevert(registry, abi.encodeWithSignature("referralCode()"), "");
        _refused(HyperliquidLegState.NoReferralCode.selector);
        vm.clearMockedCalls();
        assertEq(mg(legH).referralAttempts(), 0);
    }

    /// A code changed between two attempts reaches the next attempt only: the earlier keeps its own.
    function test_aChangedCodeReachesTheNextAttemptOnly() public {
        _ready();
        (, address first) = _prepare();
        _setCode(bytes32("NEW1"));
        vm.warp(block.timestamp + 700);
        (, address second) = _prepare();
        (address a0, uint64 n0, uint64 e0, bytes32 s0, bytes32 c0) = mg(legH).referralAttempt(0);
        (address a1, uint64 n1, uint64 e1, bytes32 s1, bytes32 c1) = mg(legH).referralAttempt(1);
        assertEq(c0, CODE);
        assertEq(c1, bytes32("NEW1"));
        assertEq(a0, first);
        assertEq(a1, second);
        assertEq(KeylessReferral.agentOf(KeylessReferral.digest(c0, n0, e0), s0), a0);
        assertEq(KeylessReferral.agentOf(KeylessReferral.digest(c1, n1, e1), s1), a1);
    }

    /// No agent is reused: every attempt a fresh `s`, a fresh agent, each approval with its own prepare.
    function test_threeAttemptsEachItsOwnAgentThenNoMore() public {
        _ready();
        address[3] memory agents;
        for (uint256 i; i < 3; ++i) {
            vm.warp(block.timestamp + 700); // a later attempt, after the last one expired
            (uint256 attempt, address agent) = _prepare();
            assertEq(attempt, i);
            agents[i] = agent;
            assertEq(
                MockCoreWriter(CORE_WRITER).action(_count() - 1).data,
                abi.encodePacked(uint8(1), uint24(9), abi.encode(agent, "dltx-referral"))
            );
        }
        assertTrue(agents[0] != agents[1] && agents[1] != agents[2] && agents[0] != agents[2]);
        // even at the same nonce, another attempt is another agent
        uint64 nonce = uint64(block.timestamp) * 1000;
        bytes32 d = KeylessReferral.digest(CODE, nonce, nonce + 600_000);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(999, address(legH), 0, SALT)) != agents[2]);
        assertTrue(KeylessReferral.agentOf(d, KeylessReferral.sOf(999, address(legH), 1, SALT)) != agents[2]);
        // and another salt at the same attempt and nonce another agent
        assertTrue(
            KeylessReferral.agentOf(d, KeylessReferral.sOf(999, address(legH), 2, SALT))
                != KeylessReferral.agentOf(d, KeylessReferral.sOf(999, address(legH), 2, bytes32(0)))
        );
        // a fourth: refused, nothing sent
        uint256 n = _count();
        _refused(HyperliquidLegState.ReferralAttemptsUsed.selector);
        assertEq(_count(), n);
        assertEq(mg(legH).referralAttempts(), 3);
        vm.expectRevert();
        mg(legH).referralAttempt(3);
    }

    function test_onlyTheExecutionKey() public {
        _ready();
        address[3] memory others = [STRANGER, OWNER, address(hubH)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(MemberState.NotExecution.selector);
            mg(legH).prepareAndApproveReferral(bytes32(0));
        }
        assertEq(mg(legH).referralAttempts(), 0);
    }

    function test_neverBeforeARunNorWhileUnwinding() public {
        on(Domains.HYPEREVM);
        core.setExists(address(legH), true);
        _refused(MemberState.NotExecution.selector); // the creation's run is group 0's
        _ready();
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        _refused(MemberState.Unwinding.selector);
    }

    /// Before HyperCore knows the account an approval would be dropped: refused.
    function test_onlyOnceHyperCoreKnowsTheAccount() public {
        _ready();
        core.setExists(address(legH), false);
        _refused(HyperliquidLegState.NoCoreAccount.selector);
        core.setExists(address(legH), true);
        _prepare();
    }

    /// The leg's first order closes the path for good (`ordered`), even with the position gone.
    function test_neverAfterTheFirstOrder() public {
        _ready();
        _prepare();
        _firstOrder();
        uint256 n = _count();
        _refused(HyperliquidLegState.ReferralClosed.selector);
        core.setPosition(address(legH), uint16(PERP), 0);
        vm.warp(block.timestamp + 30 days);
        _refused(HyperliquidLegState.ReferralClosed.selector);
        assertEq(_count(), n);
        assertEq(mg(legH).referralAttempts(), 1);
    }

    /// A time past what a nonce and its expiry can carry in a uint64 is refused, never truncated.
    function test_aTimePastTheNoncesRangeIsRefused() public {
        _ready();
        uint256 last = (uint256(type(uint64).max) - 600_000) / 1000;
        vm.warp(last + 1);
        _refused(HyperliquidLegState.ReferralClosed.selector);
        vm.warp(last);
        (, address agent) = _prepare();
        (, uint64 nonce, uint64 exp,,) = mg(legH).referralAttempt(0);
        assertEq(nonce, uint64(last * 1000));
        assertEq(exp, uint64(last * 1000 + 600_000));
        assertTrue(agent != address(0));
    }

    /// A spot sale of a pinned token by the key, before any perp order, is an order: the path closes.
    function test_neverAfterASpotSale() public {
        _ready();
        core.setSpot(address(legH), USDE, 50e8);
        vm.prank(_key());
        r(legH).sellResidue(1);
        (uint24 id,) = _action(_count() - 1);
        assertEq(id, 1, "an order went");
        _refused(HyperliquidLegState.ReferralClosed.selector);
        assertEq(mg(legH).referralAttempts(), 0);
    }

    /// An unwind's HYPE purchase is an order too: after it, a settled unwind, the owner's allow and a new
    /// run, the path stays closed.
    function test_neverAfterAnUnwindsPurchase() public {
        _ready();
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hubH));
        relayAll();
        on(Domains.HYPEREVM);
        // flat, empty, HYPE at $40 and USDC on spot: the step buys HYPE for HyperCore's fees
        core.setMargin(0, address(legH), 0, 0, 0);
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), 0, 100e8);
        vm.roll(vm.getBlockNumber() + 20);
        uint256 n = _count();
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(address(legH)).unwindStep();
        (uint24 id,) = _action(n);
        assertEq(id, 1, "the HYPE purchase");
        // the unwind settles, the hub settles, the owner allows the hub and the leg, a new run
        core.setSpot(address(legH), 0, 0);
        core.setSpot(address(legH), HYPE, 20_000);
        vm.roll(vm.getBlockNumber() + 20);
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(address(legH)).unwindStep();
        IHyperliquidLegUnwind(address(legH)).report();
        relayAll();
        on(Domains.ETHEREUM);
        vm.prank(STRANGER);
        IHubUnwind(address(hubH)).unwindStep();
        assertTrue(hubH.settled());
        _allowHere(address(hubH));
        _ownerAllow(address(legH), Domains.HYPEREVM);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _run(hubH);
        on(Domains.HYPEREVM);
        (uint64 epoch,,, bool revoked, bool unwinding,,) = legH.control();
        assertEq(epoch, 3);
        assertFalse(revoked || unwinding);
        _refused(HyperliquidLegState.ReferralClosed.selector);
    }
}

/// Without the owner's opt-in, the path does not exist, in any state.
contract HyperliquidReferralOffTest is ReferralWorld {
    function test_withoutTheOptInEveryCallIsRefused() public {
        (,,,,,,, bool optIn) = _paramsOf();
        assertFalse(optIn);
        _ready();
        _refused(HyperliquidLegState.ReferralNotOffered.selector);
        vm.warp(block.timestamp + 1 days);
        _refused(HyperliquidLegState.ReferralNotOffered.selector);
        assertEq(mg(legH).referralAttempts(), 0);
        // and no other path sends CoreWriter 9: a run's orders and moves never do
        _firstOrder();
        for (uint256 i; i < _count(); ++i) {
            (uint24 id,) = _action(i);
            assertTrue(id != 9, "an agent approved");
        }
    }

    function _paramsOf()
        internal
        view
        returns (uint16, uint16, uint16, uint8, uint16, uint16, uint16, bool)
    {
        HyperliquidLegParams memory p = hcParams();
        return (
            p.orderBoundBp,
            p.fastFeeCapBp,
            p.feeBudgetBp,
            p.side,
            p.maxLeverageX100,
            p.growBoundBp,
            p.reduceBoundBp,
            p.hyperliquidReferral
        );
    }
}
