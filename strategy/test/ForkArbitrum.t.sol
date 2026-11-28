// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {decodedReport} from "./fixtures/ReportDecoding.sol";
import {Vm} from "forge-std/Vm.sol";
import {Domains, lossInWindow} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IAaveOracle, IAavePool, IERC20} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {LegReport, LegStatus, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Registry} from "../src/registry/Registry.sol";
import {MemberTypes, StrategyConfig} from "../src/Types.sol";

interface IAddressesFork {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
}

interface IReserveIdFork {
    function getReserveAddressById(uint16 id) external view returns (address);
}

interface IReceiverFork {
    function POOL() external view returns (address);
    function ROUTER() external view returns (address);
    function PSM() external view returns (address);
}

interface IPoolFactsFork {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

interface IFeedFactsFork {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IRewardsAdminFork {
    function getEmissionManager() external view returns (address);
    function setDistributionEnd(address asset, address reward, uint32 newDistributionEnd) external;
    function setEmissionPerSecond(address asset, address[] calldata rewards, uint88[] calldata newEmissionsPerSecond)
        external;
    function getTransferStrategy(address reward) external view returns (address);
}

interface IRouterFactoryFork {
    function factory() external view returns (address);
}

interface IUniswapFactoryFork {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface IPoolSetFork {
    function poolSet() external view returns (address[] memory pools, uint24[] memory fees);
}

interface IPullStrategyFork {
    function getRewardsVault() external view returns (address);
}

/*
 * The AAVE V3 family leg on an Arbitrum fork, with Arbitrum's deployment data: the contracts deployed through
 * the real deterministic deployer, the leg's logic built against Arbitrum's AAVE (its code hash is what
 * the pool answers its constructor, so the deployment proves `Chains`), the real AAVE V3 pool, oracle and
 * RewardsController, the real Uniswap V3 pools, the repay-with-collateral receiver of the pinned build
 * (placed through the real deterministic deployer where `Chains` names it), Circle's real CCTP V2 and
 * USDC, Chainlink's feeds. The leg is made by anyone's `createRemote` for an owner whose hub is on Ethereum
 * (no code here) and follows the hub's run by a RUN message through the real transmitter. Version 1's
 * AAVE fork cases, ported: supply, borrow, swap, repay with collateral, the rewards claim, the unwind's
 * parts; and a mint from the hub on Ethereum, counted. Skipped without ARBITRUM_RPC_URL or when its node
 * does not answer.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkArbitrumTest is ForkWorld {
    address internal constant WETH = Chains.WETH_ARBITRUM;
    address internal constant A_WETH = Chains.A_WETH_ARBITRUM;
    address internal constant WBTC = Chains.WBTC_ARBITRUM;
    address internal constant SWAP_POOL = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    bytes32 internal constant UNWOUND = keccak256("Unwound(uint64)");
    bytes32 internal constant PART_FAILED = keccak256("UnwindPartFailed(uint8,bytes)");

    bool internal live;
    StrategyConfig internal config;
    address internal hub;
    address internal aave;
    address internal hc;
    uint256[] internal readies;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
        if (!live) return;
        config = _config(1);
        (hub, aave, hc) = _membersOf(config);
        _capture();
        address[] memory made = _createRemote(config);
        require(made.length == 1 && made[0] == aave, "the AAVE leg made");
        readies = _pending(Domains.ARBITRUM, type(uint32).max);
        _runFromHub(hub, aave, 1);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    // ── the deployment and Arbitrum's facts ──────────────────────────────────────────────────────────

    /// The leg's logic built for Arbitrum's deployment data and listed on the strategy's line, and every
    /// fact that deployment names, as Arbitrum's contracts answer it.
    function test_arbitrum_theContractsDeployAndTheChainAnswersItsFacts() public onFork {
        address impl = logicOf[MemberTypes.AAVE_V3_ARBITRUM];
        assertEq(AaveV3LegState(impl).DEPLOYMENT(), keccak256(abi.encode(Chains.aaveArbitrum())));
        bytes32 release = Registry(registry).newest(Builder(builder).lineOf(config.kind, 1));
        (, address listed,) = abi.decode(Registry(registry).entry(release).data, (uint32, address, bytes32));
        assertEq(listed, impl, "the leg's line names the logic");
        assertEq(Kernel(payable(aave)).logic(), impl);
        assertEq(Chains.DEPLOYER.codehash, keccak256(Chains.DEPLOYER_RUNTIME), "the canonical deterministic deployer");

        // what the constructor reads, as pinned in `Chains`
        address pool = Chains.AAVE_ARBITRUM;
        assertEq(IAddressesFork(pool).ADDRESSES_PROVIDER(), Chains.AAVE_ARBITRUM_PROVIDER);
        assertEq(IAddressesFork(Chains.AAVE_ARBITRUM_PROVIDER).getPriceOracle(), Chains.AAVE_ARBITRUM_ORACLE);
        assertEq(IAavePool(pool).getReserveData(USDC_A).aTokenAddress, Chains.A_USDC_ARBITRUM);
        assertEq(IAavePool(pool).getReserveData(USDC_A).variableDebtTokenAddress, Chains.VDEBT_USDC_ARBITRUM);
        assertEq(IAavePool(pool).getReserveData(Chains.ARB).aTokenAddress, Chains.A_ARB);
        assertEq(IAavePool(pool).getReserveData(Chains.ARB).id, Chains.ARB_RESERVE_ID);
        assertEq(IReserveIdFork(pool).getReserveAddressById(Chains.ARB_RESERVE_ID), Chains.ARB);
        assertEq(IReceiverFork(Chains.RECEIVER_ARBITRUM).POOL(), pool);
        assertEq(_receiverOf(pool, address(0)), Chains.RECEIVER_ARBITRUM, "the receiver is the pinned build's");
        assertEq(IReceiverFork(Chains.RECEIVER_ARBITRUM).ROUTER(), Chains.SWAP_ROUTER_02);
        assertEq(IReceiverFork(Chains.RECEIVER_ARBITRUM).PSM(), address(0), "no converted debt on Arbitrum");
        assertEq(IPoolFactsFork(Chains.ARB_POOL).token0(), Chains.ARB);
        assertEq(IPoolFactsFork(Chains.ARB_POOL).token1(), USDC_A);
        assertEq(IPoolFactsFork(Chains.ARB_POOL).fee(), 3000);
        assertEq(IFeedFactsFork(Chains.ARB_USD).decimals(), 8);
        assertEq(IFeedFactsFork(Chains.ARB_USD).description(), "ARB / USD");
        assertEq(IFeedFactsFork(Chains.ARB).decimals(), 18);
        assertEq(IFeedFactsFork(USDC_A).decimals(), 6);
        // the L2 sequencer uptime feed: 0 = up, and up for longer than an hour
        (, int256 down, uint256 since,,) = IFeedFactsFork(Chains.SEQUENCER_ARBITRUM).latestRoundData();
        assertEq(down, 0, "the sequencer is up");
        assertLt(since + 1 hours, block.timestamp);
        // the ETH profile's long
        assertEq(IAavePool(pool).getReserveData(WETH).aTokenAddress, A_WETH);
        assertEq(IPoolFactsFork(SWAP_POOL).token0(), WETH);
        assertEq(IPoolFactsFork(SWAP_POOL).token1(), USDC_A);
        assertEq(IPoolFactsFork(SWAP_POOL).fee(), 500);
    }

    /// The pool answers `getVirtualUnderlyingBalance` (the leg's constructor requires it) with what each
    /// reserve holds for withdrawals, and nothing for an asset it does not list.
    function test_arbitrum_thePoolAnswersVirtualBalances() public onFork {
        IAavePool pool = IAavePool(Chains.AAVE_ARBITRUM);
        uint256 usdc = pool.getVirtualUnderlyingBalance(USDC_A);
        uint256 weth = pool.getVirtualUnderlyingBalance(WETH);
        uint256 wbtc = pool.getVirtualUnderlyingBalance(WBTC);
        emit log_named_uint("Arbitrum AAVE virtual USDC", usdc);
        emit log_named_uint("Arbitrum AAVE virtual WETH", weth);
        emit log_named_uint("Arbitrum AAVE virtual WBTC", wbtc);
        assertGt(usdc, 1_000_000e6);
        assertGt(weth, 100e18);
        assertGt(wbtc, 1e8);
        assertLe(usdc, IERC20(USDC_A).balanceOf(Chains.A_USDC_ARBITRUM), "never more than the aToken holds");
        assertEq(pool.getVirtualUnderlyingBalance(address(0xDEAD)), 0);
    }

    // ── the leg ──────────────────────────────────────────────────────────────────────────────────────

    /// Made by anyone for its owner, on its line's release 1, linked to the hub and the Hyperliquid leg;
    /// its READY to each went through Circle's real transmitter, finalized; the hub's RUN recorded.
    function test_arbitrum_aLegIsMadeAndAnnouncesItself() public onFork {
        (address owner, address reg, uint32 number,, address[] memory links, uint32[] memory domains) =
            AaveV3Leg(payable(aave)).memberInfo();
        assertEq(owner, OWNER());
        assertEq(reg, registry);
        assertEq(number, 1);
        assertEq(links.length, 2);
        assertEq(links[0], hub);
        assertEq(links[1], hc);
        assertEq(domains[0], Domains.ETHEREUM);
        assertEq(domains[1], Domains.HYPEREVM);
        assertEq(readies.length, 2, "READY to the hub and to the Hyperliquid leg");
        for (uint256 i; i < 2; ++i) {
            bytes memory m = outbox[readies[i]].message;
            assertEq(_senderOf(m), aave);
            assertEq(_minFinality(m), 2000);
            assertEq(_bodyOf(m), StrategyMessages.ready(1));
        }
        assertEq(_recipientOf(outbox[readies[0]].message), hub);
        assertEq(_recipientOf(outbox[readies[1]].message), hc);
        (uint64 epoch,,,,,,) = AaveV3Leg(payable(aave)).control();
        assertEq(epoch, 1, "the hub's run");
    }

    /// The hub's USDC minted here through Circle's real TokenMessengerV2, completed only through the
    /// leg and counted as received from the hub; a replay is refused; a stranger's burn bound to the leg
    /// is minted uncounted and kept, the leg's cash.
    function test_arbitrum_aMintFromEthereumIsCountedFromTheHub() public onFork {
        bytes memory m = _mintFromEthereum(hub, aave, 1_000e6);
        assertEq(_usdc(USDC_A, aave), 1_000e6);
        (, uint256[4] memory received, uint256[4] memory fees) = AaveV3Leg(payable(aave)).counters();
        assertEq(received[0], 1_000e6, "counted from the hub");
        assertEq(fees[0], 0);
        bytes memory attestation = _attest(m);
        vm.expectRevert(bytes("Nonce already used"));
        IAaveLegUnwind(aave).receiveMint(m, attestation);
        // Circle refuses a stranger completing it directly: the leg is its only caller
        bytes memory again = _burnFrom(Domains.ETHEREUM, USDC_E, hub, aave, 5e6, 0, 2000);
        attestation = _attest(again);
        vm.prank(STRANGER);
        vm.expectRevert(bytes("Invalid caller for message"));
        ITransmitterLike(TRANSMITTER).receiveMessage(again, attestation);

        // a stranger's mint: the leg's cash, counted from no link and sent nowhere
        uint256 waiting = _pending(Domains.ARBITRUM, Domains.ETHEREUM).length;
        _mintFromEthereum(STRANGER, aave, 50e6);
        assertEq(_usdc(USDC_A, aave), 1_050e6, "kept at the leg");
        (, received, fees) = AaveV3Leg(payable(aave)).counters();
        assertEq(received[0], 1_000e6, "no link's money");
        assertEq(_pending(Domains.ARBITRUM, Domains.ETHEREUM).length, waiting, "nothing sent on");
    }

    /// Version 1's loop on the family leg: USDC from the hub bought as WETH and supplied, USDC
    /// borrowed and bought as WETH again (about 1.6x), a step back through the deployed receiver
    /// (atomically, within the bound, the health factor up, its shortfall charged to the day's budget),
    /// a repay from the leg's own USDC, a withdrawal sold, and the rest home by a standard burn.
    function test_arbitrum_supplyBorrowSwapAndRepayWithCollateral() public onFork {
        _mintFromEthereum(hub, aave, 5_000e6);
        _lever();
        uint256 hf = _health();
        assertGt(hf, 1.2e18, "above the owner's floor");
        assertLt(hf, 3e18);
        uint256 debt0 = IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave);
        assertApproxEqAbs(debt0, 2_000e6, 2);

        uint256 maxCollateral = _maxCollateral(1_000e6);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.AboveBound.selector);
        AaveV3LegMarket(aave).repayWithCollateral(0, 1_000e6, maxCollateral + 1e12);
        vm.prank(key());
        AaveV3LegMarket(aave).repayWithCollateral(0, 1_000e6, maxCollateral);
        assertApproxEqAbs(IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave), debt0 - 1_000e6, 2);
        assertGt(_health(), hf, "a repay with collateral raises the health factor");
        assertGt(lossInWindow(aave), 0, "its shortfall charged to the budget");

        vm.startPrank(key());
        AaveV3Leg(payable(aave)).withdraw(WETH, 0.1e18);
        AaveV3LegMarket(aave).swap(0, true, 0.1e18, 0);
        uint256 cash = _usdc(USDC_A, aave);
        IAaveLegUnwind(aave).repay(cash / 2);
        cash = _usdc(USDC_A, aave);
        _capture();
        vm.expectRevert(bytes4(keccak256("NotReady()")));
        AaveV3Leg(payable(aave)).send(1, cash, false, 0); // the Hyperliquid leg never announced itself here
        AaveV3Leg(payable(aave)).send(0, cash, false, 0);
        vm.stopPrank();
        assertEq(_usdc(USDC_A, aave), 0);
        (uint256[4] memory sent,,) = AaveV3Leg(payable(aave)).counters();
        assertEq(sent[0], cash);
        uint256[] memory out = _pending(Domains.ARBITRUM, Domains.ETHEREUM);
        (address to, uint256 amount,,) = _burnOf(outbox[out[out.length - 1]].message);
        assertEq(to, hub);
        assertEq(amount, cash);
    }

    /// The owner's floor at AAVE's real health factor: a borrow that would leave the leg under it is
    /// refused; a sale far beyond the owner's 1 % bound is refused.
    function test_arbitrum_theFloorAndTheBoundHold() public onFork {
        _mintFromEthereum(hub, aave, 5_000e6);
        _lever();
        (, uint256 debtBase, uint256 borrowable,,,) = IAavePool(Chains.AAVE_ARBITRUM).getUserAccountData(aave);
        assertGt(debtBase, 0);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.BelowHealthFloor.selector);
        IAaveLegUnwind(aave).borrow(borrowable / 100); // within AAVE's LTV, below the owner's floor
        // 20 M USDC through the 0.05 % pool moves its price well past 1 %
        deal(USDC_A, aave, 20_000_000e6);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        AaveV3LegMarket(aave).swap(0, false, 20_000_000e6, 0);
    }

    /// A leg whose owner signed a set of two pools (WETH / USDC at 0.05 % and at 0.3 %, both the receiver's
    /// router's factory's): each sale runs on the pool its index names, the other untouched; an index past
    /// the set is refused.
    function test_arbitrum_aTwoPoolSetSwapsOnTheChosenPool() public onFork {
        address uniswap = IRouterFactoryFork(Chains.SWAP_ROUTER_02).factory();
        address pool3 = IUniswapFactoryFork(uniswap).getPool(WETH, USDC_A, 3000);
        assertTrue(pool3 != address(0) && pool3 != SWAP_POOL, "the 0.3 % pool");
        address[4] memory pools;
        (pools[0], pools[1]) = (SWAP_POOL, pool3);
        StrategyConfig memory config2 = _config(2, pools);
        (address hub2, address leg2,) = _membersOf(config2);
        _createRemote(config2);
        _runFromHub(hub2, leg2, 1);
        (address[] memory set, uint24[] memory fees) = IPoolSetFork(leg2).poolSet();
        assertEq(set.length, 2);
        (address first, address second) = (set[0], set[1]);
        assertEq(first, SWAP_POOL);
        assertEq(second, pool3);
        assertEq(fees[0], 500);
        assertEq(fees[1], 3000);
        _mintFromEthereum(hub2, leg2, 2_000e6);
        uint256 at0 = IERC20(USDC_A).balanceOf(SWAP_POOL);
        uint256 at1 = IERC20(USDC_A).balanceOf(pool3);
        vm.prank(key());
        uint256 got = AaveV3LegMarket(leg2).swap(1, false, 1_000e6, 0);
        assertGt(got, 0);
        assertEq(IERC20(USDC_A).balanceOf(pool3), at1 + 1_000e6, "paid on the 0.3 % pool");
        assertEq(IERC20(USDC_A).balanceOf(SWAP_POOL), at0, "the 0.05 % pool untouched");
        assertEq(IERC20(WETH).balanceOf(leg2), got);
        vm.prank(key());
        AaveV3LegMarket(leg2).swap(0, false, 1_000e6, 0);
        assertEq(IERC20(USDC_A).balanceOf(SWAP_POOL), at0 + 1_000e6, "then on the 0.05 % pool");
        assertEq(IERC20(USDC_A).balanceOf(pool3), at1 + 1_000e6);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.NoPool.selector);
        AaveV3LegMarket(leg2).swap(2, true, 1e15, 0);
    }

    /// AAVE's RewardsController on Arbitrum: an ARB emission on aUSDC re-opened by its emission manager,
    /// claimed to the leg by the run's key, counted once.
    function test_arbitrum_aRewardsClaimReachesTheLeg() public onFork {
        IRewardsAdminFork rc = IRewardsAdminFork(Chains.REWARDS_CONTROLLER);
        deal(USDC_A, address(this), 10_000e6);
        IERC20(USDC_A).approve(Chains.AAVE_ARBITRUM, 10_000e6);
        IAavePool(Chains.AAVE_ARBITRUM).supply(USDC_A, 10_000e6, aave, 0);
        vm.startPrank(rc.getEmissionManager());
        rc.setDistributionEnd(Chains.A_USDC_ARBITRUM, Chains.ARB, uint32(block.timestamp + 30 days));
        address[] memory rewards = new address[](1);
        rewards[0] = Chains.ARB;
        uint88[] memory eps = new uint88[](1);
        eps[0] = 1e16;
        rc.setEmissionPerSecond(Chains.A_USDC_ARBITRUM, rewards, eps);
        vm.stopPrank();
        address vault = IPullStrategyFork(rc.getTransferStrategy(Chains.ARB)).getRewardsVault();
        deal(Chains.ARB, vault, 1_000_000e18);
        vm.prank(vault);
        IERC20(Chains.ARB).approve(rc.getTransferStrategy(Chains.ARB), type(uint256).max);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(key());
        AaveV3LegRewards(aave).claimRewards();
        assertGt(IERC20(Chains.ARB).balanceOf(aave), 0, "the leg's share of a day's emission");
        vm.prank(STRANGER);
        vm.expectRevert(bytes4(keccak256("NotExecution()")));
        AaveV3LegRewards(aave).claimRewards(); // the key's while the leg runs
    }

    /// The hub's STOP (fast, through the real transmitter) stops the leg; anyone's unwind step then runs
    /// its parts on AAVE: the debt repaid with collateral through the receiver within the band, the rest
    /// of the collateral withdrawn and sold within the band, the USDC home by a standard burn; the leg
    /// settles by itself (`Unwound`) and its report says so.
    function test_arbitrum_theUnwindsParts() public onFork {
        _mintFromEthereum(hub, aave, 5_000e6);
        _lever();
        _stopFromHub(hub, aave, 1);
        (, bool revoked, bool unwinding) = _control(aave);
        assertTrue(revoked && unwinding);
        vm.prank(key());
        vm.expectRevert(bytes4(keccak256("Unwinding()")));
        IAaveLegUnwind(aave).borrow(1e6);

        _capture();
        vm.prank(STRANGER);
        IAaveLegUnwind(aave).unwindStep(0, 0);
        Vm.Log[] memory logs = _capture();
        assertEq(_count(logs, aave, PART_FAILED), 0, "every part ran");
        assertEq(_count(logs, aave, UNWOUND), 1, "settled at this step");
        assertEq(IERC20(Chains.VDEBT_USDC_ARBITRUM).balanceOf(aave), 0, "the debt repaid");
        assertEq(IERC20(A_WETH).balanceOf(aave), 0, "the collateral withdrawn");
        assertEq(IERC20(WETH).balanceOf(aave), 0, "and sold");
        assertLt(_usdc(USDC_A, aave), 10_000, "home but dust");
        (, revoked, unwinding) = _control(aave);
        assertTrue(revoked && !unwinding, "the stop stays, the unwind cleared itself");
        (uint256[4] memory sent,,) = AaveV3Leg(payable(aave)).counters();
        assertGt(sent[0], 4_900e6, "about the 5,000 USDC, less the swaps' costs");
        LegStatus memory s = IAaveLegUnwind(aave).status();
        assertTrue(s.settled);
        assertEq(s.owed, 0);

        IAaveLegUnwind(aave).report();
        uint256[] memory out = _pending(Domains.ARBITRUM, Domains.ETHEREUM);
        bytes memory reportMsg = outbox[out[out.length - 1]].message;
        assertEq(_recipientOf(reportMsg), hub);
        assertEq(_minFinality(reportMsg), 2000, "a report goes finalized");
        LegReport memory r = this.decodeReport(_bodyOf(reportMsg));
        assertTrue(r.status.settled);
        assertEq(r.sentTo[0], sent[0]);
        assertEq(r.receivedFrom[0], 5_000e6);
    }

    function decodeReport(bytes calldata body) external pure returns (LegReport memory) {
        return decodedReport(body);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The run's key: all the leg's USDC bought as WETH and supplied, 2,000 USDC borrowed, bought as
    /// WETH and supplied.
    function _lever() internal {
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, _usdc(USDC_A, aave), 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        IAaveLegUnwind(aave).borrow(2_000e6);
        AaveV3LegMarket(aave).swap(0, false, 2_000e6, 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        vm.stopPrank();
    }

    function _health() internal view returns (uint256 hf) {
        (,,,,, hf) = IAavePool(Chains.AAVE_ARBITRUM).getUserAccountData(aave);
    }

    /// The most aWETH the leg's bound lets pay `debt` USDC (no rate feed: the reference is AAVE's price).
    function _maxCollateral(uint256 debt) internal view returns (uint256) {
        IAaveOracle o = IAaveOracle(Chains.AAVE_ARBITRUM_ORACLE);
        return debt * o.getAssetPrice(USDC_A) * 1e18 * (10_000 + 100) / (o.getAssetPrice(WETH) * 1e6 * 10_000);
    }
}

interface ITransmitterLike {
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool);
}

/*
 * The AAVE leg's readings on Arbitrum's real pool, cold: `status()` (what a hub beside an
 * AAVE leg reads with 150,000 gas), and Circle's `sendMessage` here against NOTIFY_GAS (a leg's READY and
 * its tell of a stop are tried with it).
 */
/// forge-config: default.evm_version = "cancun"
contract ForkArbitrumGasTest is ForkWorld {
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    uint256 internal constant STATUS_GAS = 150_000;
    uint256 internal constant NOTIFY_GAS = 100_000;

    bool internal live;
    address internal hub;
    address internal aave;

    function setUp() public {
        live = _open(Domains.ARBITRUM);
        if (!live) return;
        StrategyConfig memory config = _config(1);
        (hub, aave,) = _membersOf(config);
        _createRemote(config);
        _runFromHub(hub, aave, 1);
        _mintFromEthereum(hub, aave, 5_000e6);
        vm.startPrank(key());
        AaveV3LegMarket(aave).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(aave)).supply(IERC20(WETH).balanceOf(aave));
        IAaveLegUnwind(aave).borrow(2_000e6);
        vm.stopPrank();
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_arbitrum_theAaveLegsStatusFitsTheHubsRead() public onFork {
        _assertColdCalls();
        LegStatus memory s = IAaveLegUnwind(aave).status{gas: STATUS_GAS}();
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("AAVE leg status() on Arbitrum's pool, levered, cold: gas", used);
        assertFalse(s.settled);
        assertEq(s.runEpoch, 1);
        assertLe(used * 3, STATUS_GAS * 2, "status() keeps a third of the hub's read spare");
    }

    function test_arbitrum_circlesSendMessageFitsNotifyGasTwice() public onFork {
        _assertColdCalls();
        ITransmitterGas(TRANSMITTER).sendMessage{gas: NOTIFY_GAS}(
            Domains.ETHEREUM, bytes32(uint256(uint160(hub))), bytes32(0), 1000, StrategyMessages.stop(1, 1, 3)
        );
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("Arbitrum sendMessage (STOP body), cold: gas", used);
        assertLe(used * 2, NOTIFY_GAS);
    }
}

interface ITransmitterGas {
    function sendMessage(uint32, bytes32, bytes32, uint32, bytes calldata) external;
}
