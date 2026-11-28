// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {StdStorage, stdStorage} from "forge-std/Test.sol";
import {Domains} from "./Helpers.sol";
import {GasBar} from "./fixtures/GasBar.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../src/Hub.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";

/*
 * The gas bar on Ethereum's real chain (runs with MAINNET_RPC_URL): the calls the exit tool and the
 * owner send at a hub and the AAVE V3 leg beside it, its two Hyperliquid legs remote, each the least gas
 * limit a transaction needs from cold with every capped read spending its whole allowance (`GasBar`),
 * held to half of what one transaction may use on Ethereum. AAVE, Uniswap, Circle and USDC are the
 * chain's own: these figures are CHAIN-BACKED, named `fork_`. The leg holds WETH supplied and a USDC
 * debt, so its unwind repays, withdraws and sells.
 */
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract ForkEthereumGasBarTest is ForkAaveEthereumWorld, GasBar {
    using stdStorage for StdStorage;

    bool internal live;
    address internal hub;
    address internal leg;
    /// The registry's word holding when group `GROUP` got its first key: zero reads as stopped.
    bytes32 internal firstKeySlot;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(77);
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        vm.startPrank(key());
        AaveV3LegMarket(leg).swap(0, false, IERC20(USDC_E).balanceOf(leg), 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        IAaveLegUnwind(leg).borrow(1_000e6);
        vm.stopPrank();
        firstKeySlot = bytes32(stdstore.target(registry).sig("firstKeyAt(uint64)").with_key(uint256(GROUP)).find());
        _hogRegistry(registry);
        _hogLeg(legImpl());
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// DLTX gone: the registry reads group `GROUP` stopped, as it does once its key stops checking in.
    function _stopGroup() internal {
        vm.store(registry, firstKeySlot, bytes32(0));
    }

    function _fork(string memory name) internal pure returns (string memory) {
        return string.concat("fork_ethereum_", name);
    }

    /// The bar is within the chain's own: half the pinned block's gas limit is no less.
    function test_theBarIsWithinHalfTheBlock() public onFork {
        assertLe(ETHEREUM_BAR, block.gaslimit / 2, "the bar within half the block");
    }

    /// DLTX gone: anyone's hatch at the hub (the leg beside it stopped by a call, the two remote legs by
    /// Circle), then at the leg.
    function test_theHatch() public onFork {
        _stopGroup();
        _need("bar-fork", _fork("hub_stop_stopped"), STRANGER, hub, abi.encodeCall(IHubUnwind.stopStopped, ()), 0);
        (,,, bool revoked,,,) = MemberBase(leg).control();
        assertTrue(revoked, "the leg beside stopped by its hub");
    }

    /// The owner's signed Stop of the hub, every leg told; the hub's unwind step; the leg's unwind step,
    /// its report; then, DLTX gone, the leg's local exit and one named token.
    function test_theStopTheUnwindAndTheLocalExit() public onFork {
        KernelMessages.Stop memory s;
        s.items = new KernelMessages.StopItem[](1);
        (uint64 e,,,,,, uint64 stops) = MemberBase(hub).control();
        s.items[0] = KernelMessages.StopItem(block.chainid, hub, e, stops, 0);
        s.deadline = vm.getBlockTimestamp() + 1 hours;
        (uint8 v, bytes32 r, bytes32 q) = vm.sign(KEY_A, OwnerSig.digest(KernelMessages.hash(s)));
        bytes memory stop = abi.encodeCall(Kernel.ownerStopSigned, (s, abi.encodePacked(r, q, v)));
        _need("bar-fork", _fork("owner_stop_signed"), STRANGER, hub, stop, 0);

        _need("bar-fork", _fork("hub_unwind_step"), STRANGER, hub, abi.encodeCall(IHubUnwind.unwindStep, ()), 0);
        _need(
            "bar-fork", _fork("leg_unwind_step"), STRANGER, leg, abi.encodeCall(IAaveLegUnwind.unwindStep, (0, 0)), 0
        );
        _need("bar-fork", _fork("leg_report"), STRANGER, leg, abi.encodeCall(IAaveLegUnwind.report, ()), 0);
        _need("bar-fork", _fork("finish_if_settled"), STRANGER, hub, abi.encodeCall(IHubUnwind.finishIfSettled, ()), 0);

        for (uint256 i; i < 5 && !AaveV3LegUnwindResidue(leg).exitReady(); ++i) {
            vm.roll(vm.getBlockNumber() + 1);
            vm.prank(STRANGER);
            IAaveLegUnwind(leg).unwindStep(0, 0);
        }
        assertTrue(AaveV3LegUnwindResidue(leg).exitReady(), "no debt left");
        _stopGroup();
        deal(USDC_E, leg, 10e6);
        deal(WETH_E, leg, 1e16);
        _need("bar-fork", _fork("leg_local_exit"), STRANGER, leg, abi.encodeCall(AaveV3LegUnwindResidue.localExit, ()), 0);
        deal(WETH_E, leg, 1e16);
        _need("bar-fork", _fork("leg_local_exit_token"), STRANGER, leg, abi.encodeCall(LegOwner.localExitToken, (WETH_E)), 0);
    }

}
