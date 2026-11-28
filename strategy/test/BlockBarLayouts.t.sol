// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {GasLayoutWorld} from "./fixtures/GasLayoutWorld.sol";
import {MockERC20, MockToken, MockTransmitter as MockTransmitterView} from "./mocks/Mocks.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubFee, IHubUnwind, IHubValue} from "../src/interfaces/IHub.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {MAX_MEMBERS} from "../src/Types.sol";

/*
 * The gas bar over a strategy's whole life, for every layout of five members: the hub on Ethereum,
 * Arbitrum or HyperEVM with 0 to 4 legs beside it, the rest remote. Each call is the least gas limit a
 * transaction needs from cold (`GasBar`), held to half the smallest block of the chain it runs on:
 * - the creation: anyone's `createRemote` of each remote member, the owner's `create`, the creation's run
 *   relayed to a remote leg (`recordRun`);
 * - a valuation: the key's `snapshot`, each remote leg's report at `MAX_HOLDINGS` holdings delivered (four
 *   of them with no leg beside the hub), the key's `crystallize`;
 * - the stops: the escape hatch at the hub and at a leg (`stopStopped`), the owner's signed Stop at the
 *   hub through its kernel (every leg told), the hub's STOP delivered at a remote leg;
 * - the unwind: the hub's `unwindStep` (each remote leg owing, so each of its routes burns), a leg's
 *   `unwindStep` and `report` beside the hub, the report that settles, `finishIfSettled`, `payHome`;
 * - the local exit at a leg of each chain, `localExit` and `localExitToken`.
 * Every capped read spends its whole allowance. The world is the unit world: every figure is a MOCK's.
 * A hub on HyperEVM is measured too, and shown over the bar.
 */
/// forge-config: default.evm_version = "cancun"
/// forge-config: default.gas_limit = 9223372036854775807
contract BlockBarLayoutsTest is GasLayoutWorld {
    function test_hubOnEthereum_0Beside() public {
        _life(Domains.ETHEREUM, 0);
    }

    function test_hubOnEthereum_1Beside() public {
        _life(Domains.ETHEREUM, 1);
    }

    function test_hubOnEthereum_2Beside() public {
        _life(Domains.ETHEREUM, 2);
    }

    function test_hubOnEthereum_3Beside() public {
        _life(Domains.ETHEREUM, 3);
    }

    function test_hubOnEthereum_4Beside() public {
        _life(Domains.ETHEREUM, 4);
    }

    function test_hubOnArbitrum_0Beside() public {
        _life(Domains.ARBITRUM, 0);
    }

    function test_hubOnArbitrum_1Beside() public {
        _life(Domains.ARBITRUM, 1);
    }

    function test_hubOnArbitrum_2Beside() public {
        _life(Domains.ARBITRUM, 2);
    }

    function test_hubOnArbitrum_3Beside() public {
        _life(Domains.ARBITRUM, 3);
    }

    function test_hubOnArbitrum_4Beside() public {
        _life(Domains.ARBITRUM, 4);
    }

    /// A hub on HyperEVM, each layout: measured, its figures over the bar recorded rather than failing,
    /// and at least one of them over it: a kind with its hub on HyperEVM is not listed.
    function test_hubOnHyperEvm_0Beside_isOverTheBar() public {
        _overTheBar(0);
    }

    function test_hubOnHyperEvm_1Beside_isOverTheBar() public {
        _overTheBar(1);
    }

    function test_hubOnHyperEvm_2Beside_isOverTheBar() public {
        _overTheBar(2);
    }

    function test_hubOnHyperEvm_3Beside_isOverTheBar() public {
        _overTheBar(3);
    }

    function test_hubOnHyperEvm_4Beside_isOverTheBar() public {
        _overTheBar(4);
    }

    function _overTheBar(uint8 beside) internal {
        recordOnly = true;
        _life(Domains.HYPEREVM, beside);
        for (uint256 i; i < overBar.length; ++i) {
            emit log_named_string("over the bar", overBar[i]);
        }
        assertGt(overBar.length, 0, "a hub on HyperEVM over the bar");
    }

    // ── one life ─────────────────────────────────────────────────────────────────────────────────────

    function _life(uint32 hubD, uint8 beside) internal {
        Layout memory l = _make(hubD, beside);
        _valuation(l);
        uint256 running = vm.snapshotState();
        _hatch(l);
        vm.revertToState(running);
        _ownerStop(l);
        _unwind(l);
        _localExits(l);
    }

    /// A day on, every price fresh: the key's snapshot, each remote leg's report at `MAX_HOLDINGS`
    /// holdings observed 90 seconds after it and delivered, then the key's crystallize.
    function _valuation(Layout memory l) internal {
        on(l.hubDomain);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7_200);
        _prices();
        address hub = l.members[0];
        _need("bar", _name(l, "snapshot"), _key(), hub, abi.encodeCall(IHubValue.snapshot, ()), 0);
        uint64 start = uint64(vm.getBlockTimestamp());
        vm.warp(start + 120);
        vm.roll(vm.getBlockNumber() + 10);
        Standing memory running;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] == l.hubDomain) continue;
            uint256 item = _sendReport(l, i, 1, start + 90, running);
            _deliver(l, item, string.concat("receive_report_", vm.toString(i)));
        }
        uint80[] memory rounds = new uint80[](1);
        (rounds[0],,,,) = ethUsd.latestRoundData();
        _need("bar", _name(l, "crystallize"), _key(), hub, abi.encodeCall(IHubFee.crystallize, (rounds)), 0);
    }

    /// DLTX gone: the hatch at the hub (every leg told), then at the first remote leg of each chain.
    function _hatch(Layout memory l) internal {
        reg.setStopped(GROUP, true);
        on(l.hubDomain);
        _need("bar", _name(l, "hub_stop_stopped"), STRANGER, l.members[0], abi.encodeCall(IHubUnwind.stopStopped, ()), 0);
        bool[3] memory seen;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            uint256 slot = _slot(l.domains[i]);
            if (l.domains[i] == l.hubDomain || seen[slot]) continue;
            seen[slot] = true;
            on(l.domains[i]);
            _need("bar", _name(l, "leg_stop_stopped"), STRANGER, l.members[i], abi.encodeCall(MemberBase.stopStopped, ()), 0);
            _readsRefusedGoOn("leg_stop_stopped");
        }
        on(l.hubDomain);
    }

    /// The owner's signed Stop of the hub, relayed by anyone to its kernel: every leg told, those beside it
    /// by a call, the others by Circle; then the STOP delivered at the first remote leg of each chain, the
    /// others' delivered too.
    function _ownerStop(Layout memory l) internal {
        on(l.hubDomain);
        KernelMessages.Stop memory s = _stopFor(l.members[0], l.hubDomain);
        bytes memory data = abi.encodeCall(Kernel.ownerStopSigned, (s, _stopSig(s, OWNER_PK)));
        uint256 first = _items();
        _need("bar", _name(l, "owner_stop_signed"), STRANGER, l.members[0], data, 0);
        uint256 last = _items();
        bool[3] memory seen;
        for (uint256 it = first; it < last; ++it) {
            uint32 d = _itemDomain(it);
            if (seen[_slot(d)]) {
                relayAt(it);
                continue;
            }
            seen[_slot(d)] = true;
            _deliver(l, it, "bridged_stop");
        }
    }

    /// The unwind: each remote leg reports it owes 1,000 USDC, the hub's step routes each of them a burn
    /// and settles the rest; each leg type beside the hub steps and reports; then each remote leg reports
    /// itself settled (the last delivery measured), anyone's `finishIfSettled`, and `payHome` for a late
    /// arrival.
    function _unwind(Layout memory l) internal {
        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        vm.roll(vm.getBlockNumber() + 50);
        Standing memory owing = Standing(true, false, 1_000e6);
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] == l.hubDomain) continue;
            relayAt(_sendReport(l, i, 2, uint64(vm.getBlockTimestamp()), owing));
        }
        on(l.hubDomain);
        _need("bar", _name(l, "hub_unwind_step"), STRANGER, l.members[0], abi.encodeCall(IHubUnwind.unwindStep, ()), 0);
        _legsStep(l);
        Standing memory done = Standing(true, true, 0);
        uint256 lastItem;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] == l.hubDomain) continue;
            if (lastItem != 0) relayAt(lastItem);
            lastItem = _sendReport(l, i, 3, uint64(vm.getBlockTimestamp()), done);
        }
        if (lastItem != 0) _deliver(l, lastItem, "receive_report_settles");
        on(l.hubDomain);
        _need("bar", _name(l, "finish_if_settled"), STRANGER, l.members[0], abi.encodeCall(IHubUnwind.finishIfSettled, ()), 0);
        (,, bool runActive,, bool unwinding,,) = MemberBase(l.members[0]).control();
        assertFalse(runActive || unwinding, "the strategy settled and its run ended");
        MockERC20(_usdcOf(l.hubDomain)).mint(l.members[0], 50e6);
        _need("bar", _name(l, "pay_home"), STRANGER, l.members[0], abi.encodeCall(IHubUnwind.payHome, ()), 0);
    }

    /// Each leg beside the hub steps its unwind (the first of its type measured) and the first reports.
    function _legsStep(Layout memory l) internal {
        bool measured;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] != l.hubDomain) continue;
            bytes memory step = l.hubDomain == Domains.HYPEREVM
                ? abi.encodeCall(IHyperliquidLegUnwind.unwindStep, ())
                : abi.encodeCall(IAaveLegUnwind.unwindStep, (0, 0));
            if (measured) {
                _send(STRANGER, l.members[i], step, 0, REFERENCE_GAS, true);
                continue;
            }
            measured = true;
            _need("bar", _name(l, "leg_unwind_step"), STRANGER, l.members[i], step, 0);
            _readsRefusedGoOn("leg_unwind_step");
            _need("bar", _name(l, "leg_report"), STRANGER, l.members[i], abi.encodeWithSignature("report()"), 0);
            _readsRefusedFailClosed("leg_report", HyperCore.PrecompileFailed.selector);
        }
    }

    /// DLTX gone: the local exit at the first leg of each chain, every balance it pays or sends held, then
    /// one named token.
    function _localExits(Layout memory l) internal {
        reg.setStopped(GROUP, true);
        bool[3] memory seen;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            uint256 slot = _slot(l.domains[i]);
            if (seen[slot]) continue;
            seen[slot] = true;
            on(l.domains[i]);
            address leg = l.members[i];
            (,,, bool revoked,,,) = MemberBase(leg).control();
            if (!revoked) _ownerStopSigned(leg, l.domains[i]);
            vm.roll(vm.getBlockNumber() + 20);
            bytes memory exit;
            if (l.domains[i] == Domains.HYPEREVM) {
                _hyperCoreBalances(leg);
                exit = abi.encodeCall(HyperliquidLegMargin.localExit, ());
            } else {
                _aaveBalances(leg, l.domains[i]);
                exit = abi.encodeCall(AaveV3LegUnwindResidue.localExit, ());
            }
            _need("bar", _name(l, "local_exit"), STRANGER, leg, exit, 0);
            _readsRefusedFailClosed("local_exit", MemberState.NotAllowed.selector);
            vm.roll(vm.getBlockNumber() + 20);
            core.setL1Block(core.l1Block() + 300);
            MockToken gift = new MockToken(18);
            gift.mint(leg, 1e18);
            _need("bar", _name(l, "local_exit_token"), STRANGER, leg, abi.encodeCall(LegOwner.localExitToken, (address(gift))), 0);
            _readsRefusedFailClosed("local_exit_token", MemberState.NotAllowed.selector);
        }
    }

    /// Every balance the Hyperliquid leg's local exit pays or sends: HyperEVM USDC and HYPE, DEX 0's
    /// margin and five spot balances; HyperCore's clock past every window.
    function _hyperCoreBalances(address leg) internal {
        core.setMargin(0, leg, 0, 0, 0);
        core.setWithdrawable(leg, 900e6);
        core.setSpot(leg, 0, 900e8);
        core.setSpot(leg, 150, 50e8);
        core.setSpot(leg, 235, 50e8);
        core.setSpot(leg, 268, 50e8);
        core.setSpot(leg, 360, 50e8);
        MockERC20(USDC_HYPEREVM).mint(leg, 500e6);
        vm.deal(leg, 1 ether);
        core.setL1Block(core.l1Block() + 300);
    }

    /// Every token the AAVE leg's local exit pays: USDC, aUSDC, WETH and aWETH, and on Arbitrum the reward
    /// pair.
    function _aaveBalances(address leg, uint32 d) internal {
        bool onArb = d == Domains.ARBITRUM;
        MockERC20(_usdcOf(d)).mint(leg, 100e6);
        (onArb ? arbm.aUsdc : eth.aUsdc).mint(leg, 100e6);
        (onArb ? arbm.weth : eth.weth).mint(leg, 1e18);
        (onArb ? arbm.aWeth : eth.aWeth).mint(leg, 1e18);
        if (onArb) {
            arb.mint(leg, 1e18);
            aArb.mint(leg, 1e18);
        }
    }

    // ── Circle's outbox ──────────────────────────────────────────────────────────────────────────────

    function _items() internal view returns (uint256) {
        return MockTransmitterView(TRANSMITTER).itemCount();
    }

    function _itemDomain(uint256 it) internal view returns (uint32) {
        return MockTransmitterView(TRANSMITTER).item(it).destinationDomain;
    }

    function _slot(uint32 d) internal pure returns (uint256) {
        return d == Domains.ETHEREUM ? 0 : d == Domains.ARBITRUM ? 1 : 2;
    }
}

