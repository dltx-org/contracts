// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IERC20, IUniswapV3Pool} from "../src/interfaces/Protocols.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";
import {StrategyConfig} from "../src/Types.sol";

/*
 * The cross-chain unwind on two forks at once: the hub on Ethereum, created and funded by the owner's
 * wallet in one transaction, its AAVE V3 leg on Arbitrum's real AAVE, every message and every dollar between them
 * through Circle's real CCTP V2 on both chains (`ForkCircle`: only the attester is the test's). The
 * Hyperliquid leg's chain is not forked here: its messages wait in the outbox, and the hub, having never
 * sent it money nor heard from it, counts nothing for it. Skipped unless both Ethereum's and Arbitrum's
 * nodes answer.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkUnwindTest is ForkWorld {
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant A_WETH = 0xe50fA9b3c56FfB159cB0FCA61F5c9D750e8128c8;
    address internal constant SWAP_POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    bytes32 internal constant UNWOUND = keccak256("Unwound(uint64)");
    bytes32 internal constant RUN_ENDED = keccak256("RunEnded(uint64)");
    bytes32 internal constant PART_FAILED = keccak256("UnwindPartFailed(uint8,bytes)");

    bool internal live;
    address internal hub;
    address internal aave;

    function setUp() public {
        bool eth = _open(Domains.ETHEREUM);
        bool arb = _open(Domains.ARBITRUM);
        live = eth && arb;
        if (!live) return;

        // the owner's strategy: created and funded at home in one transaction, its AAVE leg made on Arbitrum
        StrategyConfig memory config = _config(1);
        on(Domains.ETHEREUM);
        hub = _create(config, 10_000e6);
        (, aave,) = _membersOf(config);
        on(Domains.ARBITRUM);
        _createRemote(config);
        _recordCreateRun(config, aave); // the owner's run, relayed to the leg
        _relay(); // the leg's READY to the hub
        on(Domains.ETHEREUM);
        require(Hub(hub).ready(0), "the leg's READY arrived");
        vm.prank(key());
        Hub(hub).send(0, 6_000e6, false, 0);
        _relay(); // the burn, minted to the leg on Arbitrum
    }

    modifier onForks() {
        if (!live) vm.skip(true);
        _;
    }

    /// Capital added at its creation at home, burned to the leg, minted on Arbitrum, supplied and borrowed there; stopped at
    /// home; the STOP delivered; the leg repays through the receiver and sells, sends home and reports;
    /// the hub's unwind ends (`Unwound`, `RunEnded`) and the owner's wallet holds the proceeds less the
    /// fee.
    function test_fork_anUnwindWithTheAaveLegOnArbitrumAndTheHubOnEthereum() public onForks {
        on(Domains.ARBITRUM);
        (uint64 epoch,,,,,,) = AaveV3Leg(payable(aave)).control();
        assertEq(epoch, 1, "the hub's run reached the leg");
        assertEq(_usdc(USDC_A, aave), 6_000e6, "minted to the leg");
        (, uint256[4] memory received,) = AaveV3Leg(payable(aave)).counters();
        assertEq(received[0], 6_000e6, "counted from the hub");
        _lever(1_500e6);
        assertEq(_usdc(USDC_A, aave), 0, "nothing idle: the debt can only be repaid with collateral");

        on(Domains.ETHEREUM);
        Snap memory before = _snap();
        _ownerStopsHub();
        (, bool revoked, bool unwinding) = _control(hub);
        assertTrue(revoked && unwinding);
        _relay(); // the STOP, fast
        on(Domains.ARBITRUM);
        (, revoked, unwinding) = _control(aave);
        assertTrue(revoked && unwinding, "the leg stopped by its hub's message");

        _capture();
        vm.prank(STRANGER);
        IAaveLegUnwind(aave).unwindStep(0, 0);
        Vm.Log[] memory logs = _capture();
        assertEq(_count(logs, aave, PART_FAILED), 0);
        assertEq(
            _count(logs, aave, keccak256("RepaidWithCollateral(uint256,uint256,uint256)")), 1, "through the receiver"
        );
        assertEq(_count(logs, aave, UNWOUND), 1);
        assertEq(IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave), 0);
        assertEq(IERC20(A_WETH).balanceOf(aave), 0);
        (uint256[4] memory legSent,,) = AaveV3Leg(payable(aave)).counters();
        IAaveLegUnwind(aave).report();
        _relay(); // the burn home and the report, to the hub

        on(Domains.ETHEREUM);
        (, uint256[4] memory hubReceived,) = Hub(hub).counters();
        assertEq(hubReceived[0], legSent[0], "every dollar the leg sent arrived");
        assertEq(Hub(hub).reportOf(0).seq, 1, "the leg's report stored");
        assertFalse(Hub(hub).settled(), "the proceeds wait at the hub");
        uint256 gained = _endAtHome(before);
        assertEq(
            gained + _usdc(USDC_E, FEES) - before.fees, 4_000e6 + legSent[0], "the hub's 4,000 and all that came home"
        );
    }

    /// The leg cannot repay alone: its borrowed USDC went home, and its pool reads beyond the band, so
    /// neither the receiver nor a sale may run. A last 500 USDC the hub burned to it before the stop is
    /// still in flight (undelivered) when the hub steps. The leg's report states what it owes; the hub's
    /// step routes it that less what is in flight (what it sent less what the report counts as arrived),
    /// through Circle; both burns land, the leg repays from its own USDC, sells once the pool is back,
    /// sends home and reports again; the hub's unwind ends.
    function test_fork_theHubRoutesWhatTheAaveLegOwes() public onForks {
        on(Domains.ARBITRUM);
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, 6_000e6, 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        IAaveLegUnwind(aave).borrow(2_000e6);
        AaveV3Leg(payable(aave)).send(0, 2_000e6, false, 0);
        vm.stopPrank();
        _relay(); // the 2,000 USDC home

        on(Domains.ETHEREUM);
        assertEq(_usdc(USDC_E, hub), 6_000e6);
        vm.prank(key());
        Hub(hub).send(0, 500e6, false, 0); // left in flight: never relayed before the hub's step
        uint256[] memory sent = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        uint256 inFlightBurn = sent[sent.length - 1];
        Snap memory before = _snap();
        _ownerStopsHub();
        sent = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        assertEq(sent.length, 2, "the burn in flight, then the STOP");
        _deliver(sent[1], 1000); // the STOP alone

        on(Domains.ARBITRUM);
        vm.mockCall(
            SWAP_POOL,
            abi.encodeWithSelector(IUniswapV3Pool.slot0.selector),
            abi.encode(uint160(4_295_128_740), int24(0), uint16(0), uint16(0), uint16(0), uint8(0), true)
        ); // the pool's lowest price: far beyond any band
        _capture();
        vm.prank(STRANGER);
        IAaveLegUnwind(aave).unwindStep(0, 0);
        assertGe(_count(_capture(), aave, PART_FAILED), 2, "neither the receiver nor a sale");
        uint256 debt = IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave);
        assertGe(debt, 2_000e6, "the debt stands");
        uint256 owed = IAaveLegUnwind(aave).owed();
        LegStatus memory st = IAaveLegUnwind(aave).status();
        assertEq(st.owed, owed);
        assertEq(owed, debt + debt * 10 / 10_000 + 1e6, "the debt with its headroom, nothing held");
        (, uint256[4] memory legReceived,) = AaveV3Leg(payable(aave)).counters();
        assertEq(legReceived[0], 6_000e6, "the 500 not arrived");
        IAaveLegUnwind(aave).report();
        vm.clearMockedCalls();
        _relayOnly(Domains.ARBITRUM, Domains.ETHEREUM); // the report, to the hub

        on(Domains.ETHEREUM);
        assertEq(Hub(hub).reportOf(0).seq, 1);
        vm.prank(STRANGER);
        IHubUnwind(hub).unwindStep();
        uint256[] memory out = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        assertEq(out.length, 2, "the burn in flight, then the route");
        assertEq(out[0], inFlightBurn, "still undelivered");
        (address to, uint256 routed,,) = _burnOf(outbox[out[1]].message);
        assertEq(to, aave);
        assertEq(routed, owed - 500e6, "what it owes, less what is in flight");
        assertEq(_usdc(USDC_E, hub), 0, "the rest paid to the owner on the way");
        assertEq(_usdc(USDC_E, OWNER()), before.account + 5_500e6 - (owed - 500e6));
        assertTrue(_unwinding(hub), "the leg still owes");
        _relay(); // both burns, minted to the leg

        on(Domains.ARBITRUM);
        assertEq(_usdc(USDC_A, aave), owed, "exactly what it owed");
        _capture();
        vm.prank(STRANGER);
        IAaveLegUnwind(aave).unwindStep(0, 0);
        Vm.Log[] memory logs = _capture();
        assertEq(_count(logs, aave, PART_FAILED), 0);
        assertEq(_count(logs, aave, UNWOUND), 1);
        assertEq(IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave), 0, "repaid from its own USDC");
        assertEq(IERC20(A_WETH).balanceOf(aave), 0);
        IAaveLegUnwind(aave).report();
        _relay();

        on(Domains.ETHEREUM);
        (uint256[4] memory hubSent, uint256[4] memory hubReceived,) = Hub(hub).counters();
        assertEq(hubSent[0], 6_000e6 + owed);
        assertEq(Hub(hub).reportOf(0).seq, 2);
        uint256 gained = _endAtHome(before);
        // the hub's 5,500 at the stop, less what it routed, plus all that came home after the stop
        assertEq(
            gained + _usdc(USDC_E, FEES) - before.fees,
            5_500e6 - (owed - 500e6) + (hubReceived[0] - before.received),
            "every dollar accounted for"
        );
    }

    /// What the owner's wallet, the hub and DLTX's fee address hold, and the hub's counters with its AAVE
    /// leg, at one moment.
    struct Snap {
        uint256 account;
        uint256 hub;
        uint256 fees;
        uint256 sent;
        uint256 received;
    }

    function _snap() internal view returns (Snap memory x) {
        (uint256[4] memory sentTo, uint256[4] memory receivedFrom,) = Hub(hub).counters();
        x = Snap(_usdc(USDC_E, OWNER()), _usdc(USDC_E, hub), _usdc(USDC_E, FEES), sentTo[0], receivedFrom[0]);
    }

    /// Anyone's hub step pays what came home to the owner, DLTX's fee taken on the way: the unwind and the
    /// run end, the strategy settled. Every dollar since `before` accounted for by USDC balances and the
    /// members' own counters alone: what the owner and DLTX received equals what the hub held then, plus
    /// what reached it from its leg, less what it sent its leg, less what it still holds. Returns what the
    /// owner's wallet received since `before`.
    function _endAtHome(Snap memory before) internal returns (uint256 gained) {
        _capture();
        vm.prank(STRANGER);
        IHubUnwind(hub).unwindStep();
        Vm.Log[] memory logs = _capture();
        assertEq(_count(logs, hub, UNWOUND), 1, "the hub's unwind ended");
        assertEq(_count(logs, hub, RUN_ENDED), 1, "and its run");
        assertTrue(Hub(hub).settled());
        assertFalse(_unwinding(hub));
        (,, bool active) = Hub(hub).runState();
        assertFalse(active);
        Snap memory end = _snap();
        assertLe(end.hub, 10_000, "nothing but dust at the hub");
        gained = end.account - before.account;
        uint256 fee = end.fees - before.fees;
        assertEq(
            gained + fee,
            before.hub + (end.received - before.received) - (end.sent - before.sent) - end.hub,
            "the owner and DLTX got exactly what the hub held and received, less what it sent"
        );
        (uint256 exitPaid, uint256 exitFeePaid,,,,) = IHubUnwind(hub).unwindState();
        assertEq(gained, exitPaid, "the hub's own count of what it paid the owner");
        assertEq(fee, exitFeePaid, "and of DLTX's fee");
        emit log_named_uint("the owner's wallet received after the stop", gained);
        emit log_named_uint("DLTX's fee on the exit", fee);
    }

    /// The run's key: all the leg's USDC bought as WETH and supplied, `borrowed` USDC borrowed, bought as
    /// WETH and supplied.
    function _lever(uint256 borrowed) internal {
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, _usdc(USDC_A, aave), 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        IAaveLegUnwind(aave).borrow(borrowed);
        AaveV3LegMarket(aave).swap(0, false, borrowed, 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        vm.stopPrank();
    }

    /// The owner's wallet stops the strategy.
    function _ownerStopsHub() internal {
        vm.prank(OWNER());
        _ownerStop(hub);
    }

    function _unwinding(address m) internal view returns (bool u) {
        (,, u) = _control(m);
    }
}
