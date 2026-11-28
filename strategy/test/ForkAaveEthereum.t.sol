// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {Chains} from "../script/Chains.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {Domains, lossInWindow} from "./Helpers.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveV3LegState} from "../src/AaveV3LegState.sol";
import {Hub} from "../src/Hub.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IERC20 as IERC20Full} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAaveOracle, IAavePool, IERC20} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {AaveSection, Permit, Profile, StrategyConfig} from "../src/Types.sol";

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

interface IReceiverRead {
    function POOL() external view returns (address);
    function ROUTER() external view returns (address);
    function PSM() external view returns (address);
}

/*
 * The family leg on Ethereum's AAVE V3 run as on Arbitrum (runs with MAINNET_RPC_URL): its deployment
 * data (no sequencer, no rewards path) accepted by its constructor against the real pool, supply,
 * borrow, swap within the owner's bound and a sale beyond it refused, a repay with collateral through the
 * receiver placed for Ethereum's pool; the Ethereum WETH sections against the two markets; and a fresh
 * wallet's one-transaction creation with USDC's real permit.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkAaveEthereumTest is ForkAaveEthereumWorld {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    bool internal live;
    address internal hub;
    address internal leg;

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(2);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_aaveEthereum_theFamilyLegRunsOnEthereumsAave() public onFork {
        assertEq(AaveV3LegState(legImpl()).DEPLOYMENT(), keccak256(abi.encode(_legDeployment())));
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        (, uint256[4] memory received,) = AaveV3Leg(payable(leg)).counters();
        assertEq(received[0], 5_000e6, "counted from the hub beside it");

        address vDebt = IAavePool(Chains.AAVE_ETHEREUM).getReserveData(USDC_E).variableDebtTokenAddress;
        vm.startPrank(key());
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        IAaveLegUnwind(leg).borrow(2_000e6);
        AaveV3LegMarket(leg).swap(0, false, 2_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        vm.stopPrank();
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), 2_000e6, 2);
        assertGt(lossInWindow(leg), 0);
        assertLt(lossInWindow(leg), 7_000e8 / 100, "within the 1 % budget");

        IAaveOracle o = IAaveOracle(_oracle());
        uint256 maxColl = 1_000e6 * o.getAssetPrice(USDC_E) * 1e18 * 10_100 / (o.getAssetPrice(WETH_E) * 1e6 * 10_000);
        (,,,,, uint256 hf) = IAavePool(Chains.AAVE_ETHEREUM).getUserAccountData(leg);
        vm.prank(key());
        AaveV3LegMarket(leg).repayWithCollateral(0, 1_000e6, maxColl);
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), 1_000e6, 2);
        (,,,,, uint256 hfAfter) = IAavePool(Chains.AAVE_ETHEREUM).getUserAccountData(leg);
        assertGt(hfAfter, hf);

        deal(USDC_E, leg, 50_000_000e6, true);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        AaveV3LegMarket(leg).swap(0, false, 50_000_000e6, 0);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.NoRewards.selector);
        AaveV3LegRewards(leg).claimRewards();
    }

    /// Each Ethereum WETH section against its market: the aToken the pool lists for WETH, WETH's order
    /// against USDC, its decimals, the floor (100 bp, the deployment's cap), and the hub's pins those of
    /// the Arbitrum profile for the same perp. This market's leg accepted its section at the creation.
    /// The WBTC sections on Ethereum are held to their markets by `ForkWbtcEthereum.t.sol`.
    function test_ethereumProfilesMatchTheirMarkets() public onFork {
        address[2] memory pools = [Chains.AAVE_ETHEREUM, Chains.SPARK_ETHEREUM];
        address[2] memory aTokens = [A_WETH_E, Chains.SP_WETH];
        for (uint256 i; i < 2; ++i) {
            AaveSection memory s = Chains.wethEthereum(aTokens[i]);
            assertEq(s.asset, WETH_E);
            assertEq(IAavePool(pools[i]).getReserveData(s.asset).aTokenAddress, s.aAsset, "the pool's aToken");
            assertEq(s.assetIsToken0, s.asset < USDC_E, "the asset's order against USDC");
            assertFalse(s.assetIsToken0, "WETH is token1");
            assertEq(IERC20Decimals(s.asset).decimals(), s.assetDecimals);
            assertEq(s.minBoundBp, 100, "the deployment's cap");
            assertLe(s.minBoundBp, Chains.MAX_BOUND_ETHEREUM_BP);
        }
        Profile memory here = _longProfile();
        Profile memory arbitrum = _profileE();
        assertEq(keccak256(abi.encode(here.pins)), keccak256(abi.encode(arbitrum.pins)), "the hub's pins");
        assertEq(here.underlying, arbitrum.underlying);
        assertEq(keccak256(abi.encode(here.sections[1])), keccak256(abi.encode(arbitrum.sections[1])), "the short");
        assertEq(Kernel(payable(leg)).logic(), legImpl(), "this market's leg made on its section");
    }

    /// The two receivers name their pools and the one router, and Sky's wrapper.
    function test_ethereumReceiversNameTheirPools() public onFork {
        address aave = _receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM);
        address spark = _receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM);
        assertTrue(aave != spark);
        assertEq(IReceiverRead(aave).POOL(), Chains.AAVE_ETHEREUM);
        assertEq(IReceiverRead(spark).POOL(), Chains.SPARK_ETHEREUM);
        assertEq(IReceiverRead(aave).ROUTER(), Chains.SWAP_ROUTER_02);
        assertEq(IReceiverRead(spark).ROUTER(), Chains.SWAP_ROUTER_02);
        assertEq(IReceiverRead(aave).PSM(), Chains.USDS_PSM);
        assertEq(IReceiverRead(spark).PSM(), Chains.USDS_PSM);
    }

    /// A fresh wallet, holding only real USDC and no allowance, creates the Ethereum AAVE × Hyperliquid
    /// strategy in one transaction with a USDC permit: the hub holds exactly the amount, booked as its
    /// capital, run 1 in group GROUP; the permit's nonce used and the allowance spent; the leg beside the
    /// hub made in the same transaction, both owned by the wallet.
    function test_fork_create_one_transaction() public onFork {
        uint256 pk = uint256(keccak256("dltx.fork.fresh-wallet"));
        address wallet = vm.addr(pk);
        uint256 amount = 2_500e6;
        deal(USDC_E, wallet, amount, true);
        assertEq(IERC20Full(USDC_E).allowance(wallet, builder), 0);
        StrategyConfig memory c = _launchConfig(9);
        bytes32 h = keccak256(abi.encode(c));
        address hubAt = Builder(builder).memberAddress(wallet, h, 0);
        address legAt = Builder(builder).memberAddress(wallet, h, 1);
        assertEq(hubAt.code.length, 0);

        IERC20Permit token = IERC20Permit(USDC_E);
        uint256 nonce = token.nonces(wallet);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 permitHash = keccak256(abi.encode(PERMIT_TYPEHASH, wallet, builder, amount, nonce, deadline));
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), permitHash)));
        OwnerMessages.Run memory first = _createRun(c, wallet);
        bytes memory createSig = _createSig(c, first, pk);

        vm.prank(wallet);
        address made = Builder(builder).create(c, amount, first, Permit(deadline, v, r, s), createSig);
        assertEq(made, hubAt);
        assertEq(_usdc(USDC_E, made), amount, "the hub holds the amount");
        assertEq(_usdc(USDC_E, wallet), 0);
        (, uint256 booked,) = Hub(made).books();
        assertEq(booked, amount, "booked as capital");
        (uint64 run, uint64 group, bool active) = Hub(made).runState();
        assertEq(run, 1);
        assertEq(group, GROUP);
        assertTrue(active);
        assertEq(token.nonces(wallet), nonce + 1, "the permit used");
        assertEq(IERC20Full(USDC_E).allowance(wallet, builder), 0, "the allowance spent");
        assertGt(legAt.code.length, 0, "the leg beside it made");
        assertEq(Kernel(payable(made)).owner(), wallet);
        assertEq(Kernel(payable(legAt)).owner(), wallet);
        (uint64 legRun,,) = _control(legAt);
        assertEq(legRun, 1, "the leg beside records the creation's run");
    }

    function _oracle() internal view returns (address) {
        (bool ok, bytes memory p) = Chains.AAVE_ETHEREUM.staticcall(abi.encodeWithSignature("ADDRESSES_PROVIDER()"));
        require(ok);
        (bool ok2, bytes memory o) = abi.decode(p, (address)).staticcall(abi.encodeWithSignature("getPriceOracle()"));
        require(ok2);
        return abi.decode(o, (address));
    }
}
