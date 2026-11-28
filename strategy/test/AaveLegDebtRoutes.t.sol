// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains, lossInWindow} from "./Helpers.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {MockERC20, MockToken} from "./mocks/Mocks.sol";
import {MockPsm} from "./mocks/MockAave.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../src/Hub.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {LegStatus} from "../src/lib/StrategyMessages.sol";
import {MemberState} from "../src/MemberState.sol";
import {AaveLegParams, Assets, DebtRoutes, Holding, MemberTypes} from "../src/Types.sol";

/*
 * The AAVE leg's debt routes on the mock world's Ethereum market, given the USDS route's pair: USDS (a
 * reserve of the pool, 18 decimals, at 1 USD) and a PSM wrapper (`MockPsm`) the mock receiver pins.
 * `DIRECT` borrows and repays USDC as it is; `PSM` borrows USDS and buys USDC with it, and sells USDC
 * for USDS before a repay, each conversion held to par less the owner's cap by balances, the wrapper's
 * fee above the cap (a halt among them) refusing it before it runs. The debt reads in USDC's units at
 * par, and a closed route stalls the unwind's repay without quarantining anything.
 */
contract AaveLegDebtRoutesTest is AaveWorld {
    uint256 internal constant HALTED = type(uint256).max;

    MockToken internal usds;
    MockToken internal aUsds;
    MockToken internal vUsds;
    MockPsm internal psm;
    AaveDeployment internal dp; // the Ethereum market with the USDS route's pair
    AaveV3Leg internal implP;

    Hub internal hubD;
    AaveV3Leg internal legD; // DIRECT, on the deployment with the pair
    Hub internal hubP;
    AaveV3Leg internal legP; // PSM, a 10 bp cap

    function setUp() public override {
        super.setUp();
        on(Domains.ETHEREUM);
        usds = new MockToken(18);
        aUsds = new MockToken(18);
        vUsds = new MockToken(18);
        eth.aave.setReserve(address(usds), address(aUsds), address(vUsds), eth.aave.GOOD_CONFIG(), 30);
        eth.aave.setUnit(address(usds), 18);
        eth.aave.setPrice(address(usds), 1e8, address(0));
        psm = new MockPsm(USDC_ETHEREUM, address(usds));
        eth.aave.setPsm(address(psm));
        dp = eth.d;
        dp.usds = address(usds);
        dp.psm = address(psm);
        implP = _impl(dp);
        (hubD, legD) = _pair(implP, "direct", _params(DebtRoutes.DIRECT, 0));
        (hubP, legP) = _pair(implP, "psm", _params(DebtRoutes.PSM, 10));
        relayAll();
        _run(hubD);
        _run(hubP);
        _supply(legD, 2e18);
        _supply(legP, 2e18);
    }

    // ── deployment and parameters ─────────────────────────────────────────────────────────────────────

    function test_deploymentRefusesHalfARoute() public {
        AaveDeployment memory d = dp;
        d.psm = address(0);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegReadings).creationCode, abi.encode(d)));
        d = dp;
        d.usds = address(0);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegReadings).creationCode, abi.encode(d)));
        // the whole pair, and the receiver pinning the same wrapper, is accepted
        new AaveV3LegReadings(dp);
        // the receiver pinning another wrapper (or none) is refused
        eth.aave.setPsm(address(0xBEEF));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegReadings).creationCode, abi.encode(dp)));
    }

    function test_deploymentRefusesPsmForAnotherGem() public {
        // a wrapper whose gem is not this USDC
        MockPsm other = new MockPsm(address(new MockToken(6)), address(usds));
        _refusedWith(other);
        // a wrapper for another USDS
        other = new MockPsm(USDC_ETHEREUM, address(new MockToken(18)));
        _refusedWith(other);
        // a wrapper of another conversion factor
        other = new MockPsm(USDC_ETHEREUM, address(usds));
        other.setFactor(1e6);
        _refusedWith(other);
        // USDS not a reserve of the pool (no debt token, its id not naming it)
        MockToken stray = new MockToken(18);
        other = new MockPsm(USDC_ETHEREUM, address(stray));
        AaveDeployment memory d = dp;
        d.usds = address(stray);
        d.psm = address(other);
        eth.aave.setPsm(address(other));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegReadings).creationCode, abi.encode(d)));
    }

    /// A leg of `impl` beside its hub on Ethereum, on `params`; reverts as the creation does.
    function tryLeg(AaveV3Leg impl, bytes memory params) external returns (address leg) {
        (, leg) = makeLeg(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl), profileOf(eth, 30), params);
    }

    function test_routeRefusedWithoutItsDeploymentPair() public {
        // the market without the pair knows no PSM route
        vm.expectRevert(AaveV3LegState.NoRoute.selector);
        this.tryLeg(eth.impl, _params(DebtRoutes.PSM, 10));
        this.tryLeg(eth.impl, _params(DebtRoutes.DIRECT, 0));
        // with the pair: DIRECT and PSM, no other route
        this.tryLeg(implP, _params(DebtRoutes.PSM, 10));
        this.tryLeg(implP, _params(DebtRoutes.DIRECT, 0));
        vm.expectRevert(AaveV3LegState.NoRoute.selector);
        this.tryLeg(implP, _params(2, 10));
        vm.expectRevert(AaveV3LegState.NoRoute.selector);
        this.tryLeg(implP, _params(255, 0));
        // a route past uint8 is no encoding the leg decodes
        bytes memory p = _params(DebtRoutes.PSM, 10);
        assembly ("memory-safe") {
            mstore(add(p, add(0x20, 256)), 256)
        }
        vm.expectRevert();
        this.tryLeg(implP, p);
    }

    function test_debtCapAboveCeilingRefused() public {
        this.tryLeg(implP, _params(DebtRoutes.PSM, 50));
        this.tryLeg(implP, _params(DebtRoutes.PSM, 0));
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        this.tryLeg(implP, _params(DebtRoutes.PSM, 51));
        // the direct route converts nothing: its cap is zero
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        this.tryLeg(implP, _params(DebtRoutes.DIRECT, 1));
        // the old length (no route, no cap) is refused
        vm.expectRevert(AaveV3LegState.BadParams.selector);
        this.tryLeg(implP, abi.encode(1.2e18, 100, 100, 10, poolsOf(eth.pool)));
    }

    function test_theRouteIsStoredForTheLegsLife() public view {
        (uint8 r, address token, address conv, uint16 cap) = AaveV3LegReadings(address(legP)).debtRoute();
        assertEq(r, DebtRoutes.PSM);
        assertEq(token, address(usds));
        assertEq(conv, address(psm));
        assertEq(cap, 10);
        (r, token, conv, cap) = AaveV3LegReadings(address(legD)).debtRoute();
        assertEq(r, DebtRoutes.DIRECT);
        assertEq(token, USDC_ETHEREUM);
        assertEq(conv, address(0));
        assertEq(cap, 0);
        (r, token,,) = AaveV3LegReadings(address(legE)).debtRoute();
        assertEq(r, DebtRoutes.DIRECT);
        assertEq(token, USDC_ETHEREUM);
    }

    // ── each route's borrow and repay ────────────────────────────────────────────────────────────────

    function test_directBorrowEndsInUsdcAtPar() public {
        _borrow(legD, 1_000e6);
        assertEq(_usdc(legD), 1_000e6, "the leg holds the USDC borrowed");
        assertEq(eth.vDebt.balanceOf(address(legD)), 1_000e6, "a USDC debt");
        assertEq(vUsds.balanceOf(address(legD)), 0);
        assertEq(usds.balanceOf(address(legD)), 0);
        assertEq(psm.calls(), 0, "no conversion");
    }

    function test_psmBorrowEndsInUsdcAtPar() public {
        _borrow(legP, 1_000e6);
        assertEq(_usdc(legP), 1_000e6, "the leg holds exactly the USDC asked");
        assertEq(vUsds.balanceOf(address(legP)), 1_000e18, "its par in USDS borrowed");
        assertEq(eth.vDebt.balanceOf(address(legP)), 0, "no USDC debt");
        assertLe(usds.balanceOf(address(legP)), 1, "no USDS held but dust");
        // at a fee out within the cap the USDC is still the amount asked, the debt its par plus the fee
        psm.setFees(0, 0.001e18);
        _borrow(legP, 500e6);
        assertEq(_usdc(legP), 1_500e6);
        assertEq(vUsds.balanceOf(address(legP)), 1_000e18 + 500.5e18);
        assertLe(usds.balanceOf(address(legP)), 1);
        // the fee out was borrowed: it is debt, and the hub is asked for it at a fee in at the cap
        uint256 debt = 1_500.5e6;
        assertEq(IAaveLegUnwind(address(legP)).owed(), _gross(debt + debt * 10 / 10_000 + 1e6) - 1_500e6);
    }

    function test_directRepayConvertsThenRepays() public {
        _borrow(legD, 1_000e6);
        vm.prank(_key());
        IAaveLegUnwind(address(legD)).repay(400e6);
        assertEq(eth.vDebt.balanceOf(address(legD)), 600e6, "repaid as it is: nothing to convert");
        assertEq(_usdc(legD), 600e6);
        assertEq(psm.calls(), 0);
    }

    function test_psmRepayConvertsThenRepays() public {
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(400e6);
        assertEq(vUsds.balanceOf(address(legP)), 600e18, "400 USDC sold for 400 USDS, repaid");
        assertEq(_usdc(legP), 600e6);
        assertEq(usds.balanceOf(address(legP)), 0);
        // more than the debt: only what the debt needs is converted
        MockERC20(USDC_ETHEREUM).mint(address(legP), 1_000e6);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(10_000e6);
        assertEq(vUsds.balanceOf(address(legP)), 0);
        assertEq(_usdc(legP), 1_000e6, "the rest of its USDC kept");
        assertEq(usds.balanceOf(address(legP)), 0);
        // a debt under one USDC unit: one unit converted, its dust kept and swept into the next repay
        eth.aave.setDebt(address(legP), address(usds), 0.5e12);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1_000e6);
        assertEq(vUsds.balanceOf(address(legP)), 0);
        assertEq(usds.balanceOf(address(legP)), 0.5e12, "dust under one USDC unit");
        eth.aave.setDebt(address(legP), address(usds), 0.3e12);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1_000e6);
        assertEq(vUsds.balanceOf(address(legP)), 0, "the dust repaid it: nothing converted");
        assertEq(usds.balanceOf(address(legP)), 0.2e12);
        assertEq(_usdc(legP), 1_000e6 - 1);
        // nothing to repay, or nothing to repay it with
        vm.prank(_key());
        vm.expectRevert(MemberState.ZeroAmount.selector);
        IAaveLegUnwind(address(legP)).repay(1);
    }

    // ── fees and halts ───────────────────────────────────────────────────────────────────────────────

    function test_psmFeeAboveCapRefused() public {
        _borrow(legP, 1_000e6);
        // the owner's cap is 10 bp: 11 bp either way refuses that direction before it runs
        psm.setFees(0.0011e18, 0);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).repay(100e6);
        psm.setFees(0, 0.0011e18);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).borrow(100e6);
        // 10 bp in is charged, never counted as repaid debt
        psm.setFees(0.001e18, 0);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(100e6);
        assertEq(vUsds.balanceOf(address(legP)), 1_000e18 - 99.9e18);
        // a wrapper paying 11 bp less than its fee says is caught by the balances
        psm.setFees(0, 0);
        psm.setShortBp(11);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).repay(100e6);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).borrow(100e6);
        psm.setShortBp(10);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(100e6);
        assertFalse(AaveV3LegReadings(address(legP)).debtRouteClosed(), "the fee is zero: open");
    }

    function test_haltedPsmClosesTheRoute() public {
        _borrow(legP, 1_000e6);
        assertFalse(AaveV3LegReadings(address(legP)).debtRouteClosed());
        psm.setFees(HALTED, HALTED);
        assertTrue(AaveV3LegReadings(address(legP)).debtRouteClosed(), "debt_route_closed");
        vm.startPrank(_key());
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).repay(100e6);
        vm.expectRevert(AaveV3LegState.DebtRoute.selector);
        IAaveLegUnwind(address(legP)).borrow(100e6);
        vm.stopPrank();
        // one direction halted closes the route; the other still converts
        psm.setFees(0, HALTED);
        assertTrue(AaveV3LegReadings(address(legP)).debtRouteClosed());
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(100e6);
        assertEq(vUsds.balanceOf(address(legP)), 900e18);
        // a fee above the cap closes it too; the direct route is never closed
        psm.setFees(0.0011e18, 0);
        assertTrue(AaveV3LegReadings(address(legP)).debtRouteClosed());
        assertFalse(AaveV3LegReadings(address(legD)).debtRouteClosed());
        psm.setFees(0.001e18, 0.001e18);
        assertFalse(AaveV3LegReadings(address(legP)).debtRouteClosed(), "at the cap: open");
    }

    /// `usdc` grossed up for a fee in at legP's 10 bp cap, rounded up.
    function _gross(uint256 usdc) internal pure returns (uint256) {
        return (usdc * 10_000 + 9_990 - 1) / 9_990;
    }

    function test_owedIsInUsdcUnitsAtPar() public {
        _borrow(legP, 1_000e6);
        // its own USDC covers the debt at par but not at a fee in at the cap: the hub keeps the rest
        uint256 par = 1_000e6;
        assertEq(IAaveLegUnwind(address(legP)).owed(), _gross(par + par * 10 / 10_000 + 1e6) - 1_000e6);
        // a USDS debt of 1,000 and one wei reads as 1,000.000001 USDC, rounded up
        eth.aave.setDebt(address(legP), address(usds), 1_000e18 + 1);
        uint256 debt = 1_000e6 + 1;
        assertEq(IAaveLegUnwind(address(legP)).owed(), _gross(debt + debt * 10 / 10_000 + 1e6) - 1_000e6);
        LegStatus memory st = IAaveLegUnwind(address(legP)).status();
        assertEq(st.owed, IAaveLegUnwind(address(legP)).owed(), "the status's figure");
        assertFalse(st.settled);
        // the holding in USD: its USDC and its USDS at par less the USDS debt, 18 decimals
        (Holding[] memory h,,,,,) = IAaveLegUnwind(address(legP)).holdings();
        assertEq(h[1].asset, Assets.USD);
        assertEq(h[1].quantity, -1, "1,000 USDC less 1,000 USDS and one wei");
        usds.mint(address(legP), 5e17);
        (h,,,,,) = IAaveLegUnwind(address(legP)).holdings();
        assertEq(h[1].quantity, 5e17 - 1, "idle USDS counts at par");
        // the cap is counted, not the fee: at 10 bp in the figure is the same
        psm.setFees(0.001e18, 0);
        assertEq(IAaveLegUnwind(address(legP)).owed(), _gross(debt + debt * 10 / 10_000 + 1e6) - 1_000e6);
        // the aUSDC counts for nothing on this route: it repays only once withdrawn
        eth.aUsdc.mint(address(legP), 5_000e6);
        assertEq(IAaveLegUnwind(address(legP)).owed(), _gross(debt + debt * 10 / 10_000 + 1e6) - 1_000e6);
        // on the direct route it does
        _borrow(legD, 1_000e6);
        eth.aUsdc.mint(address(legD), 5_000e6);
        assertEq(IAaveLegUnwind(address(legD)).owed(), 0);
    }

    // ── the unwind ───────────────────────────────────────────────────────────────────────────────────

    function test_unwindWaitsOnAClosedRouteWithoutQuarantine() public {
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        legP.send(0, 1_000e6, false, 0); // the USDC home: the unwind must repay from the collateral
        relayAll();
        uint256 coll = eth.aWeth.balanceOf(address(legP));
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        psm.setFees(HALTED, HALTED);
        for (uint256 i; i < 4; ++i) {
            vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
            LegStatus memory st = IAaveLegUnwind(address(legP)).status();
            assertFalse(st.settled, "a debt left: not settled");
            assertFalse(st.quarantined, "a debt is no residue");
            assertTrue(st.unwinding);
        }
        assertTrue(AaveV3LegReadings(address(legP)).debtRouteClosed(), "the status reads debt_route_closed");
        assertEq(vUsds.balanceOf(address(legP)), 1_000e18, "every repay failed alike");
        assertEq(eth.aWeth.balanceOf(address(legP)), coll, "the collateral stays supplied");
        // the route opens again: the unwind repays through the receiver, by the same wrapper and cap, and ends
        psm.setFees(0, 0);
        _prices();
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(eth.aave.lastMaxLossBp(), 10, "the receiver held to the owner's cap");
        assertEq(vUsds.balanceOf(address(legP)), 0, "the debt repaid");
        assertTrue(IAaveLegUnwind(address(legP)).status().settled, "settled");
    }

    function test_unwindRepaysAUsdsDebtFromTheLegsUsdc() public {
        _borrow(legP, 1_000e6);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(legP)), 0, "part 1: its own USDC converted and repaid");
        assertTrue(IAaveLegUnwind(address(legP)).status().settled);
    }

    /// A fee in at a 50 bp cap with the leg's cash exactly at par: the hub routes what the fee takes, and
    /// the debt clears from cash, never by the receiver's sale of collateral.
    function test_theHubRoutesTheFeeInAtTheCap() public {
        (Hub h, AaveV3Leg l) = _pair(implP, "psm50", _params(DebtRoutes.PSM, 50));
        relayAll();
        _run(h);
        _supply(l, 2e18);
        _borrow(l, 1_000e6);
        psm.setFees(0.005e18, 0); // 50 bp in: the cap
        assertGt(IAaveLegUnwind(address(l)).owed(), 5e6, "cash at par is short of the fee");
        vm.prank(OWNER);
        _ownerStop(address(h));
        vm.prank(STRANGER);
        IHubUnwind(address(h)).unwindStep();
        assertGe(_usdc(l), 1_005e6, "the hub routed what the fee takes");
        vm.prank(STRANGER);
        IAaveLegUnwind(address(l)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(l)), 0, "the debt repaid");
        assertEq(eth.aave.lastMaxLossBp(), 0, "from cash: the receiver never asked");
    }

    /// aUSDC covering the debt while AAVE refuses its withdrawal: the hub keeps and routes its cash, and
    /// the debt clears from it, the aUSDC left where it is.
    function test_theHubKeepsCashWhileTheAUsdcCannotBeWithdrawn() public {
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        legP.send(0, 1_000e6, false, 0); // its USDC home
        relayAll();
        eth.aUsdc.mint(address(legP), 1_000e6);
        eth.aave.setLiquidity(USDC_ETHEREUM, 0);
        assertGt(IAaveLegUnwind(address(legP)).owed(), 1_000e6, "the aUSDC counts for nothing");
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        vm.prank(STRANGER);
        IHubUnwind(address(hubP)).unwindStep();
        assertGe(_usdc(legP), 1_000e6, "the hub routed its cash");
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(legP)), 0, "the debt repaid from cash");
        assertEq(eth.aave.lastMaxLossBp(), 0, "the receiver never asked");
        assertEq(eth.aUsdc.balanceOf(address(legP)), 1_000e6, "the aUSDC stays");
    }

    // ── a key looping borrow and repay, and loss budgets ─────────────────────────────────────────────

    /// A key looping borrow and repay at a fee within the cap loses the fee each way: charged to the
    /// 24-hour budget, the loop is refused once the budget (1 % of the equity) is spent.
    function test_psmFeeCountsAgainstTheDailyLossBudget() public {
        psm.setFees(0.001e18, 0.001e18); // 10 bp either way: the cap, so the route stays open
        assertFalse(AaveV3LegReadings(address(legP)).debtRouteClosed());
        bool refused;
        uint256 cycles;
        for (; cycles < 60 && !refused; ++cycles) {
            vm.prank(_key());
            try IAaveLegUnwind(address(legP)).borrow(1_000e6) {}
            catch (bytes memory r) {
                assertEq(bytes4(r), AaveV3LegState.OverBudget.selector);
                refused = true;
                break;
            }
            vm.prank(_key());
            try IAaveLegUnwind(address(legP)).repay(1_000e6) {}
            catch (bytes memory r) {
                assertEq(bytes4(r), AaveV3LegState.OverBudget.selector);
                refused = true;
            }
        }
        assertTrue(refused, "the loop is refused within the day");
        assertLt(cycles, 40, "about 2 USD a cycle against a budget of about 50 USD");
        uint256 lost = lossInWindow(address(legP));
        assertGt(lost, 45e8, "the fees were counted");
        // without a fee nothing is charged
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _prices();
        psm.setFees(0, 0);
        uint256 before = lossInWindow(address(legP));
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1_000e6);
        assertEq(lossInWindow(address(legP)), before, "at par: no loss");
    }

    /// The route closed for two days over four steps while the leg holds the USDC that repays its debt;
    /// reopened, the debt repaid from that USDC and the first sale of the collateral refused (the pool
    /// beyond the band): the collateral is not quarantined, and the next step sells it.
    function test_closedRouteDoesNotQuarantineTheCollateral() public {
        _borrow(legP, 1_000e6); // the 1,000 USDC stays at the leg: the headroom part 7 keeps
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        psm.setFees(HALTED, HALTED);
        for (uint256 i; i < 4; ++i) {
            vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        }
        assertEq(vUsds.balanceOf(address(legP)), 1_000e18, "every repay refused");
        assertEq(_usdc(legP), 1_000e6, "the USDC kept for the debt");
        // reopened, with the pool beyond the band
        psm.setFees(0, 0);
        _atOracle(eth, 200);
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(legP)), 0, "part 1 repaid the debt from the leg's USDC");
        assertGt(eth.weth.balanceOf(address(legP)), 0, "the collateral withdrawn, its sale refused");
        LegStatus memory st = IAaveLegUnwind(address(legP)).status();
        assertFalse(st.quarantined, "two days without a debt-free step are no attempts at the collateral");
        assertFalse(st.settled);
        // the pool back inside the band: the collateral sells and the unwind ends
        _atOracle(eth, 0);
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(eth.weth.balanceOf(address(legP)) + eth.aWeth.balanceOf(address(legP)), 0, "sold");
        st = IAaveLegUnwind(address(legP)).status();
        assertTrue(st.settled);
        assertFalse(st.quarantined);
    }

    /// USDS above the debt goes back to USDC at par: after the key's repay; left in place while the
    /// wrapper refuses it (the repay still stands) and swept by the next unwind step; and the receiver is
    /// never asked for more than the debt, so it returns no USDS.
    function test_usdsAboveTheDebtReturnsToUsdc() public {
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 1_500e18); // a gift above the debt
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1);
        assertEq(vUsds.balanceOf(address(legP)), 0, "the gift repaid the debt");
        assertEq(usds.balanceOf(address(legP)), 0, "the rest bought back");
        assertEq(_usdc(legP), 1_500e6, "500 USDC at par");
        // a refused buy-back leaves the USDS, and the repay stands
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 1_200e18);
        psm.setFees(0, HALTED);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1);
        assertEq(vUsds.balanceOf(address(legP)), 0);
        assertEq(usds.balanceOf(address(legP)), 200e18, "left for the next call");
        // the unwind's next step sweeps it once the wrapper converts again, and sends the USDC home
        psm.setFees(0, 0);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(usds.balanceOf(address(legP)), 0, "swept as USDC");
        assertTrue(IAaveLegUnwind(address(legP)).status().settled);
    }

    /// The wrapper failing (its fee in unreadable, or its sale reverting): the USDS the leg holds still
    /// repays, its USDC kept for a later conversion.
    function _idleUsdsRepaysWhileTheWrapperFails(bytes memory failing) internal {
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 400e18);
        vm.mockCallRevert(address(psm), failing, "");
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1_000e6);
        assertEq(vUsds.balanceOf(address(legP)), 600e18, "the USDS held repaid");
        assertEq(usds.balanceOf(address(legP)), 0);
        assertEq(_usdc(legP), 1_000e6, "the USDC kept");
    }

    function test_idleUsdsRepaysWhileTheFeeInIsUnreadable() public {
        _idleUsdsRepaysWhileTheWrapperFails(abi.encodeWithSignature("tin()"));
    }

    function test_idleUsdsRepaysWhileTheSaleReverts() public {
        _idleUsdsRepaysWhileTheWrapperFails(abi.encodeWithSelector(MockPsm.sellGem.selector));
    }

    /// The fee out unreadable after a repay that left USDS above the debt: the repay stands, the USDS
    /// stays for the next call.
    function test_aRepayStandsWhileTheFeeOutIsUnreadable() public {
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 1_200e18);
        vm.mockCallRevert(address(psm), abi.encodeWithSignature("tout()"), "");
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1);
        assertEq(vUsds.balanceOf(address(legP)), 0, "the debt repaid");
        assertEq(usds.balanceOf(address(legP)), 200e18, "left for the next call");
    }

    /// USDS left above the debt while the wrapper refuses to buy it back holds the leg unsettled, then is
    /// quarantined after three refused attempts over a day (then it no longer holds the unwind); once the
    /// wrapper converts again the next step sweeps it home and the quarantine clears.
    function test_idleUsdsHoldsTheUnwindThenIsQuarantined() public {
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 1_200e18);
        psm.setFees(0, HALTED);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1);
        assertEq(vUsds.balanceOf(address(legP)), 0, "the debt repaid");
        assertEq(usds.balanceOf(address(legP)), 200e18, "200 USDS left above it");
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        _atOracle(eth, 0);
        for (uint256 i; i < 3; ++i) {
            if (i > 0) {
                vm.warp(vm.getBlockTimestamp() + 12 hours);
                _prices();
            }
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
            LegStatus memory st = IAaveLegUnwind(address(legP)).status();
            assertEq(usds.balanceOf(address(legP)), 200e18, "the wrapper refuses it");
            assertEq(st.settled, i == 2, "held until quarantined");
            assertEq(st.quarantined, i == 2, "quarantined at the third attempt, a day after the first");
        }
        // the wrapper converts again: swept as USDC and sent home, nothing quarantined
        psm.setFees(0, 0);
        _prices();
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(usds.balanceOf(address(legP)), 0, "swept");
        LegStatus memory end = IAaveLegUnwind(address(legP)).status();
        assertTrue(end.settled);
        assertFalse(end.quarantined);
    }

    /// USDS no wrapper buys back, quarantined once the unwind ended, goes to the owner whole by the leg's
    /// local exit once the registry stopped the group.
    function test_quarantinedUsdsGoesToTheOwnerByTheLocalExit() public {
        _borrow(legP, 1_000e6);
        usds.mint(address(legP), 1_200e18);
        psm.setFees(0, HALTED);
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(1);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        _atOracle(eth, 0);
        for (uint256 i; i < 3; ++i) {
            if (i > 0) {
                vm.warp(vm.getBlockTimestamp() + 12 hours);
                _prices();
            }
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        }
        assertTrue(IAaveLegUnwind(address(legP)).status().quarantined, "quarantined");
        reg.setStopped(GROUP, true);
        vm.prank(STRANGER);
        AaveV3LegUnwindResidue(address(legP)).localExit();
        assertEq(usds.balanceOf(OWNER), 200e18, "the USDS");
        assertEq(usds.balanceOf(address(legP)), 0);
    }

    /// The leg holds the USDS its debt needs and no USDC, the wrapper halted both ways and the pool beyond
    /// the band: the unwind's first part repays from that USDS, needing no conversion and no sale.
    function test_idleUsdsRepaysTheDebtWithNoUsdc() public {
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        legP.send(0, 1_000e6, false, 0); // the borrowed USDC home: none left at the leg
        relayAll();
        usds.mint(address(legP), 1_000e18);
        uint256 coll = eth.aWeth.balanceOf(address(legP));
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        psm.setFees(HALTED, HALTED);
        _atOracle(eth, 500);
        _prices();
        assertEq(_usdc(legP), 0);
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(legP)), 0, "repaid from the idle USDS");
        assertEq(usds.balanceOf(address(legP)), 0);
        assertEq(eth.aWeth.balanceOf(address(legP)) + eth.weth.balanceOf(address(legP)), coll, "nothing sold");
    }

    /// USDS short of the debt and no USDC, the wrapper halted: the held USDS still repays what it covers,
    /// the converter never read, so the debt (and the liquidation it risks) shrinks while the route is shut.
    function test_heldUsdsRepaysInPartWhileTheWrapperHalts() public {
        _borrow(legP, 1_000e6);
        vm.prank(_key());
        legP.send(0, 1_000e6, false, 0);
        relayAll();
        usds.mint(address(legP), 999e18);
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        psm.setFees(HALTED, HALTED);
        _atOracle(eth, 500);
        _prices();
        vm.prank(STRANGER);
        IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        assertEq(vUsds.balanceOf(address(legP)), 1e18, "999 of the 1,000 repaid");
        assertEq(usds.balanceOf(address(legP)), 0);
    }

    /// 0.006 aUSDC its reserve can't pay and 0.006 USDS the wrapper won't buy back: each is under the dust,
    /// together they are not. After a day of failed attempts at each, both are quarantined and the leg
    /// settles, rather than being held open by dust it can never bring home.
    function test_stuckStablecoinDustTogetherIsQuarantined() public {
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        eth.aUsdc.mint(address(legP), 6_000);
        usds.mint(address(legP), 6e15);
        eth.aave.setLiquidity(USDC_ETHEREUM, 0);
        psm.setFees(0, HALTED);
        _atOracle(eth, 0);
        for (uint256 i; i < 3; ++i) {
            if (i > 0) vm.warp(vm.getBlockTimestamp() + 12 hours);
            _prices();
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
        }
        assertEq(eth.aUsdc.balanceOf(address(legP)), 6_000);
        assertEq(usds.balanceOf(address(legP)), 6e15);
        LegStatus memory st = IAaveLegUnwind(address(legP)).status();
        assertTrue(st.settled && st.quarantined, "a day of attempts at each: quarantined");
    }

    /// The key's repay with collateral on `PSM` flash-loans at most the debt at par: no USDS comes back.
    function test_receiverIsAskedForTheDebtAtMost() public {
        _borrow(legP, 1_000e6);
        uint256 maxColl = uint256(1_000e6) * 1e8 * 1e18 * 10_100 / (ETH_PRICE * 1e6 * 10_000);
        vm.prank(_key());
        AaveV3LegMarket(address(legP)).repayWithCollateral(0, 5_000e6, maxColl);
        assertEq(vUsds.balanceOf(address(legP)), 0);
        assertEq(usds.balanceOf(address(legP)), 0, "the receiver returned no USDS");
    }

    /// The key's sales spend most of the 24-hour budget and the equity then falls: a PSM repay at par
    /// still goes through (it charges and checks nothing, as on `DIRECT`), and one at a fee is refused.
    function test_psmRepayAtZeroFeeIsNotBudgeted() public {
        _borrow(legP, 1_000e6);
        eth.weth.mint(address(legP), 3e18); // idle WETH to sell
        _atOracle(eth, 95); // the pool 95 bp under AAVE's price: within the owner's 1 % bound
        vm.prank(_key());
        AaveV3LegMarket(address(legP)).swap(0, true, 3e18, 0);
        assertGt(lossInWindow(address(legP)), 70e8, "about 71 USD of a budget of about 125");
        // most of the USDC home and the asset down by half: the budget left is below what was spent
        vm.prank(_key());
        legP.send(0, 8_000e6, false, 0);
        relayAll();
        eth.aave.setPrice(address(eth.weth), ETH_PRICE / 2, address(eth.wethSource));
        uint256 debt = vUsds.balanceOf(address(legP));
        vm.prank(_key());
        IAaveLegUnwind(address(legP)).repay(400e6);
        assertEq(vUsds.balanceOf(address(legP)), debt - 400e18, "repaid at par: never refused for the budget");
        // at a fee, the conversion is charged and the spent budget refuses it
        psm.setFees(0.001e18, 0);
        vm.prank(_key());
        vm.expectRevert(AaveV3LegState.OverBudget.selector);
        IAaveLegUnwind(address(legP)).repay(400e6);
    }

    /// With no debt left, the collateral counts its attempts: three failed sales over a day quarantine it.
    function test_quarantineArrivesAfterDebtFreeFailures() public {
        vm.prank(OWNER);
        _ownerStop(address(hubP));
        _atOracle(eth, 200); // the pool beyond the band: every sale refused
        for (uint256 i; i < 3; ++i) {
            if (i > 0) {
                vm.warp(vm.getBlockTimestamp() + 12 hours);
                _prices();
            }
            vm.prank(STRANGER);
            IAaveLegUnwind(address(legP)).unwindStep(0, 0);
            LegStatus memory st = IAaveLegUnwind(address(legP)).status();
            assertEq(st.quarantined, i == 2, "quarantined at the third failure, a day after the first");
            assertEq(st.settled, i == 2);
        }
        assertGt(eth.weth.balanceOf(address(legP)), 0, "the collateral stays the leg's");
    }

    function test_directPathsUnchanged() public {
        // a DIRECT leg on a market with the pair never calls the wrapper, and reads as before
        vm.expectCall(address(psm), bytes(""), 0);
        _borrow(legD, 1_000e6);
        vm.startPrank(_key());
        IAaveLegUnwind(address(legD)).repay(250e6);
        vm.stopPrank();
        assertEq(eth.vDebt.balanceOf(address(legD)), 750e6);
        assertFalse(AaveV3LegReadings(address(legD)).debtRouteClosed());
        assertEq(IAaveLegUnwind(address(legD)).owed(), 0);
        (Holding[] memory h,,,,,) = IAaveLegUnwind(address(legD)).holdings();
        assertEq(h[1].quantity, 0, "750 USDC less a USDC debt of 750");
        // and a leg on the market without the pair borrows and repays USDC exactly as it did
        _run(hubE);
        _supply(legE, 1e18);
        _borrow(legE, 1_000e6);
        assertEq(eth.vDebt.balanceOf(address(legE)), 1_000e6);
        assertEq(MockERC20(USDC_ETHEREUM).balanceOf(address(legE)), 1_000e6);
        vm.prank(_key());
        IAaveLegUnwind(address(legE)).repay(1_000e6);
        assertEq(eth.vDebt.balanceOf(address(legE)), 0);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    function _impl(AaveDeployment memory d) internal returns (AaveV3Leg) {
        return implOf(d);
    }

    function _params(uint8 route, uint16 cap) internal view returns (bytes memory) {
        return abi.encode(AaveLegParams(1.2e18, 100, 100, 10, poolsOf(eth.pool), route, cap));
    }

    /// A strategy beside its hub on Ethereum, its AAVE leg of code `impl` on parameters `params`.
    function _pair(AaveV3Leg impl, bytes32, bytes memory params) internal returns (Hub h, AaveV3Leg l) {
        (address hAt, address lAt) =
            makeLeg(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl), profileOf(eth, 30), params);
        (h, l) = (Hub(hAt), AaveV3Leg(payable(lAt)));
    }

    function _supply(AaveV3Leg l, uint256 amount) internal {
        eth.weth.mint(address(l), amount);
        vm.prank(_key());
        l.supply(amount);
    }

    function _borrow(AaveV3Leg l, uint256 amount) internal {
        vm.prank(_key());
        IAaveLegUnwind(address(l)).borrow(amount);
    }

    function _usdc(AaveV3Leg l) internal view returns (uint256) {
        return MockERC20(USDC_ETHEREUM).balanceOf(address(l));
    }

    /// A deployment naming the wrapper `w` (the receiver pinning it) is refused.
    function _refusedWith(MockPsm w) internal {
        AaveDeployment memory d = dp;
        d.psm = address(w);
        eth.aave.setPsm(address(w));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegReadings).creationCode, abi.encode(d)));
        eth.aave.setPsm(address(psm));
    }
}
