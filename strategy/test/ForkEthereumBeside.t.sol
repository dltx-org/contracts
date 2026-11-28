// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {IHubFee, IHubUnwind} from "../src/interfaces/IHub.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";

/*
 * The hub's reads of a leg beside it, on Ethereum's real AAVE V3, cold: `settled()` (read with HUB_GAS =
 * 500,000) on a hub with the AAVE leg beside it and two remote legs' reports, every leg settled (the
 * longest path: every leg read, every pair compared); and the leg's `status()` (what the hub reads with
 * 150,000) with a levered position. Runs with MAINNET_RPC_URL, by default.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkEthereumBesideGasTest is ForkAaveEthereumWorld {
    uint256 internal constant HUB_GAS = 500_000;
    uint256 internal constant STATUS_GAS = 150_000;

    bool internal live;
    address internal hub;
    address internal leg;
    address internal hc1;
    address internal hc2;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(1);
        address[] memory m = Hub(hub).members();
        (hc1, hc2) = (m[2], m[3]);
        uint256[4] memory none;
        _deliverFrom(Domains.HYPEREVM, hc1, hub, 2000, _settledReport(1, 1, none, none));
        _deliverFrom(Domains.HYPEREVM, hc2, hub, 2000, _settledReport(1, 1, none, none));
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// The creation's capital paid back to the owner first, so that nothing is held: the hub then reads
    /// the leg beside it and both reports, and compares every pair of counters.
    function test_ethereum_settledWithALegBesideAndTwoReportsFitsHubGas() public onFork {
        vm.prank(key());
        IHubFee(hub).payout(CAPITAL);
        assertEq(_usdc(USDC_E, OWNER()), CAPITAL, "paid back to the owner's wallet");
        assertEq(Hub(hub).reportOf(1).seq, 1);
        assertEq(Hub(hub).reportOf(2).seq, 1);
        _assertColdCalls();
        bool ok = Hub(hub).settled{gas: HUB_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("hub.settled(), an AAVE leg beside (Ethereum's pool) and two reports, cold: gas", used);
        assertTrue(ok, "the longest path: every member settled");
        assertLt(used, 400_000, "settled() keeps 100,000 of HUB_GAS spare");
    }

    function test_ethereum_theAaveLegsStatusFitsTheHubsRead() public onFork {
        _leverBeside();
        _assertColdCalls();
        LegStatus memory s = IAaveLegUnwind(leg).status{gas: STATUS_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("AAVE leg status() on Ethereum's pool, levered, cold: gas", used);
        assertFalse(s.settled);
        assertEq(s.runEpoch, 1);
        assertLe(used * 3, STATUS_GAS * 2, "status() keeps a third of the hub's read spare");
        // and the hub's own read of it, within its cap: the leg known unsettled
        assertFalse(Hub(hub).settled{gas: HUB_GAS}());
    }

    /// The widest stop of this topology: the leg beside the hub stopped by a call (its levered position
    /// read by nothing yet), the two remote legs told by two fast messages through the real transmitter,
    /// at HUB_GAS.
    function test_ethereum_stopWithALegBesideAndTwoRemoteFitsHubGas() public onFork {
        _leverBeside();
        _assertColdCalls();
        vm.prank(OWNER());
        Kernel(payable(hub)).ownerStop{gas: HUB_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("the owner's Stop at the hub, an AAVE leg beside and two remote legs, cold: gas", used);
        (, bool revoked, bool unwinding) = _control(leg);
        assertTrue(revoked && unwinding, "the leg beside stopped by the hub's call");
        (,,,,, uint8 pending) = IHubUnwind(hub).unwindState();
        assertEq(pending, 0, "both remote legs told");
        assertLt(used, 400_000, "the stop keeps 100,000 of HUB_GAS spare");
    }

    /// The run's key sends the hub's 5,000 USDC (its creation's) to the leg beside it, which buys WETH,
    /// supplies it and borrows 2,000 USDC.
    function _leverBeside() internal {
        vm.startPrank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        IAaveLegUnwind(leg).borrow(2_000e6);
        vm.stopPrank();
    }
}
