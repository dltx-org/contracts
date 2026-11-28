// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {ForkSparkWorld} from "./fixtures/ForkSparkWorld.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {Chains} from "../script/Chains.sol";
import {Domains} from "./Helpers.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IAaveOracle, IAavePool, IERC20, IUsdsPsmWrapper} from "../src/interfaces/Protocols.sol";
import {DebtRoutes} from "../src/Types.sol";

interface IAddressesForRoutes {
    function ADDRESSES_PROVIDER() external view returns (address);
    function getPriceOracle() external view returns (address);
}

/// Sky's lite PSM, behind the wrapper: its fees are filed by a ward.
interface ILitePsmForRoutes {
    function file(bytes32 what, uint256 data) external;
    function wards(address who) external view returns (uint256);
}

/*
 * The debt routes on the real markets, both routes on each (runs with MAINNET_RPC_URL, at block
 * 26,394,000): AAVE V3 on Ethereum and Spark, USDS and Sky's real PSM wrapper, the receivers placed for
 * each pool and the wrapper from their pinned code. Two strategies beside their hubs, one leg on `DIRECT`
 * (a USDC debt) and one on `PSM` (a USDS debt, a 10 bp cap). The wrapper's fees are set on the lite PSM
 * behind it by its ward, Sky's pause proxy: a fee above the cap and a halt refuse the conversion, a fee
 * within it is charged and never counted as repaid debt. The key's borrow, repay and repay with
 * collateral on each route; the unwind settling each.
 */
abstract contract DebtRoutesCases is ForkAaveEthereumWorld {
    address internal constant USDS = 0xdC035D45d973E3EC169d2276DDab16f1e407384F;
    address internal constant LITE_PSM = 0xf6e72Db5454dd049d0788e411b06CfAF16853042;
    address internal constant PAUSE_PROXY = 0xBE8E3e3618f7474F8cB1d074A26afFef007E98FB;
    uint256 internal constant HALTED = type(uint256).max;

    bool internal live;
    address internal hubD;
    address internal legD; // DIRECT
    address internal hubP;
    address internal legP; // PSM, a 10 bp cap
    address internal vUsdc;
    address internal vUsds;
    address internal marketPool; // the leg's AAVE pool
    address internal receiver; // its receiver

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        AaveDeployment memory d = _legDeployment();
        (marketPool, receiver) = (d.pool, d.receiver);
        (hubD, legD) = _besideStrategy(11, DebtRoutes.DIRECT, 0);
        (hubP, legP) = _besideStrategy(12, DebtRoutes.PSM, 10);
        vUsdc = IAavePool(_pool()).getReserveData(USDC_E).variableDebtTokenAddress;
        vUsds = IAavePool(_pool()).getReserveData(USDS).variableDebtTokenAddress;
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function _pool() internal view returns (address) {
        return marketPool;
    }

    // ── each route's borrow and repay ────────────────────────────────────────────────────────────────

    function test_directBorrowEndsInUsdcAtPar() public onFork {
        _lever(hubD, legD);
        assertApproxEqAbs(IERC20(vUsdc).balanceOf(legD), 2_000e6, 2, "a USDC debt");
        assertEq(IERC20(USDC_E).balanceOf(legD), 500e6, "the leg holds USDC");
        assertEq(IERC20(vUsds).balanceOf(legD), 0);
        assertEq(IERC20(USDS).balanceOf(legD), 0);
    }

    function test_psmBorrowEndsInUsdcAtPar() public onFork {
        _lever(hubP, legP);
        assertApproxEqAbs(IERC20(vUsds).balanceOf(legP), 2_000e18, 2, "2,000 USDS borrowed for 2,000 USDC");
        assertEq(IERC20(vUsdc).balanceOf(legP), 0, "no USDC debt");
        assertEq(IERC20(USDC_E).balanceOf(legP), 500e6, "exactly the USDC asked, less what it bought");
        assertLe(IERC20(USDS).balanceOf(legP), 1, "no USDS held but dust");
        (uint8 route, address token, address conv, uint16 cap) = AaveV3LegReadings(legP).debtRoute();
        assertEq(route, DebtRoutes.PSM);
        assertEq(token, USDS);
        assertEq(conv, Chains.USDS_PSM);
        assertEq(cap, 10);
    }

    function test_directRepayConvertsThenRepays() public onFork {
        _lever(hubD, legD);
        vm.prank(key());
        IAaveLegUnwind(legD).repay(400e6);
        assertApproxEqAbs(IERC20(vUsdc).balanceOf(legD), 1_600e6, 2);
        assertEq(IERC20(USDC_E).balanceOf(legD), 100e6);
    }

    function test_psmRepayConvertsThenRepays() public onFork {
        _lever(hubP, legP);
        vm.prank(key());
        IAaveLegUnwind(legP).repay(400e6);
        assertApproxEqAbs(IERC20(vUsds).balanceOf(legP), 1_600e18, 2, "400 USDC sold to the wrapper, repaid");
        assertEq(IERC20(USDC_E).balanceOf(legP), 100e6);
        assertLe(IERC20(USDS).balanceOf(legP), 1);
        assertFalse(AaveV3LegReadings(legP).debtRouteClosed());
    }

    // ── the conversions' receipts, as the books read them ──────────────────────────────────────────

    /// A borrow's receipt on the real wrapper: one conversion, the leg's USDS to the wrapper (`buyGem`),
    /// then the next USDC arriving at the leg (from the PSM's pocket), the USDC asked, at par plus the
    /// wrapper's `tout`. The books post exactly this pair as the conversion, nothing else of the receipt.
    function test_psmBorrowReceiptAsTheBooksReadIt() public onFork {
        vm.startPrank(key());
        Hub(hubP).send(0, 5_000e6, false, 0);
        AaveV3LegMarket(legP).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(legP)).supply(IERC20(WETH_E).balanceOf(legP));
        AaveV3Leg(payable(legP)).setEMode(0);
        vm.recordLogs();
        IAaveLegUnwind(legP).borrow(2_000e6);
        vm.stopPrank();
        Moved[] memory t = _transfers(vm.getRecordedLogs());
        (uint256 gave, uint256 got) = _conversion(t, USDS, USDC_E, false);
        assertEq(got, 2_000e6, "the USDC asked arrived");
        uint256 tout = IUsdsPsmWrapper(Chains.USDS_PSM).tout();
        assertEq(gave, got * 1e12 * (1e18 + tout) / 1e18, "the USDS given, at par plus tout");
    }

    /// A repay's receipt on the real wrapper: one conversion, the leg's USDC to the wrapper (`sellGem`),
    /// then the next USDS minted to the leg (from the zero address), at par less the wrapper's `tin`.
    function test_psmRepayReceiptAsTheBooksReadIt() public onFork {
        _lever(hubP, legP);
        vm.recordLogs();
        vm.prank(key());
        IAaveLegUnwind(legP).repay(400e6);
        Moved[] memory t = _transfers(vm.getRecordedLogs());
        (uint256 gave, uint256 got) = _conversion(t, USDC_E, USDS, true);
        assertEq(gave, 400e6, "the USDC sold");
        uint256 tin = IUsdsPsmWrapper(Chains.USDS_PSM).tin();
        assertEq(got, gave * 1e12 * (1e18 - tin) / 1e18, "the USDS minted, at par less tin");
    }

    /// An ERC-20 `Transfer` of a recorded receipt.
    struct Moved {
        address token;
        address from;
        address to;
        uint256 value;
    }

    function _transfers(Vm.Log[] memory logs) internal pure returns (Moved[] memory out) {
        bytes32 transfer = keccak256("Transfer(address,address,uint256)");
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == transfer) ++n;
        }
        out = new Moved[](n);
        n = 0;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.topics.length != 3 || l.topics[0] != transfer) continue;
            out[n++] = Moved(
                l.emitter,
                address(uint160(uint256(l.topics[1]))),
                address(uint160(uint256(l.topics[2]))),
                abi.decode(l.data, (uint256))
            );
        }
    }

    /// The books' reading of a conversion in a receipt: EXACTLY ONE transfer of the leg's `sold` to the
    /// wrapper, and after it the next arrival of `bought` at the leg (minted from the zero address when
    /// `minted`). What the leg gave and got.
    function _conversion(Moved[] memory t, address sold, address bought, bool minted)
        internal
        view
        returns (uint256 gave, uint256 got)
    {
        uint256 conversion = type(uint256).max;
        for (uint256 i; i < t.length; ++i) {
            if (t[i].from != legP || t[i].to != Chains.USDS_PSM) continue;
            assertEq(t[i].token, sold, "the leg sends the wrapper only what it sells");
            assertEq(conversion, type(uint256).max, "one conversion in the receipt");
            (conversion, gave) = (i, t[i].value);
        }
        assertTrue(conversion != type(uint256).max, "the leg's token sent to the wrapper");
        for (uint256 i = conversion + 1; i < t.length; ++i) {
            if (t[i].token != bought || t[i].to != legP) continue;
            if (minted) assertEq(t[i].from, address(0), "USDS minted to the leg");
            return (gave, t[i].value);
        }
        revert("no arrival of the bought token at the leg");
    }

    // ── fees and halts, on the real wrapper ──────────────────────────────────────────────────────────

    function test_psmFeeAboveCapRefused() public onFork {
        _lever(hubP, legP);
        assertEq(ILitePsmForRoutes(LITE_PSM).wards(PAUSE_PROXY), 1, "Sky's pause proxy files the fees");
        _file("tin", 0.0011e18);
        assertEq(IUsdsPsmWrapper(Chains.USDS_PSM).tin(), 0.0011e18, "the wrapper reads the lite PSM's fee");
        assertTrue(AaveV3LegReadings(legP).debtRouteClosed());
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(legP).repay(100e6);
        _file("tin", 0);
        _file("tout", 0.0011e18);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(legP).borrow(100e6);
        // at the cap, either way: charged, and never counted as repaid debt
        _file("tin", 0.001e18);
        _file("tout", 0.001e18);
        assertFalse(AaveV3LegReadings(legP).debtRouteClosed());
        uint256 debt = IERC20(vUsds).balanceOf(legP);
        vm.prank(key());
        IAaveLegUnwind(legP).repay(100e6);
        assertApproxEqAbs(IERC20(vUsds).balanceOf(legP), debt - 99.9e18, 2, "100 USDC repaid 99.9 USDS");
        uint256 usdc = IERC20(USDC_E).balanceOf(legP);
        vm.prank(key());
        IAaveLegUnwind(legP).borrow(100e6);
        assertEq(IERC20(USDC_E).balanceOf(legP), usdc + 100e6, "the USDC asked");
        assertApproxEqAbs(IERC20(vUsds).balanceOf(legP), debt - 99.9e18 + 100.1e18, 3, "its par plus the fee out");
        assertLe(IERC20(USDS).balanceOf(legP), 1);
    }

    function test_haltedPsmClosesTheRoute() public onFork {
        _lever(hubP, legP);
        _file("tin", HALTED);
        _file("tout", HALTED);
        assertTrue(AaveV3LegReadings(legP).debtRouteClosed(), "debt_route_closed");
        uint256 debt = IERC20(vUsds).balanceOf(legP);
        uint256 maxColl = _maxCollateral(300e6);
        vm.startPrank(key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(legP).repay(100e6);
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(legP).borrow(100e6);
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        AaveV3LegMarket(legP).repayWithCollateral(0, 300e6, maxColl);
        vm.stopPrank();
        assertEq(IERC20(vUsds).balanceOf(legP), debt, "nothing repaid");
        assertFalse(AaveV3LegReadings(legD).debtRouteClosed(), "the direct route never closes");
        _file("tin", 0);
        _file("tout", 0);
        assertFalse(AaveV3LegReadings(legP).debtRouteClosed(), "open again");
    }

    // ── the receiver and the unwind ──────────────────────────────────────────────────────────────────

    function test_receiverRepaysEachRouteWithCollateral() public onFork {
        _lever(hubD, legD);
        _lever(hubP, legP);
        uint256 maxColl = _maxCollateral(300e6);
        uint256 collD = IERC20(_longAToken()).balanceOf(legD);
        uint256 collP = IERC20(_longAToken()).balanceOf(legP);
        vm.startPrank(key());
        AaveV3LegMarket(legD).repayWithCollateral(0, 300e6, maxColl);
        AaveV3LegMarket(legP).repayWithCollateral(0, 300e6, maxColl);
        vm.stopPrank();
        assertApproxEqAbs(IERC20(vUsdc).balanceOf(legD), 1_700e6, 2, "300 USDC repaid with collateral");
        assertApproxEqAbs(IERC20(vUsds).balanceOf(legP), 1_700e18, 2, "300 USDS repaid with collateral, at par");
        assertLe(IERC20(USDS).balanceOf(legP), 1, "the receiver left no USDS at the leg");
        // both sold about the same collateral (the flash premium alike, the conversion at par)
        uint256 soldD = collD - IERC20(_longAToken()).balanceOf(legD);
        uint256 soldP = collP - IERC20(_longAToken()).balanceOf(legP);
        assertApproxEqRel(soldP, soldD, 0.001e18);
        assertEq(IERC20(USDC_E).balanceOf(receiver) + IERC20(USDS).balanceOf(receiver), 0, "the receiver keeps nothing");
    }

    function test_unwindSettlesEachRoute() public onFork {
        _lever(hubD, legD);
        _lever(hubP, legP);
        _unwindToSettled(hubD, legD);
        _unwindToSettled(hubP, legP);
        assertEq(IERC20(vUsdc).balanceOf(legD), 0);
        assertEq(IERC20(vUsds).balanceOf(legP), 0, "the USDS debt repaid");
        assertLt(IERC20(USDS).balanceOf(legP), 1e12, "at most a conversion's dust");
        assertEq(IERC20(USDC_E).balanceOf(legP), 0, "the USDC home");
        assertGt(IERC20(USDC_E).balanceOf(hubP), 4_000e6, "most of the capital back at the hub");
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The hub's 5,000 USDC, its creation's, to the leg, bought into WETH and supplied; 2,000 USDC
    /// borrowed (by the leg's route), 1,500 of it bought into WETH and supplied, 500 left at the leg.
    function _lever(address hub, address leg) internal {
        vm.startPrank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        AaveV3Leg(payable(leg)).setEMode(0);
        IAaveLegUnwind(leg).borrow(2_000e6);
        AaveV3LegMarket(leg).swap(0, false, 1_500e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WETH_E).balanceOf(leg));
        vm.stopPrank();
    }

    /// The owner stops; anyone drives the unwind until it settles (a few steps at most).
    function _unwindToSettled(address hub, address leg) internal {
        vm.prank(OWNER());
        _ownerStop(hub);
        for (uint256 i; i < 6 && !IAaveLegUnwind(leg).status().settled; ++i) {
            vm.prank(STRANGER);
            IAaveLegUnwind(leg).unwindStep(0, 0);
        }
        assertTrue(IAaveLegUnwind(leg).status().settled, "settled");
        assertFalse(IAaveLegUnwind(leg).status().quarantined);
        (,, bool unwinding) = _control(leg);
        assertFalse(unwinding, "the unwind ended");
    }

    function _file(bytes32 what, uint256 data) internal {
        vm.prank(PAUSE_PROXY);
        ILitePsmForRoutes(LITE_PSM).file(what, data);
    }

    /// The most aToken that may pay `debt` USDC at the pool's oracle with the owner's 1 % bound.
    function _maxCollateral(uint256 debt) internal view returns (uint256) {
        address pool = _pool();
        IAaveOracle o =
            IAaveOracle(IAddressesForRoutes(IAddressesForRoutes(pool).ADDRESSES_PROVIDER()).getPriceOracle());
        return debt * o.getAssetPrice(USDC_E) * 1e18 * 10_100 / (o.getAssetPrice(WETH_E) * 1e6 * 10_000);
    }
}

/// Both routes on Ethereum's AAVE V3, at Spark's block.
/// forge-config: default.evm_version = "cancun"
contract ForkDebtRoutesAaveEthereumTest is DebtRoutesCases {
    function _ethereumBlock() internal pure override returns (uint256) {
        return 26_394_000;
    }
}

/// Both routes on Spark.
/// forge-config: default.evm_version = "cancun"
contract ForkDebtRoutesSparkTest is ForkSparkWorld, DebtRoutesCases {
    function _ethereumBlock() internal view override(ForkWorld, ForkSparkWorld) returns (uint256) {
        return ForkSparkWorld._ethereumBlock();
    }

    function legType() internal pure override(ForkAaveEthereumWorld, ForkSparkWorld) returns (uint8) {
        return ForkSparkWorld.legType();
    }

    function _legDeployment()
        internal
        view
        override(ForkAaveEthereumWorld, ForkSparkWorld)
        returns (AaveDeployment memory)
    {
        return ForkSparkWorld._legDeployment();
    }

    function _longAToken() internal pure override(ForkAaveEthereumWorld, ForkSparkWorld) returns (address) {
        return ForkSparkWorld._longAToken();
    }
}
