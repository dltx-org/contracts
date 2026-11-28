// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {AtCapPrecompileStub, GasBar, RefusingPrecompileStub} from "./fixtures/GasBar.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {MockToken, MockTransmitter} from "./mocks/Mocks.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";

/// The leg's owner module's signed run, as anyone relays the owner's messages.
interface ILegOwnerSignedEG {
    function recordRun(OwnerMessages.Run calldata r, bytes32 configHash, bytes calldata sig) external;
}

/*
 * Every call an owner's exit may send at the Hyperliquid leg on HyperEVM within the gas bar: at most half
 * of HyperEVM's small block (`HYPEREVM_BAR`, 1,500,000 gas), so the owner's wallet needs no opt-in to the
 * big blocks and keeps a margin. Each call is measured at its worst case: a short to close, then flat
 * with margin to move, spot USDC to bring to HyperEVM, the four pinned tokens to sell and HyperEVM USDC
 * to send home, and the local exit with every balance to pay or send; every capped read spending its
 * whole allowance (the registry's, the leg's own); the least gas limit a transaction needs from cold,
 * its 21,000 and its calldata included (`GasBar`). The figures are a MOCK's: HyperCore's precompiles are
 * this world's stubs (a figure that reads HyperCore is that of the stubs' answers, not of the
 * precompiles' own metering) and CoreWriter runs the real one's code. They go to `snapshots/exit.json`,
 * a group of their own, each named `mock_`: forge rewrites a group's file whole from the tests that ran,
 * and this test runs without a fork, beside the unit tests.
 */
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ExitSmallBlockTest is HyperCoreWorld, GasBar {
    uint64 internal constant USDE = 235;
    uint64 internal constant USDT0 = 268;
    uint64 internal constant USDH = 360;
    uint64 internal constant HYPE = 150;
    uint32 internal constant HYPE_PERP = 159;
    uint64 internal constant RESERVE = 20_000; // the HYPE fee reserve at a zero base fee, Core wei
    /// HyperCore blocks past every action in flight and every move's window.
    uint64 internal constant SETTLED_L1 = 300;

    function u() internal view returns (IHyperliquidLegUnwind) {
        return IHyperliquidLegUnwind(address(legH));
    }

    function setUp() public override {
        super.setUp();
        _realCoreWriter();
        MockTransmitter(TRANSMITTER).setMetered(true);
        _hogRegistry(address(reg));
        _hogLeg(address(hcImpl));
    }

    /// A call at the leg by a stranger, measured against the bar.
    function _measure(string memory name, bytes memory data) internal {
        _measureValue(name, data, 0);
    }

    /// A call at the leg by a stranger bringing `value` HYPE, measured against the bar.
    function _measureValue(string memory name, bytes memory data, uint256 value) internal {
        _need("exit", string.concat("mock_", name), STRANGER, address(legH), data, value);
    }

    /// The run recorded, a $40,000 short open, the four pinned tokens and spot USDC on HyperCore, HYPE's
    /// oracle priced; the world on HyperEVM.
    function _runningWithEverything() internal {
        _run(hubH);
        on(Domains.HYPEREVM);
        _position(-400_000, EQUITY);
        core.setOracle(HYPE_PERP, 400_000, 2);
        core.setSpot(address(legH), HYPE, RESERVE + 50e8);
        core.setSpot(address(legH), USDE, 50e8);
        core.setSpot(address(legH), USDT0, 50e8);
        core.setSpot(address(legH), USDH, 50e8);
        core.setSpot(address(legH), 0, 900e8);
        core.setWithdrawable(address(legH), 900e6);
    }

    function _flags() internal view returns (uint64 run, bool revoked, bool unwinding) {
        (run,,, revoked, unwinding,,) = legH.control();
    }

    /// The owner's signature over `structHash`, as the owner's wallet gives it.
    function _ownerSig(bytes32 structHash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(structHash));
        return abi.encodePacked(r, s, v);
    }

    /// The owner's signed Stop naming the leg on HyperEVM at its recorded run, its count of stops and its
    /// owner generation, with an hour's deadline, as anyone relays it to the leg's kernel.
    function _ownerStopData() internal view returns (bytes memory) {
        (uint64 run,,,,,, uint64 stops) = legH.control();
        KernelMessages.Stop memory m;
        m.items = new KernelMessages.StopItem[](1);
        m.items[0] = KernelMessages.StopItem(chainIdOf(Domains.HYPEREVM), address(legH), run, stops, 0);
        m.deadline = vm.getBlockTimestamp() + 1 hours;
        return abi.encodeCall(Kernel.ownerStopSigned, (m, _ownerSig(KernelMessages.hash(m))));
    }

    /// The owner's signed Run of the leg's next run, in the group, naming the leg alone, as anyone relays
    /// it.
    function _recordRunData() internal view returns (bytes memory) {
        (uint64 run,,,,,,) = legH.control();
        OwnerMessages.Run memory m = _runOf(address(hubH), run + 1, GROUP);
        return abi.encodeCall(ILegOwnerSignedEG.recordRun, (m, bytes32(0), _ownerSig(OwnerMessages.hash(m))));
    }

    /// A CCTP V2 mint of `amount` to the leg from a burn on Arbitrum by no member.
    function _outsideMint(uint256 amount) internal view returns (bytes memory) {
        bytes32 self = bytes32(uint256(uint160(address(legH))));
        bytes32 messenger = bytes32(uint256(uint160(MESSENGER)));
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                Domains.ARBITRUM,
                Domains.HYPEREVM,
                bytes32(uint256(79)),
                messenger,
                messenger,
                self,
                uint32(2000),
                uint32(2000)
            ),
            abi.encodePacked(
                uint32(1),
                bytes32(uint256(uint160(USDC_ARBITRUM))),
                self,
                amount,
                bytes32(uint256(0xBAD)),
                uint256(0),
                uint256(0),
                uint256(0)
            )
        );
    }

    /// A capped read at `AtCapPrecompileStub` keeps at most `AT_CAP_SLACK` of its `READ_GAS` and answers
    /// as `PrecompileStub` does; what it keeps is read against a refused read, which spends the whole cap.
    function test_atCapReadSpendsItsCap() public {
        on(Domains.HYPEREVM);
        core.setSpot(address(legH), 0, 900e8);
        address px = HyperCore.PX_SPOT_BALANCE;
        bytes memory input = abi.encode(address(legH), uint64(0));
        (bool ok0, bytes memory want) = px.staticcall(input);
        assertTrue(ok0);
        vm.etch(px, type(RefusingPrecompileStub).runtimeCode);
        (bool refusedOk, uint256 whole) = _cappedRead(px, input);
        assertFalse(refusedOk, "refused");
        vm.etch(px, type(AtCapPrecompileStub).runtimeCode);
        (bool ok, uint256 used) = _cappedRead(px, input);
        assertTrue(ok, "answered");
        (, bytes memory out) = px.staticcall{gas: HyperCore.READ_GAS}(input);
        assertEq(out, want, "as the stub answers");
        uint256 kept = whole - used;
        emit log_named_uint("kept of the cap", kept);
        assertLe(kept, AT_CAP_SLACK, "its cap spent but the slack");
    }

    /// One capped read of `px`, its answer not copied: whether it answered and the gas it cost its caller.
    function _cappedRead(address px, bytes memory input) internal view returns (bool ok, uint256 used) {
        uint256 cap = HyperCore.READ_GAS;
        assembly ("memory-safe") {
            let g := gas()
            ok := staticcall(cap, px, add(input, 0x20), mload(input), 0, 0)
            used := sub(g, gas())
        }
    }

    function test_exitCallsFitSmallBlocks() public {
        // the owner's signed Run, on a leg with no position open (the only leg it acts at)
        uint256 created = vm.snapshotState();
        on(Domains.HYPEREVM);
        (uint64 runBefore,,) = _flags();
        _measure("hl_record_run", _recordRunData());
        // a Run is admitted only on a leg read flat: a refused summary is not flat
        _readsRefusedFailClosed("hl_record_run", MemberState.RunNotAdmitted.selector);
        (uint64 recorded,,) = _flags();
        assertEq(recorded, runBefore + 1, "the run recorded");
        vm.revertToState(created);

        _runningWithEverything();
        uint256 running = vm.snapshotState();

        // the owner's signed Stop at the leg's run, relayed by anyone; then anyone's HYPE top-up, open
        // while the leg is revoked
        _measure("hl_owner_stop", _ownerStopData());
        _readsRefusedGoOn("hl_owner_stop");
        (, bool ownerStopped,) = _flags();
        assertTrue(ownerStopped, "the leg stopped by the owner's signed Stop");
        _measureValue("hl_top_up_hype", abi.encodeCall(legH.topUpHype, (0.1 ether)), 0.1 ether);
        _readsRefusedGoOn("hl_top_up_hype");
        vm.revertToState(running);

        // the escape hatch: DLTX stopped checking in, anyone stops the run; the hub is told
        reg.setStopped(GROUP, true);
        _measure("hl_stop_stopped", abi.encodeCall(IHubUnwind.stopStopped, ()));
        _readsRefusedGoOn("hl_stop_stopped");
        vm.revertToState(running);

        // the owner's signed Stop while Circle is down; anyone tells the hub once it is back
        blockCircle(true);
        vm.prank(STRANGER);
        (bool stopped,) = address(legH).call(_ownerStopData());
        assertTrue(stopped);
        (, bool revoked, bool unwinding) = _flags();
        assertTrue(revoked && unwinding, "the leg stopped by the owner's signed Stop");
        blockCircle(false);
        _measure("hl_tell_hub", abi.encodeWithSignature("tellHub()"));
        _readsRefusedGoOn("hl_tell_hub");
        vm.revertToState(running);

        // the owner's signed Stop, relayed by anyone, Circle up
        vm.prank(STRANGER);
        (stopped,) = address(legH).call(_ownerStopData());
        assertTrue(stopped);
        // the close: the whole short, reduce-only
        _measure("hl_unwind_step_close", abi.encodeCall(IHyperliquidLegUnwind.unwindStep, ()));
        // the unwind goes on past what it can't read
        _readsRefusedGoOn("hl_unwind_step_close");
        // flat: the margin to spot, spot USDC to HyperEVM, the four tokens sold, HyperEVM's USDC home
        core.setPosition(address(legH), uint16(PERP), 0);
        core.setMargin(0, address(legH), 900e6, 0, 0);
        _usdcH().mint(address(legH), 500e6);
        vm.roll(vm.getBlockNumber() + 20);
        _measure("hl_unwind_step_moves", abi.encodeCall(IHyperliquidLegUnwind.unwindStep, ()));
        _readsRefusedGoOn("hl_unwind_step_moves");
        assertEq(lastActions, 6, "the margin, the move to HyperEVM and four sales");
        // each pinned token again, 20 blocks on
        vm.roll(vm.getBlockNumber() + 20);
        for (uint256 i; i < 4; ++i) {
            _measure(
                string.concat("hl_sell_residue_", vm.toString(i)),
                abi.encodeWithSignature("sellResidue(uint256)", i)
            );
            // a balance that can't be read sends nothing
            _readsRefusedFailClosed("hl_sell_residue", HyperCore.PrecompileFailed.selector);
        }
        // money from outside the strategy minted to the leg, then HyperEVM's USDC home, then the report
        _measure("hl_receive_mint", abi.encodeCall(HyperliquidLegMargin.receiveMint, (_outsideMint(50e6), "")));
        _readsRefusedGoOn("hl_receive_mint");
        _usdcH().mint(address(legH), 500e6);
        _measure("hl_send_home", abi.encodeCall(IHyperliquidLegUnwind.sendHome, ()));
        _readsRefusedGoOn("hl_send_home");
        _measure("hl_report", abi.encodeCall(IHyperliquidLegUnwind.report, ()));
        // a reading with a part read as zero would mislead the hub: none is sent
        _readsRefusedFailClosed("hl_report", HyperCore.PrecompileFailed.selector);

        // DLTX gone: the local exit pays HyperEVM's USDC and HYPE and sends DEX 0's margin and the five
        // spot balances to the owner on HyperCore, past every window; then one named token
        reg.setStopped(GROUP, true);
        core.setWithdrawable(address(legH), 900e6);
        core.setSpot(address(legH), 0, 900e8);
        core.setSpot(address(legH), HYPE, 50e8);
        core.setSpot(address(legH), USDE, 50e8);
        core.setSpot(address(legH), USDT0, 50e8);
        core.setSpot(address(legH), USDH, 50e8);
        _usdcH().mint(address(legH), 500e6);
        vm.deal(address(legH), 1 ether);
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + SETTLED_L1);
        _measure("hl_local_exit", abi.encodeCall(HyperliquidLegMargin.localExit, ()));
        // the local exit's gate: a leg not read flat is not exited
        _readsRefusedFailClosed("hl_local_exit", MemberState.NotAllowed.selector);
        assertEq(lastActions, 6, "DEX 0's margin and five spot balances");
        vm.roll(vm.getBlockNumber() + 20);
        core.setL1Block(core.l1Block() + SETTLED_L1);
        MockToken gift = new MockToken(18);
        gift.mint(address(legH), 1e18);
        _measure("hl_local_exit_token", abi.encodeCall(LegOwner.localExitToken, (address(gift))));
        _readsRefusedFailClosed("hl_local_exit_token", MemberState.NotAllowed.selector);
        assertEq(gift.balanceOf(OWNER), 1e18);
    }
}
