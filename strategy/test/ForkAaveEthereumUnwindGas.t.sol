// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {Chains} from "../script/Chains.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {Domains} from "./Helpers.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveStore} from "../src/AaveV3LegState.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";

/// A cheatcode the pinned forge-std does not declare: marks an address and its storage cold.
interface VmCool {
    function cool(address target) external;
}

interface IAaveAddressesForPause {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getACLManager() external view returns (address);
    function getACLAdmin() external view returns (address);
    function getPoolConfigurator() external view returns (address);
}

interface IAclForPause {
    function addEmergencyAdmin(address admin) external;
}

interface IConfiguratorForPause {
    function setReservePause(address asset, bool paused) external;
}

/*
 * The gas an unwind step needs to count an attempt, on Ethereum's real AAVE V3 (runs with
 * MAINNET_RPC_URL). Every part of `unwindStep` runs inside a try/catch, so a step whose parts all fail
 * never reverts, and a node's gas estimate settles on that cheap branch. The leg counts a failed attempt
 * at a residue (three a day apart quarantine it) only when `_tried` still sees `UNWIND_RESERVE_GAS`
 * (2.7 M) left, after what the step spends before it (the transaction's intrinsic gas, the kernel's
 * dispatch and its delegate call, the reading, the residues, the reward probes).
 *
 * A sender of the step therefore sends it with at least 3.5 M gas (2.7 M, a 0.6 M bound on that lead
 * and a 0.2 M margin), and 5.9 M on a deployment with a rewards path (its two reward parts of
 * `REWARD_PART_GAS`, 1.2 M each, run first). Proved here with the leg's WETH reserve paused, its
 * collateral impossible to withdraw: a step sent at the floor counts an attempt at the asset; one sent
 * at about what a node estimates for it (the gas it uses × a 1.3 margin) counts none; and the least
 * gas that counts is within the threshold and the lead's bound. Every step runs cold, as a
 * transaction's would: each account a step touches is marked cold before it.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkAaveEthereumUnwindGasTest is ForkAaveEthereumWorld {
    /// What `_tried` must see left (`UNWIND_RESERVE_GAS`).
    uint256 internal constant UNWIND_RESERVE_GAS = 2_700_000;
    /// The most the step spends before `_tried`.
    uint256 internal constant LEAD_BOUND_GAS = 600_000;
    /// The margin the floor keeps over the bound.
    uint256 internal constant FLOOR_MARGIN_GAS = 200_000;
    /// The least gas limit a sender gives the step, on a deployment without a rewards path.
    uint256 internal constant STEP_GAS_FLOOR = UNWIND_RESERVE_GAS + LEAD_BOUND_GAS + FLOOR_MARGIN_GAS;
    /// A sender's margin over a node's estimate, in percent.
    uint256 internal constant ESTIMATE_MARGIN_PCT = 130;
    /// A transaction's intrinsic gas for `unwindStep(0, 0)`: 21,000, a selector of four non-zero
    /// bytes (16 each) and two zero words (4 a byte). A test's call has none of it to pay, so the call
    /// is given the transaction's limit less this.
    uint256 internal constant TX_INTRINSIC_GAS = 21_000 + 4 * 16 + 64 * 4;
    /// The asset's index among the residues the leg counts its attempts at.
    uint256 internal constant R_ASSET = 1;

    bool internal live;
    address internal hub;
    address internal leg;
    /// Every account a step touches, marked cold before each step.
    address[] internal touched;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(41);
        // the leg holds only supplied WETH, no debt: its one residue is the asset
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        vm.startPrank(key());
        AaveV3LegMarket(leg).swap(0, false, IERC20(USDC_E).balanceOf(leg), 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        vm.stopPrank();
        // stopped by its owner: the leg beside the hub unwinds, anyone's to step
        vm.prank(OWNER());
        _ownerStop(hub);
        _pauseWeth();
        _recordTouched();
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// At the floor, a step at the paused reserve counts one attempt at the asset, its balance the
    /// first attempt's.
    function test_aStepAtTheFloorCountsAnAttemptAtAPausedReserve() public onFork {
        uint256 held = IERC20(A_WETH_E).balanceOf(leg);
        assertGt(held, 0);
        _stepWith(STEP_GAS_FLOOR);
        (uint8 count, uint128 firstBalance) = _assetAttempts();
        assertEq(count, 1, "an attempt counted");
        assertEq(firstBalance, held, "at the balance it could not bring home");
        assertEq(IERC20(A_WETH_E).balanceOf(leg), held, "the reserve paused: nothing moved");
    }

    /// Sent at about what a node estimates for it (the gas a step whose parts fail uses, cold, × the
    /// margin), the same step counts nothing: the gas limit of an estimate alone is far under the
    /// threshold. Just under the threshold too, it counts nothing.
    function test_aStepAtItsEstimateCountsNoAttempt() public onFork {
        uint256 limit = _used() * ESTIMATE_MARGIN_PCT / 100;
        console2.log("a step's estimate x 1.3", limit);
        assertLt(limit, UNWIND_RESERVE_GAS, "the estimate's limit is under the threshold");
        assertFalse(_counts(limit), "no attempt counted at the estimate");
        assertFalse(_counts(UNWIND_RESERVE_GAS + TX_INTRINSIC_GAS), "nor just under the threshold");
    }

    /// The least gas limit at which the step counts, to 10,000: above the threshold, within the lead's
    /// bound, so the floor keeps its margin.
    function test_theLeastGasThatCountsIsWithinTheLeadsBound() public onFork {
        uint256 lo = UNWIND_RESERVE_GAS;
        uint256 hi = STEP_GAS_FLOOR;
        assertFalse(_counts(lo));
        assertTrue(_counts(hi));
        while (hi - lo > 10_000) {
            uint256 mid = (lo + hi) / 2;
            if (_counts(mid)) hi = mid;
            else lo = mid;
        }
        console2.log("the least gas limit that counts an attempt", hi);
        assertGt(hi, UNWIND_RESERVE_GAS);
        assertLe(hi, UNWIND_RESERVE_GAS + LEAD_BOUND_GAS, "the lead within its bound");
    }

    /// The gas a step sent with ample gas under the threshold uses (its intrinsic gas included), cold,
    /// the state restored after: about what a node estimates for a step whose parts fail.
    function _used() internal returns (uint256 used) {
        uint256 snap = vm.snapshotState();
        _cool();
        IAaveLegUnwind step = IAaveLegUnwind(leg);
        vm.prank(STRANGER);
        uint256 before = gasleft();
        step.unwindStep{gas: UNWIND_RESERVE_GAS}(0, 0);
        used = before - gasleft() + TX_INTRINSIC_GAS;
        vm.revertToState(snap);
    }

    /// Whether a step sent with gas limit `gasLimit` counts an attempt, the state restored after.
    function _counts(uint256 gasLimit) internal returns (bool c) {
        uint256 snap = vm.snapshotState();
        _stepWith(gasLimit);
        (uint8 count,) = _assetAttempts();
        c = count == 1;
        vm.revertToState(snap);
    }

    /// A stranger's step, as a transaction of gas limit `gasLimit` would run it: cold.
    function _stepWith(uint256 gasLimit) internal {
        _cool();
        vm.prank(STRANGER);
        IAaveLegUnwind(leg).unwindStep{gas: gasLimit - TX_INTRINSIC_GAS}(0, 0);
    }

    /// Every account a step touches marked cold.
    function _cool() internal {
        for (uint256 i; i < touched.length; ++i) {
            VmCool(address(vm)).cool(touched[i]);
        }
    }

    /// The accounts one step touches, recorded on a step whose state is then undone.
    function _recordTouched() internal {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        vm.prank(STRANGER);
        IAaveLegUnwind(leg).unwindStep(0, 0);
        Vm.AccountAccess[] memory a = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);
        for (uint256 i; i < a.length; ++i) {
            _touch(a[i].account);
            _touch(a[i].accessor);
        }
    }

    function _touch(address a) internal {
        if (a == address(vm) || a == address(this) || a == STRANGER) return;
        for (uint256 i; i < touched.length; ++i) {
            if (touched[i] == a) return;
        }
        touched.push(a);
    }

    /// The leg's attempts at its asset: word 12 + `R_ASSET` of its AAVE namespace, one `Attempt` a
    /// word (`firstAt` 40 bits, `lastAt` 40, `firstBalance` 128, `count` 8, from the low end).
    function _assetAttempts() internal view returns (uint8 count, uint128 firstBalance) {
        uint256 w = uint256(vm.load(leg, bytes32(uint256(AaveStore.SLOT) + 12 + R_ASSET)));
        firstBalance = uint128(w >> 80);
        count = uint8(w >> 208);
    }

    /// The WETH reserve paused by an emergency admin the pool's ACL admin names.
    function _pauseWeth() internal {
        IAaveAddressesForPause provider =
            IAaveAddressesForPause(IAaveAddressesForPause(Chains.AAVE_ETHEREUM).ADDRESSES_PROVIDER());
        address admin = provider.getACLAdmin();
        IAclForPause acl = IAclForPause(provider.getACLManager());
        IConfiguratorForPause configurator = IConfiguratorForPause(provider.getPoolConfigurator());
        vm.prank(admin);
        acl.addEmergencyAdmin(address(this));
        configurator.setReservePause(WETH_E, true);
    }
}
