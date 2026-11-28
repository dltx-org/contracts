// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {HubFeeStore} from "../src/HubState.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubFee, IHubUnwind} from "../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {IERC20, IUniswapV3Pool} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {StrategyConfig} from "../src/Types.sol";

interface IFeedGas {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function decimals() external view returns (uint8);
}

/// Etched over the hub for one call: writes its fee clock through the hub's own fee namespace, so the
/// test needs no field's offset.
contract FeeClock {
    function setLastFeeAt(uint64 time) external {
        HubFeeStore.get().lastFeeAt = time;
    }
}

/*
 * The gas of the strategy block's operations, each one external call, written to
 * `snapshots/strategy.json` (group "strategy") and checked against it. They run on the three real chains
 * at once (Ethereum, Arbitrum, HyperEVM, each a fork at its pinned block), the contracts deployed as
 * `ForkDeployment` deploys it, Circle real, the owner a wallet; with `--isolate` each external call is its own
 * transaction, so a figure is what a chain would charge, cold storage included. HyperCore's reads are the
 * fork world's stubs (seeded from the node), so a figure that reads HyperCore is that of the stubs'
 * answers, not of the precompiles' own metering. Skipped unless all three chains answer.
 */
/// forge-config: default.evm_version = "cancun"
contract StrategyGasTest is ForkWorld {
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant SWAP_POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    uint256 internal constant HUB_GAS = 500_000;

    bool internal live;
    StrategyConfig internal config;
    address internal hub;
    address internal aave;
    address internal hc;

    function setUp() public {
        bool eth = _open(Domains.ETHEREUM);
        bool arb = _open(Domains.ARBITRUM);
        bool hyper = _open(Domains.HYPEREVM);
        live = eth && arb && hyper;
    }

    modifier onForks() {
        if (!live) vm.skip(true);
        _;
    }

    function _name(string memory name) internal {
        vm.snapshotGasLastCall("strategy", name);
    }

    // ── the run, step by step ────────────────────────────────────────────────────────────────────────

    /// The strategy made, funded and running on the three chains: the hub created and funded with 10,000
    /// USDC by the owner's wallet in one transaction (no leg on Ethereum), both legs made on their own
    /// chains, 2,000 USDC added while it runs, their READYs and the RUNs relayed, 4,000 USDC burned to the
    /// AAVE leg and 1,000 to the Hyperliquid leg, the AAVE leg leveraged and the Hyperliquid leg's margin
    /// in, its keyless referral approved and a short sold. With `measure`, each operation's gas is written
    /// to the snapshot.
    function _world(bool measure) internal {
        config = _config(1);
        (hub, aave, hc) = _membersOf(config);

        on(Domains.ETHEREUM);
        require(_create(config, 10_000e6) == hub, "the hub");
        if (measure) _name("create_hub");
        if (measure) {
            _assertColdCalls();
            Hub(hub).runState();
            _name("hub_cold_view");
        }
        on(Domains.ARBITRUM);
        _createRemote(config);
        if (measure) _name("create_remote_aave");
        _recordCreateRun(config, aave);
        if (measure) _name("record_run_aave");
        on(Domains.HYPEREVM);
        _createRemote(config);
        if (measure) _name("create_remote_hyperliquid");
        _recordCreateRun(config, hc);
        if (measure) _name("record_run_hyperliquid");
        on(Domains.ETHEREUM);
        _fund(hub, 2_000e6);
        if (measure) _name("add_capital_running");
        _relay(); // the READYs
        require(Hub(hub).ready(0) && Hub(hub).ready(1), "both legs ready");

        vm.prank(key());
        Hub(hub).send(0, 4_000e6, false, 0);
        if (measure) _name("hub_send_cctp");
        vm.prank(key());
        Hub(hub).send(1, 1_000e6, false, 0);
        _relay(); // the burns, minted to the legs

        // the AAVE leg: USDC bought as WETH and supplied, USDC borrowed, some home, the rest bought as WETH
        on(Domains.ARBITRUM);
        vm.prank(key());
        AaveV3LegMarket(aave).swap(0, false, 4_000e6, 0);
        if (measure) _name("aave_swap");
        uint256 weth = IERC20(WETH).balanceOf(aave);
        vm.prank(key());
        AaveV3Leg(payable(aave)).supply(weth);
        if (measure) _name("aave_supply");
        vm.prank(key());
        IAaveLegUnwind(aave).borrow(1_000e6);
        if (measure) _name("aave_borrow");
        vm.prank(key());
        AaveV3Leg(payable(aave)).send(0, 300e6, false, 0);
        if (measure) _name("aave_send_to_hub");
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, 700e6, 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        vm.stopPrank();

        // the Hyperliquid leg: margin in, the referral approved, then a short sold on the ETH perp
        on(Domains.HYPEREVM);
        vm.prank(key());
        HyperliquidLegMargin(payable(hc)).toMargin(1_000e6);
        if (measure) _name("hl_to_margin");
        core.setExists(hc, true);
        vm.prank(key());
        HyperliquidLegMargin(payable(hc)).prepareAndApproveReferral(bytes32(0));
        if (measure) _name("hl_referral");
        core.setMargin(0, hc, 1_000e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        core.setL1Block(core.l1Block() + 1_000);
        vm.prank(key());
        HyperliquidLegRoute(hc).order(false, 2e7, false, 7);
        if (measure) _name("hl_order_growth");
        core.setPosition(hc, uint16(ETH_PERP), -2_000);
        _relay(); // the burn home
        on(Domains.ETHEREUM);
    }

    /// Every operation of the run, each once: the snapshot is rewritten by `--snapshot`.
    function test_gas_theRun() public onForks {
        _world(true);
    }

    // ── the fee ──────────────────────────────────────────────────────────────────────────────────────

    /// The hub's snapshot, then each remote leg's report observed within its window, delivered to the hub
    /// (`reportGas` names the first delivery's figure), ready for a value. Returns the price round hint.
    function _reports(string memory reportGas) internal returns (uint80[] memory rounds) {
        on(Domains.ETHEREUM);
        vm.prank(key());
        IHubFee(hub).snapshot();
        uint256 start = vm.getBlockTimestamp();

        on(Domains.ARBITRUM);
        vm.warp(start + 60);
        vm.roll(vm.getBlockNumber() + 5);
        vm.prank(key()); // a running leg's report is its run's key's
        IAaveLegUnwind(aave).report();
        on(Domains.HYPEREVM);
        vm.warp(start + 90);
        vm.roll(vm.getBlockNumber() + 5);
        core.setL1Block(core.l1Block() + 10); // HyperCore's blocks since the last order
        vm.prank(key());
        IHyperliquidLegUnwind(hc).report();

        on(Domains.ETHEREUM);
        vm.warp(start + 100);
        vm.roll(vm.getBlockNumber() + 9);
        uint256[] memory ids = _pending(type(uint32).max, Domains.ETHEREUM);
        require(ids.length == 2, "two reports");
        _deliverMeasured(ids[0], reportGas);
        _deliverMeasured(ids[1], "");

        rounds = new uint80[](1);
        (rounds[0],,,,) = IFeedGas(Chains.ethPin().feed).latestRoundData();
    }

    /// Delivers outbox message `i` as `_deliver` does and, when `name` is given, writes the gas of the
    /// destination's receive call.
    function _deliverMeasured(uint256 i, string memory name) internal {
        uint256 back = vm.activeFork();
        Sent storage s = outbox[i];
        s.delivered = true;
        bytes memory m = _attested(s.message, _minFinality(s.message));
        vm.selectFork(forkOf[s.destination]);
        _receive(m, _attest(m));
        if (bytes(name).length != 0) _name(name);
        vm.selectFork(back);
    }

    /// The hub as it is a month into its run: its fee clock (`lastFeeAt`) a month back, so a performance
    /// fee is due and its profit cap leaves room. Written by `FeeClock` etched over the hub for that call.
    function _aMonthIn() internal {
        on(Domains.ETHEREUM);
        bytes memory code = hub.code;
        vm.etch(hub, type(FeeClock).runtimeCode);
        FeeClock(hub).setLastFeeAt(uint64(vm.getBlockTimestamp() - 30 days));
        vm.etch(hub, code);
    }

    /// The ETH perp marked at the hub's own ETH price, the pinned Chainlink round. HyperCore's stubs are
    /// seeded from the node's state when the fork opens, not at the pinned block, so its live mark and
    /// that round may be far apart; the hub values the short's size at the round and its cash at the
    /// mark, so the gap would move the value by size × gap. Marked at the round, the leg's value is its
    /// account value.
    function _markAtHubPrice() internal {
        on(Domains.ETHEREUM);
        IFeedGas feed = IFeedGas(Chains.ethPin().feed);
        (, int256 px,,,) = feed.latestRoundData();
        uint8 feedDecimals = feed.decimals();
        on(Domains.HYPEREVM);
        // a perp's price has 6 - szDecimals decimals
        uint256 pxDecimals = 6 - uint256(core.szDecimals(ETH_PERP));
        core.setMark(ETH_PERP, uint64(uint256(px) / 10 ** (feedDecimals - pxDecimals)));
    }

    /// A profit on the Hyperliquid leg, then the key's snapshot and each leg's report within the window:
    /// the report's delivery, and a crystallize charging the performance fee on two remote reports.
    function test_gas_theFee() public onForks {
        _world(false);
        _aMonthIn();
        _markAtHubPrice();
        on(Domains.HYPEREVM);
        core.setMargin(0, hc, 1_100e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        uint80[] memory rounds = _reports("receive_report");
        on(Domains.ETHEREUM);
        vm.prank(key());
        IHubFee(hub).crystallize(rounds);
        _name("snapshot_crystallize_two_remote");
        assertGt(_usdc(USDC_E, FEES), 0, "the performance fee was charged");
    }

    /// A payout to the owner, within the mark (no performance fee: a payout's fee is on its part above
    /// the mark, by hub facts alone), the management fee read on two remote reports.
    function test_gas_thePayout() public onForks {
        _world(false);
        _aMonthIn();
        on(Domains.HYPEREVM);
        core.setMargin(0, hc, 1_100e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        uint80[] memory rounds = _reports("");
        on(Domains.ETHEREUM);
        uint256 before = _usdc(USDC_E, OWNER());
        vm.prank(key());
        IHubFee(hub).payout(100e6);
        _name("payout");
        assertEq(_usdc(USDC_E, OWNER()) - before, 100e6, "paid to the owner's wallet");
    }

    // ── the stop and the unwind ──────────────────────────────────────────────────────────────────────

    /// The owner's wallet stops the strategy with HUB_GAS; the STOPs reach both legs; the AAVE leg, its
    /// pool beyond the band, cannot repay by itself and reports what it owes; the hub's step routes it a
    /// burn; `settled()` read with both remote reports stored.
    function test_gas_theStopAndTheUnwind() public onForks {
        _world(false);
        on(Domains.ETHEREUM);
        _assertColdCalls();
        vm.prank(OWNER());
        Kernel(payable(hub)).ownerStop{gas: HUB_GAS}();
        _name("stop_two_remote");
        assertLt(vm.lastCallGas().gasTotalUsed, 300_000, "the stop keeps most of HUB_GAS spare");
        _relay(); // both fast STOPs

        on(Domains.ARBITRUM);
        vm.mockCall(
            SWAP_POOL,
            abi.encodeWithSelector(IUniswapV3Pool.slot0.selector),
            abi.encode(uint160(4_295_128_740), int24(0), uint16(0), uint16(0), uint16(0), uint8(0), true)
        );
        vm.prank(STRANGER);
        IAaveLegUnwind(aave).unwindStep(0, 0);
        assertGt(IAaveLegUnwind(aave).owed(), 0, "the leg owes");
        IAaveLegUnwind(aave).report();
        vm.clearMockedCalls();
        on(Domains.HYPEREVM);
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(hc).unwindStep();
        IHyperliquidLegUnwind(hc).report();
        _relayOnly(Domains.ARBITRUM, Domains.ETHEREUM);
        _relayOnly(Domains.HYPEREVM, Domains.ETHEREUM);

        on(Domains.ETHEREUM);
        uint256[] memory before = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        vm.prank(STRANGER);
        IHubUnwind(hub).unwindStep();
        _name("unwind_step_route_remote");
        uint256[] memory afterStep = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        assertGt(afterStep.length, before.length, "a burn routed to the AAVE leg");

        Hub(hub).settled();
        _name("settled_view");
        assertLt(vm.lastCallGas().gasTotalUsed, 500_000, "settled() fits HUB_GAS");
    }

    // ── money added from empty ───────────────────────────────────────────────────────────────────────

    /// The creation's run paid out whole and ended, then the owner's wallet adds money from empty: a new
    /// run starts, told to both remote legs.
    function test_gas_addCapitalFromEmpty() public onForks {
        config = _config(2);
        on(Domains.ETHEREUM);
        hub = _create(config, 10_000e6);
        vm.prank(key());
        IHubFee(hub).payout(10_000e6);
        Hub(hub).endRun();
        (,, bool active) = Hub(hub).runState();
        assertFalse(active, "the creation's run ended");
        _fund(hub, 5_000e6);
        _name("add_capital_from_empty");
        (uint64 run,, bool again) = Hub(hub).runState();
        assertEq(run, 2);
        assertTrue(again);
    }
}
