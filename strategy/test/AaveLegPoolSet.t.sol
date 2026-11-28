// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockSwapPool} from "./mocks/MockAave.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {Hub} from "../src/Hub.sol";
import {MemberState} from "../src/MemberState.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {Domains, lossInWindow} from "./Helpers.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {AaveLegParams} from "../src/Types.sol";

/*
 * The AAVE V3 leg's pool set: the owner's signed pools, each sale on the one its index names, every
 * bound held on that pool, the callback only from the pool of the sale under way and only once, the
 * receiver routed at that pool's fee tier, and the permissionless unwind on the set's first pool alone.
 * The leg here runs beside its hub on Ethereum, where WETH is every WETH / USDC pool's token0.
 */
contract AaveLegPoolSetTest is AaveWorld {
    Hub internal hub2;
    AaveV3Leg internal leg2; // the set: the 0.05 % pool, then the 0.3 % pool

    function setUp() public override {
        super.setUp();
        (hub2, leg2) = _pairOnEthereum(
            "two pools", abi.encode(AaveLegParams(1.2e18, 100, 100, 10, poolsOf(eth.pool, eth.pool3), 0, 0))
        );
        assertTrue(address(eth.weth) < USDC_ETHEREUM, "WETH is token0");
    }

    function m(AaveV3Leg l) internal pure returns (AaveV3LegMarket) {
        return AaveV3LegMarket(address(l));
    }

    function _wethIn(MockSwapPool p) internal view returns (uint256) {
        return eth.weth.balanceOf(address(p));
    }

    // ── the set and its index ────────────────────────────────────────────────────────────────────────

    function test_theSetIsReadFromTheChain() public view {
        (address[] memory pools, uint24[] memory fees) = AaveV3LegReadings(address(leg2)).poolSet();
        assertEq(pools.length, 2);
        assertEq(pools[0], address(eth.pool));
        assertEq(pools[1], address(eth.pool3));
        assertEq(fees[0], 500);
        assertEq(fees[1], 3000);
    }

    /// An index past the set is refused, for a sale and for the receiver's repay alike.
    function test_anIndexOutOfRangeIsRefused() public {
        _run(hubE);
        eth.weth.mint(address(legE), 1e18);
        vm.startPrank(_key());
        legE.supply(0.5e18);
        IAaveLegUnwind(address(legE)).borrow(100e6);
        vm.expectRevert(AaveV3LegState.NoPool.selector);
        m(legE).swap(1, true, 0.1e18, 0);
        vm.expectRevert(AaveV3LegState.NoPool.selector);
        m(legE).swap(type(uint8).max, true, 0.1e18, 0);
        vm.expectRevert(AaveV3LegState.NoPool.selector);
        m(legE).repayWithCollateral(1, 50e6, 0.03e18);
        // the two-pool leg takes index 1, not 2
        vm.stopPrank();
        _run(hub2);
        eth.weth.mint(address(leg2), 1e18);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.NoPool.selector);
        m(leg2).swap(2, true, 0.1e18, 0);
        vm.prank(_key());
        m(leg2).swap(1, true, 0.1e18, 0);
    }

    /// Each sale runs on the pool its index names, and only there.
    function test_eachSaleRunsOnTheIndexedPool() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 2e18);
        uint256 before0 = _wethIn(eth.pool);
        uint256 before1 = _wethIn(eth.pool3);
        vm.prank(_key());
        assertEq(m(leg2).swap(1, true, 1e18, 0), 2_500e6);
        assertEq(_wethIn(eth.pool3), before1 + 1e18, "paid to the 0.3 % pool");
        assertEq(_wethIn(eth.pool), before0, "nothing to the other");
        vm.prank(_key());
        m(leg2).swap(0, true, 1e18, 0);
        assertEq(_wethIn(eth.pool), before0 + 1e18);
        assertEq(_wethIn(eth.pool3), before1 + 1e18);
        // and the other way, USDC for WETH on the second
        vm.prank(_key());
        assertEq(m(leg2).swap(1, false, 2_500e6, 0), 1e18);
        assertFalse(eth.pool3.lastZeroForOne());
    }

    /// The oracle's freshness, the output floor against the reference, a caller's own minimum and the
    /// 24-hour loss budget, all on the second pool while the first stands at AAVE's price.
    function test_theBoundsBiteOnTheSecondPool() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 3e18);
        // 1.5 % under AAVE's price on the 0.3 % pool alone: beyond the signed 1 % bound there
        _atOracle(eth, eth.pool3, 150);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        m(leg2).swap(1, true, 1e18, 0);
        vm.prank(_key());
        m(leg2).swap(0, true, 1e18, 0); // the first at AAVE's price
        // 0.5 % under: within the bound, the loss counted at AAVE's price
        _atOracle(eth, eth.pool3, 50);
        vm.prank(_key());
        m(leg2).swap(1, true, 1e18, 0);
        assertEq(lossInWindow(address(leg2)), 12.5e8);
        // a caller's minimum tightens the bound, never loosens it
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        m(leg2).swap(1, true, 0.5e18, 1_245e6);
        // AAVE's source silent past its heartbeat: the sale waits, on either pool
        vm.warp(vm.getBlockTimestamp() + 26 hours);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        m(leg2).swap(1, true, 0.5e18, 0);
        _prices();
        // the budget: a leg allowing 0.1 % a day, its second pool 0.3 % under
        (Hub tightHub, AaveV3Leg tight) = _pairOnEthereum(
            "tight two pools", abi.encode(AaveLegParams(1.2e18, 100, 10, 10, poolsOf(eth.pool, eth.pool3), 0, 0))
        );
        _run(tightHub);
        eth.weth.mint(address(tight), 2e18);
        _atOracle(eth, eth.pool3, 30);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.OverBudget.selector);
        m(tight).swap(1, true, 1e18, 0);
        vm.prank(_key());
        m(tight).swap(0, true, 1e18, 0); // the first pool at AAVE's price loses nothing
    }

    /// The receiver routes through the selected entry's fee tier; its bound and health checks stand.
    function test_theRepayRoutesAtTheSelectedPoolsFee() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 1e18);
        vm.startPrank(_key());
        leg2.supply(1e18);
        IAaveLegUnwind(address(leg2)).borrow(1_000e6);
        m(leg2).repayWithCollateral(1, 100e6, 0.0404e18);
        assertEq(eth.aave.lastPoolFee(), 3000);
        m(leg2).repayWithCollateral(0, 100e6, 0.0404e18);
        assertEq(eth.aave.lastPoolFee(), 500);
        vm.expectRevert(AaveV3LegState.AboveBound.selector);
        m(leg2).repayWithCollateral(1, 100e6, 0.0405e18);
        vm.stopPrank();
    }

    // ── the callback ─────────────────────────────────────────────────────────────────────────────────

    /// During a sale on the first pool, the second (in the set too) calling back is refused, and the
    /// whole sale with it.
    function test_aCallbackFromAnotherPoolOfTheSetIsRefused() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 1e18);
        eth.pool.setHook(address(eth.pool3), abi.encodeCall(MockSwapPool.poke, (address(leg2), int256(1e18), int256(-1))));
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        m(leg2).swap(0, true, 1e18, 0);
        // the same sale without the stranger's call goes through
        eth.pool.setHook(address(0), "");
        vm.prank(_key());
        m(leg2).swap(0, true, 1e18, 0);
    }

    /// The pool of the sale under way is paid once, at most the sale's input, only in the token its
    /// direction pays; after the sale nothing calls back.
    function test_theActivePoolIsPaidOnceAndNoMore() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 3e18);
        // a second callback from the active pool itself
        eth.pool3.setHook(address(eth.pool3), abi.encodeCall(MockSwapPool.poke, (address(leg2), int256(1e18), int256(0))));
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        m(leg2).swap(1, true, 1e18, 0);
        // more than the input
        eth.pool3.setHook(address(eth.pool3), abi.encodeCall(MockSwapPool.poke, (address(leg2), int256(1e18 + 1), int256(0))));
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        m(leg2).swap(1, true, 1e18, 0);
        // the token the direction does not pay (USDC, token1, on a sale of WETH)
        eth.pool3.setHook(address(eth.pool3), abi.encodeCall(MockSwapPool.poke, (address(leg2), int256(-1), int256(1e6))));
        vm.prank(_key());
        vm.expectRevert(MemberState.NotAllowed.selector);
        m(leg2).swap(1, true, 1e18, 0);
        eth.pool3.setHook(address(0), "");
        vm.prank(_key());
        m(leg2).swap(1, true, 1e18, 0);
        // after the sale, neither pool may call back
        vm.prank(address(eth.pool3));
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg2.uniswapV3SwapCallback(1, 0, "");
        vm.prank(address(eth.pool));
        vm.expectRevert(MemberState.NotAllowed.selector);
        leg2.uniswapV3SwapCallback(1, 0, "");
    }

    // ── a swap that fills nothing ────────────────────────────────────────────────────────────────────

    /// A pool with no liquidity inside the limit calls back owed (0, 0): nothing is paid and the swap
    /// returns, so each caller's own rule decides. The key's sale falls short of its floor, the unwind's
    /// sale is a failed part (`ZeroAmount`, never an authorisation refusal), and the reward's open sale
    /// sells nothing without reverting.
    function test_aSwapThatFillsNothingIsOwedNothing() public {
        _run(hub2);
        eth.weth.mint(address(leg2), 1e18);
        eth.pool3.setZeroFill(true);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        m(leg2).swap(1, true, 1e18, 0);
        // the unwind's sale, on the first pool
        eth.pool.setZeroFill(true);
        vm.prank(OWNER);
        _ownerStop(address(hub2));
        vm.recordLogs();
        vm.prank(STRANGER);
        IAaveLegUnwind(address(leg2)).unwindStep(0, 0);
        assertTrue(_failedWith(vm.getRecordedLogs(), 6, MemberState.ZeroAmount.selector), "no liquidity, said so");
        assertEq(eth.weth.balanceOf(address(leg2)), 1e18, "nothing sold");
        // the reward's open sale on Arbitrum, legA stopped: nothing sold, nothing reverted
        _run(hubA);
        vm.prank(OWNER);
        _ownerStop(address(hubA));
        relayAll();
        on(Domains.ARBITRUM);
        arb.mint(address(legA), 10e18);
        arbPool.setZeroFill(true);
        vm.expectEmit(address(legA));
        emit AaveV3LegState.RewardSwapped(0, 0, 0);
        vm.prank(STRANGER);
        AaveV3LegRewards(address(legA)).swapReward(type(uint256).max, 0);
        assertEq(arb.balanceOf(address(legA)), 10e18);
        on(Domains.ETHEREUM);
    }

    // ── the unwind ───────────────────────────────────────────────────────────────────────────────────

    /// The unwind sells only on the set's first pool, its band the reference less min(50, the bound − that
    /// pool's fee): with the 0.3 % pool first and a 60 bp bound, 30 bp. The 0.05 % pool, second, beside
    /// it at AAVE's price, is never used, and no caller can choose it.
    function test_theUnwindUsesTheFirstPoolAndItsBand() public {
        (Hub h, AaveV3Leg l) = _pairOnEthereum(
            "first the 0.3 %", abi.encode(AaveLegParams(1.2e18, 60, 100, 10, poolsOf(eth.pool3, eth.pool), 0, 0))
        );
        _run(h);
        eth.weth.mint(address(l), 1e18);
        vm.prank(_key());
        l.supply(1e18);
        vm.prank(OWNER);
        _ownerStop(address(h));
        uint256 before0 = _wethIn(eth.pool);
        uint256 before1 = _wethIn(eth.pool3);
        // the first pool 40 bp under: beyond its 30 bp band, so nothing is sold
        _atOracle(eth, eth.pool3, 40);
        vm.recordLogs();
        vm.prank(STRANGER);
        IAaveLegUnwind(address(l)).unwindStep(0, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_failedWith(logs, 6, AaveV3LegState.PoolOffOracle.selector), "the sale waits");
        assertEq(eth.weth.balanceOf(address(l)), 1e18, "withdrawn, unsold");
        assertEq(_wethIn(eth.pool), before0, "never on the second pool");
        // 20 bp under: inside the band, sold there at its limit
        _atOracle(eth, eth.pool3, 20);
        vm.prank(STRANGER);
        IAaveLegUnwind(address(l)).unwindStep(0, 0);
        assertEq(eth.weth.balanceOf(address(l)), 0);
        assertEq(_wethIn(eth.pool3), before1 + 1e18, "sold on the first pool");
        assertEq(_wethIn(eth.pool), before0);
        uint160 limit = eth.pool3.lastLimit();
        assertTrue(limit > _limit(eth, ETH_PRICE, 31) && limit < _limit(eth, ETH_PRICE, 29), "the first pool's band");
    }

    function _failedWith(Vm.Log[] memory logs, uint8 part, bytes4 why) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != AaveV3LegState.UnwindPartFailed.selector) continue;
            (uint8 p, bytes memory reason) = abi.decode(logs[i].data, (uint8, bytes));
            if (p == part && bytes4(reason) == why) return true;
        }
        return false;
    }

    // ── the owner's alone ────────────────────────────────────────────────────────────────────────────

    /// No call of the execution key changes the set: the key has no setter, and the leg is initialised
    /// once, by its kernel.
    function test_theKeyCannotChangeTheSet() public {
        _run(hub2);
        vm.startPrank(_key());
        vm.expectRevert(Kernel.Reserved.selector);
        leg2.kernelInit(abi.encode(legParams(eth)));
        vm.expectRevert(Kernel.AlreadyInitialised.selector);
        Kernel(payable(address(leg2))).initialize(OWNER, address(reg), bytes32(0), bytes32(0), "");
        vm.stopPrank();
        (address[] memory pools, uint24[] memory fees) = AaveV3LegReadings(address(leg2)).poolSet();
        assertEq(pools.length, 2);
        assertEq(pools[0], address(eth.pool));
        assertEq(pools[1], address(eth.pool3));
        assertEq(fees[0], 500);
        assertEq(fees[1], 3000);
        // a sale on the second pool still runs
        eth.weth.mint(address(leg2), 1e18);
        vm.prank(_key());
        m(leg2).swap(1, true, 1e18, 0);
    }
}
