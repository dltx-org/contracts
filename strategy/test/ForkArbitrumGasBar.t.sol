// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {StdStorage, stdStorage} from "forge-std/Test.sol";
import {Domains} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {GasBar} from "./fixtures/GasBar.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Builder} from "../src/builder/Builder.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {MemberTypes, StrategyConfig} from "../src/Types.sol";

/*
 * The gas bar on Arbitrum's real chain (runs with ARBITRUM_RPC_URL): the calls the exit tool and the
 * owner send at the AAVE V3 leg on Arbitrum, its hub on Ethereum (no code here), each the least gas limit
 * a transaction needs from cold with every capped read spending its whole allowance (`GasBar`), held to
 * half of what one transaction may use on Arbitrum. AAVE with its rewards path, Uniswap, Circle and USDC
 * are the chain's own: these figures are CHAIN-BACKED, named `fork_`. The leg holds WETH supplied and a
 * USDC debt, so its unwind repays, withdraws, sells and runs its two reward parts.
 */
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ForkArbitrumGasBarTest is ForkWorld, GasBar {
    using stdStorage for StdStorage;

    address internal constant WETH = Chains.WETH_ARBITRUM;

    bool internal live;
    StrategyConfig internal config;
    address internal hub;
    address internal aave;
    /// The registry's word holding when group `GROUP` got its first key: zero reads as stopped.
    bytes32 internal firstKeySlot;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
        if (!live) return;
        config = _config(1);
        (hub, aave,) = _membersOf(config);
        firstKeySlot = bytes32(stdstore.target(registry).sig("firstKeyAt(uint64)").with_key(uint256(GROUP)).find());
        _hogRegistry(registry);
        _need(
            "bar-fork",
            "fork_arbitrum_create_remote",
            STRANGER,
            builder,
            abi.encodeCall(Builder.createRemote, (OWNER(), config, 1)),
            0
        );
        _hogLeg(logicOf[MemberTypes.AAVE_V3_ARBITRUM]);
        OwnerMessages.Run memory r;
        r.members = new OwnerMessages.RunMember[](1);
        r.members[0] = OwnerMessages.RunMember(block.chainid, aave, 0);
        r.runEpoch = 1;
        r.group = GROUP;
        r.deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 q, bytes32 s) = vm.sign(KEY_A, OwnerSig.digest(OwnerMessages.hash(r)));
        bytes memory run = abi.encodeCall(LegOwner.recordRun, (r, bytes32(0), abi.encodePacked(q, s, v)));
        _need("bar-fork", "fork_arbitrum_record_run", STRANGER, aave, run, 0);
        _mintFromEthereum(hub, aave, 5_000e6);
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, IERC20(USDC_A).balanceOf(aave), 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        IAaveLegUnwind(aave).borrow(1_000e6);
        vm.stopPrank();
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// DLTX gone: the registry reads group `GROUP` stopped, as it does once its key stops checking in.
    function _stopGroup() internal {
        vm.store(registry, firstKeySlot, bytes32(0));
    }

    /// The hatch at the leg, which tells its hub by Circle.
    function test_theHatch() public onFork {
        _stopGroup();
        _need("bar-fork", "fork_arbitrum_leg_stop_stopped", STRANGER, aave, abi.encodeCall(MemberBase.stopStopped, ()), 0);
    }

    /// The hub's STOP delivered by Circle.
    function test_theBridgedStop() public onFork {
        bytes memory m = _messageFrom(Domains.ETHEREUM, hub, aave, 1000, StrategyMessages.stop(RELEASE, 1, 1));
        bytes memory data = abi.encodeWithSignature("receiveMessage(bytes,bytes)", m, _attest(m));
        _need("bar-fork", "fork_arbitrum_bridged_stop", STRANGER, TRANSMITTER, data, 0);
    }

    /// The owner's signed Stop at the leg; its unwind's step (repay, withdraw, sell, the reward parts),
    /// its report; then, DLTX gone, the local exit and one named token.
    function test_theStopTheUnwindAndTheLocalExit() public onFork {
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](1);
        (uint64 e,,,,,, uint64 stops) = MemberBase(aave).control();
        s.items[0] = KernelMessages.StopItem(block.chainid, aave, e, stops, 0);
        s.deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 q) = vm.sign(KEY_A, OwnerSig.digest(KernelMessages.hash(s)));
        bytes memory stop = abi.encodeCall(Kernel.ownerStopSigned, (s, abi.encodePacked(r, q, v)));
        _need("bar-fork", "fork_arbitrum_owner_stop_signed", STRANGER, aave, stop, 0);
        _need(
            "bar-fork", "fork_arbitrum_leg_unwind_step", STRANGER, aave, abi.encodeCall(IAaveLegUnwind.unwindStep, (0, 0)), 0
        );
        _need("bar-fork", "fork_arbitrum_leg_report", STRANGER, aave, abi.encodeCall(IAaveLegUnwind.report, ()), 0);
        for (uint256 i; i < 5 && !AaveV3LegUnwindResidue(aave).exitReady(); ++i) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.prank(STRANGER);
            IAaveLegUnwind(aave).unwindStep(0, 0);
        }
        assertTrue(AaveV3LegUnwindResidue(aave).exitReady(), "no debt left");
        _stopGroup();
        deal(USDC_A, aave, 10e6);
        deal(WETH, aave, 1e16);
        deal(Chains.ARB, aave, 1e18);
        _need("bar-fork", "fork_arbitrum_leg_local_exit", STRANGER, aave, abi.encodeCall(AaveV3LegUnwindResidue.localExit, ()), 0);
        deal(WETH, aave, 1e16);
        _need("bar-fork", "fork_arbitrum_leg_local_exit_token", STRANGER, aave, abi.encodeCall(LegOwner.localExitToken, (WETH)), 0);
    }
}
