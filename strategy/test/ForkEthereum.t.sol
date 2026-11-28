// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ITransmitterFork} from "./fixtures/ForkCircle.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {Hub} from "../src/Hub.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IBuilder} from "../src/builder/IBuilder.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IAavePool} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Registry} from "../src/registry/Registry.sol";
import {MemberTypes, PricePin, StopBy, StrategyConfig} from "../src/Types.sol";

interface IFeedFork {
    function description() external view returns (string memory);
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/*
 * The hub's side of the strategy block on an Ethereum fork: the contracts deployed through the real
 * deterministic deployer, the hub's price pins against the real Chainlink feeds, the owner's wallet
 * creating and funding a hub in one transaction whose run reaches both remote legs through Circle's real
 * MessageTransmitterV2, the owner's signed Stop with two remote legs to tell, and the hub's burn to
 * its Arbitrum leg through the real TokenMessengerV2. Skipped without MAINNET_RPC_URL or when its node
 * does not answer.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkEthereumTest is ForkWorld {
    bytes32 internal constant HUB_STOPPED = keccak256("HubStopped(uint64,uint8)");
    uint256 internal constant HUB_GAS = 500_000;

    bool internal live;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    // ── the deployment ───────────────────────────────────────────────────────────────────────────────

    /// The kernel, the registry and the builder through the canonical deterministic deployer, the builder
    /// pinning the registry and naming no kernel; Ethereum's logics, each AAVE family leg's code carrying what its
    /// real pool answered; a strategy's kind, profile and releases listed on the registry.
    function test_ethereum_theContractsDeployThroughTheDeterministicDeployer() public onFork {
        assertEq(Chains.DEPLOYER.codehash, keccak256(Chains.DEPLOYER_RUNTIME), "the canonical deterministic deployer");
        assertGt(kernel.code.length, 0);
        assertGt(registry.code.length, 0);
        assertGt(builder.code.length, 0);
        assertEq(Builder(builder).REGISTRY(), registry);
        vm.expectRevert(IBuilder.NoKernel.selector);
        Builder(builder).proxyImplementation();
        assertEq(Registry(registry).admin(), ADMIN);
        assertEq(Registry(registry).executionKey(GROUP), key());
        assertEq(Registry(registry).feeAddress(), FEES);
        assertFalse(Registry(registry).stopped(GROUP), "the group's key just set");
        assertEq(
            AaveV3LegState(logicOf[MemberTypes.AAVE_V3_ETHEREUM]).DEPLOYMENT(),
            keccak256(abi.encode(Chains.aaveEthereum(_receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM))))
        );
        assertEq(
            AaveV3LegState(logicOf[MemberTypes.SPARK_ETHEREUM]).DEPLOYMENT(),
            keccak256(abi.encode(Chains.sparkEthereum(_receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM))))
        );
        StrategyConfig memory c = _config(1);
        assertTrue(Registry(registry).isOpen(c.kind));
        assertTrue(Registry(registry).isOpen(c.profile));
        bytes32 release = Registry(registry).newest(Builder(builder).lineOf(c.kind, 0));
        (uint32 n, address logic, bytes32 h) =
            abi.decode(Registry(registry).entry(release).data, (uint32, address, bytes32));
        assertEq(n, 1);
        assertEq(logic, logicOf[MemberTypes.HUB]);
        assertEq(h, logic.codehash);
        assertEq(Registry(registry).newest(Builder(builder).lineOf(c.kind, 1)), bytes32(0), "Arbitrum's line not here");
        assertEq(ITransmitterFork(TRANSMITTER).localDomain(), Domains.ETHEREUM);
    }

    /// Each launch profile's hub pins are the Chainlink feeds they name, 8 decimals, each answering a
    /// positive price within its pin's age at the pinned block.
    function test_ethereum_hubPinsAreTheFeedsTheyClaim() public onFork {
        PricePin[2] memory btc = Chains.btcPins();
        PricePin[3] memory pins = [Chains.ethPin(), btc[0], btc[1]];
        for (uint256 j; j < pins.length; ++j) {
            address feed = pins[j].feed;
            address base = pins[j].baseFeed;
            string memory d = IFeedFork(feed).description();
            if (base == address(0)) {
                assertTrue(_eq(d, "ETH / USD") || _eq(d, "BTC / USD"), d);
            } else {
                assertEq(d, "WBTC / BTC");
                assertEq(IFeedFork(base).description(), "BTC / USD");
                _fresh(base, pins[j].maxAge);
            }
            _fresh(feed, pins[j].maxAge);
        }
        assertEq(IFeedFork(pins[0].feed).description(), "ETH / USD", "the ETH profile's pin");
    }

    /// Ethereum's AAVE V3 pool answers `getVirtualUnderlyingBalance`, which the family leg's constructor
    /// requires of the pool it is deployed for: what each reserve holds for withdrawals.
    function test_ethereum_theAavePoolAnswersVirtualBalances() public onFork {
        IAavePool pool = IAavePool(Chains.AAVE_ETHEREUM);
        uint256 usdc = pool.getVirtualUnderlyingBalance(USDC_E);
        uint256 weth = pool.getVirtualUnderlyingBalance(Chains.WETH_ETHEREUM);
        emit log_named_uint("Ethereum AAVE virtual USDC", usdc);
        emit log_named_uint("Ethereum AAVE virtual WETH", weth);
        assertGt(usdc, 1_000_000e6);
        assertGt(weth, 1_000e18);
        assertLe(usdc, _usdc(USDC_E, pool.getReserveData(USDC_E).aTokenAddress));
        assertEq(pool.getVirtualUnderlyingBalance(address(0xDEAD)), 0);
    }

    function _fresh(address feed, uint32 maxAge) internal view {
        assertEq(IFeedFork(feed).decimals(), 8);
        (, int256 answer,, uint256 updatedAt,) = IFeedFork(feed).latestRoundData();
        assertGt(answer, 0);
        assertLe(block.timestamp - updatedAt, maxAge, "fresh within the pin's age");
    }

    function _eq(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    // ── the owner's strategy ─────────────────────────────────────────────────────────────────────────

    /// The owner's wallet creates the hub and funds it in one transaction: its run 1 starts, no message
    /// sent (each leg learns its run from the owner's signed run); more money is added later from the
    /// same wallet, in the same run.
    function test_ethereum_anOwnerCreatesAndFundsAHubInOneTransaction() public onFork {
        StrategyConfig memory c = _config(1);
        (address hubAt, address aave, address hc) = _membersOf(c);
        _capture();
        address hub = _create(c, 10_000e6);
        assertEq(hub, hubAt);
        assertGt(hub.code.length, 0);
        assertEq(aave.code.length, 0, "the legs are made on their own chains");
        address[] memory m = Hub(hub).members();
        assertEq(m.length, 3);
        assertEq(m[1], aave);
        assertEq(m[2], hc);
        (address owner,,,,,) = Hub(hub).memberInfo();
        assertEq(owner, OWNER());
        assertEq(Kernel(payable(hub)).owner(), OWNER());
        assertEq(_usdc(USDC_E, hub), 10_000e6);
        (, uint256 booked,) = Hub(hub).books();
        assertEq(booked, 10_000e6, "the amount booked as capital");
        (uint64 epoch, uint64 group, bool active) = Hub(hub).runState();
        assertEq(epoch, 1);
        assertEq(group, GROUP);
        assertTrue(active);

        assertEq(_pending(Domains.ETHEREUM, type(uint32).max).length, 0, "no message: the owner tells the legs");

        _fund(hub, 2_000e6);
        assertEq(_usdc(USDC_E, hub), 12_000e6);
        (, booked,) = Hub(hub).books();
        assertEq(booked, 12_000e6);
        (epoch,,) = Hub(hub).runState();
        assertEq(epoch, 1, "the same run");
        assertEq(_pending(Domains.ETHEREUM, type(uint32).max).length, 0, "no new message");
    }

    /// The owner's signed Stop, relayed by a stranger with HUB_GAS: the stop, its unwind's start and both
    /// fast STOP messages through Circle's real transmitter fit.
    function test_ethereum_theSignedStopWithTwoRemoteLegsFitsHubGas() public onFork {
        StrategyConfig memory c = _config(1);
        address hub = _create(c, 10_000e6);
        _capture();
        KernelMessages.Stop memory e;
        e.items = new KernelMessages.StopItem[](1);
        e.items[0] = KernelMessages.StopItem(1, hub, 1, 0, 0);
        e.deadline = vm.getBlockTimestamp() + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY_A, OwnerSig.digest(KernelMessages.hash(e)));
        vm.prank(STRANGER);
        Kernel(payable(hub)).ownerStopSigned{gas: HUB_GAS}(e, abi.encodePacked(r, s, v));
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("ownerStopSigned at the hub, two remote legs, the real transmitter: gas", used);
        Vm.Log[] memory logs = _capture();
        assertEq(_count(logs, hub, HUB_STOPPED), 1);
        (, bool revoked, bool unwinding) = _control(hub);
        assertTrue(revoked && unwinding, "the hub stopped");
        (,,,, uint8 stopBy, uint8 pending) = IHubUnwind(hub).unwindState();
        assertEq(stopBy, StopBy.OWNER);
        assertEq(pending, 0, "both legs told");
        uint256[] memory stops = _pending(Domains.ETHEREUM, type(uint32).max);
        assertEq(stops.length, 2, "the two STOPs, and no RUN: a leg learns its run from the owner");
        for (uint256 i = 0; i < 2; ++i) {
            bytes memory m = outbox[stops[i]].message;
            assertEq(_minFinality(m), 1000, "fast");
            assertEq(_bodyOf(m), StrategyMessages.stop(1, 1, 1));
        }
    }

    /// The hub's first send to its Arbitrum leg, once that leg's READY arrived through the real
    /// transmitter: a standard CCTP V2 burn by the real TokenMessengerV2, minted only to the leg and only
    /// completed by it, counted as sent.
    function test_ethereum_theHubBurnsToArbitrum() public onFork {
        StrategyConfig memory c = _config(1);
        (, address aave,) = _membersOf(c);
        address hub = _create(c, 10_000e6);
        vm.prank(key());
        vm.expectRevert(bytes4(keccak256("NotReady()")));
        Hub(hub).send(0, 4_000e6, false, 0);

        _readyFrom(Domains.ARBITRUM, aave, hub);
        assertTrue(Hub(hub).ready(0), "the AAVE leg's READY arrived");
        assertFalse(Hub(hub).ready(1));
        uint256 supply = _supply();
        _capture();
        vm.prank(key());
        Hub(hub).send(0, 4_000e6, false, 0);
        assertEq(_usdc(USDC_E, hub), 6_000e6);
        assertEq(_supply(), supply - 4_000e6, "burned on Ethereum");
        (uint256[4] memory sentTo,,) = Hub(hub).counters();
        assertEq(sentTo[0], 4_000e6);

        uint256[] memory burns = _pending(Domains.ETHEREUM, Domains.ARBITRUM);
        assertEq(burns.length, 1, "the burn alone: no RUN is bridged");
        bytes memory b = outbox[burns[0]].message;
        assertTrue(_isBurn(b));
        assertEq(_callerOf(b), aave, "only the leg completes the mint");
        assertEq(_minFinality(b), 2000, "standard");
        (address mintRecipient, uint256 amount, address from, uint256 maxFee) = _burnOf(b);
        assertEq(mintRecipient, aave);
        assertEq(amount, 4_000e6);
        assertEq(from, hub);
        assertEq(maxFee, 0, "Circle's standard transfer: no fee on Ethereum");
        assertEq(address(uint160(uint256(_word32(b, HEADER + 4)))), USDC_E, "Ethereum's USDC burned");
    }

    function _supply() internal view returns (uint256) {
        (bool ok, bytes memory out) = USDC_E.staticcall(abi.encodeWithSignature("totalSupply()"));
        require(ok);
        return abi.decode(out, (uint256));
    }
}

/*
 * The owner's stop on Ethereum's fork: the owner's wallet created and funded the hub in `setUp`; its stop,
 * cold, with two remote legs, sends two fast messages through Circle's real transmitter. The figure is
 * the call's own frame (`_assertColdCalls`).
 */
/// forge-config: default.evm_version = "cancun"
contract ForkEthereumStopGasTest is ForkWorld {
    uint256 internal constant HUB_GAS = 500_000;

    bool internal live;
    address internal hub;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        hub = _create(_config(7), 10_000e6);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// The hub's own frame at HUB_GAS, cold: measured, and under it with the margin it had on the fork
    /// (a regression fails here first).
    function test_ethereum_stopGasMeasured() public onFork {
        _assertColdCalls();
        vm.prank(OWNER());
        Kernel(payable(hub)).ownerStop{gas: HUB_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("the owner's Stop at the hub, two remote legs, the real transmitter, cold: gas", used);
        (, bool revoked, bool unwinding) = _control(hub);
        assertTrue(revoked && unwinding);
        (,,,,, uint8 pending) = IHubUnwind(hub).unwindState();
        assertEq(pending, 0);
        assertLt(used, 300_000, "the stop keeps 200,000 of HUB_GAS spare");
    }
}

/*
 * Circle's real `sendMessage` on Ethereum against the gas a member hands it when a message is tried
 * rather than required (NOTIFY_GAS = 100,000), cold: a STOP body (a RUN's is as long).
 */
/// forge-config: default.evm_version = "cancun"
contract ForkEthereumSendMessageGasTest is ForkWorld {
    uint256 internal constant NOTIFY_GAS = 100_000;

    bool internal live;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_ethereum_circlesSendMessageFitsNotifyGasTwice() public onFork {
        bytes32 to = bytes32(uint256(uint160(address(0xA7B))));
        _assertColdCalls();
        ITransmitterFork(TRANSMITTER).sendMessage{gas: NOTIFY_GAS}(
            Domains.ARBITRUM, to, bytes32(0), 1000, StrategyMessages.stop(1, 1, 1)
        );
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("Ethereum sendMessage (STOP body), cold: gas", used);
        assertLe(used * 2, NOTIFY_GAS, "NOTIFY_GAS is at least twice Circle's send, cold");
    }
}
