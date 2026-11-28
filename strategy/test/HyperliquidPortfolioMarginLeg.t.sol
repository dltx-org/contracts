// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {PortfolioMarginWorld} from "./fixtures/PortfolioMarginWorld.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {HyperliquidLegUnwind} from "../src/HyperliquidLegUnwind.sol";
import {IHyperliquidPortfolioMarginLegMargin, IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {HyperliquidPortfolioMarginLeg} from "../src/HyperliquidPortfolioMarginLeg.sol";
import {HyperliquidPortfolioMarginLegRoute} from "../src/HyperliquidPortfolioMarginLegRoute.sol";
import {HyperliquidPortfolioMarginLegState, HyperliquidPortfolioMarginModules, HyperliquidPortfolioMarginStore} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {MemberTypes, HyperliquidPortfolioMarginLegParams, HyperliquidPortfolioMarginSection, Profile} from "../src/Types.sol";

contract HyperliquidPortfolioMarginLegTest is PortfolioMarginWorld {
    // ── the world ────────────────────────────────────────────────────────────────────────────────────

    function test_theWorldCreatesTheStrategy() public {
        on(Domains.HYPEREVM);
        assertEq(legP.MEMBER_TYPE(), MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN);
        (address owner,,,, address[] memory links,) = legP.memberInfo();
        assertEq(owner, OWNER);
        assertEq(links.length, 1);
        assertEq(links[0], address(hubP));
        assertEq(abi.encode(legP.section()), abi.encode(portfolioMarginSection()));
        assertEq(abi.encode(legP.limits()), abi.encode(portfolioMarginParams()));
        // the creation's run reached the leg, which read itself flat
        (uint64 runEpoch,,,,,,) = legP.control();
        assertEq(runEpoch, 1);
        assertTrue(IHyperliquidPortfolioMarginLegUnwind(address(legP)).runAdmissible());
        // the hub on Arbitrum heard the leg's READY
        on(Domains.ARBITRUM);
        assertTrue(hubP.ready(0));
    }

    /// The owner's next run reaches the leg on HyperEVM.
    function test_aRunReachesTheLeg() public {
        _run();
        (uint64 runEpoch, uint64 group,,,,,) = legP.control();
        assertEq(runEpoch, 2);
        assertEq(group, GROUP);
    }

    function test_theNamespaceIsAtItsErc7201Slot() public pure {
        bytes32 id = keccak256("dltx.strategy.hyperliquid-portfolio-margin");
        bytes32 slot = keccak256(abi.encode(uint256(id) - 1)) & ~bytes32(uint256(0xff));
        assertEq(HyperliquidPortfolioMarginStore.SLOT, slot);
    }

    // ── the deployment ───────────────────────────────────────────────────────────────────────────────

    function test_theDeploymentIsItsOwnNotTheType3Legs() public {
        on(Domains.HYPEREVM);
        bytes32 own = keccak256(abi.encode(MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN, USDC_HYPEREVM));
        assertEq(portfolioMarginImpl.DEPLOYMENT(), own);
        assertEq(portfolioMarginRoute.DEPLOYMENT(), own);
        assertTrue(portfolioMarginImpl.DEPLOYMENT() != new HyperliquidLegRoute(USDC_HYPEREVM).DEPLOYMENT());
    }

    function test_aModuleBuiltForType3IsRefused() public {
        on(Domains.HYPEREVM);
        address r3 = address(new HyperliquidLegRoute(USDC_HYPEREVM));
        address u3 = address(new HyperliquidLegUnwind(USDC_HYPEREVM));
        address m3 = address(new HyperliquidLegMargin(USDC_HYPEREVM));
        _refusedModules(portfolioMarginModules(r3, address(portfolioMarginUnwind), address(portfolioMarginMargin)));
        _refusedModules(portfolioMarginModules(address(portfolioMarginRoute), u3, address(portfolioMarginMargin)));
        _refusedModules(portfolioMarginModules(address(portfolioMarginRoute), address(portfolioMarginUnwind), m3));
        // a module hash that is not its code's
        HyperliquidPortfolioMarginModules memory m = portfolioMarginModules(address(portfolioMarginRoute), address(portfolioMarginUnwind), address(portfolioMarginMargin));
        m.routeHash = keccak256("other");
        _refusedModules(m);
    }

    function _refusedModules(HyperliquidPortfolioMarginModules memory m) internal {
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidPortfolioMarginLeg).creationCode, abi.encode(USDC_HYPEREVM, m)));
    }

    function test_aUsdcOtherThanHyperEvmsIsRefused() public {
        vm.expectRevert(HyperliquidPortfolioMarginLegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidPortfolioMarginLegRoute).creationCode, abi.encode(USDC_ARBITRUM)));
    }

    // ── the routing ──────────────────────────────────────────────────────────────────────────────────

    /// Every module's selector reaches its module: the stubs' refusals and the views prove where each went.
    function test_eachSelectorReachesItsModule() public {
        on(Domains.HYPEREVM);
        assertEq(IHyperliquidPortfolioMarginLegUnwind(address(legP)).owed(), 0);
        HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory f = IHyperliquidPortfolioMarginLegRoute(address(legP)).inFlight();
        assertEq(f.l1At + f.cutL1At + f.spotSteps + f.perpSteps, 0);
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        assertEq(core.abstraction(address(legP)), 3);
        // the local exit's gate: the leg is not revoked
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidPortfolioMarginLegMargin(address(legP)).localExit();
        // the unwind's gate: the leg is neither unwinding nor revoked
        vm.expectRevert(MemberState.NotAllowed.selector);
        IHyperliquidPortfolioMarginLegUnwind(address(legP)).unwindStep();
        // checkCreation is the leg's own call at its creation, never routed: the owner module refuses it
        vm.expectRevert();
        IHyperliquidPortfolioMarginLegRoute(address(legP)).checkCreation(portfolioMarginSection(), bytes32(0), bytes32(0), "");
    }

    // ── the flat read ────────────────────────────────────────────────────────────────────────────────

    /// Flat in the standard mode with no borrow-lend state (the venue's read fails); a USDC or HYPE loan,
    /// a perp position, or a position that can't be read, is not. The perp account's summary is not
    /// read: the leg trades no other perp.
    function test_runAdmissibleReadsTheLoanAndThePosition() public {
        on(Domains.HYPEREVM);
        IHyperliquidPortfolioMarginLegUnwind u = IHyperliquidPortfolioMarginLegUnwind(address(legP));
        assertTrue(u.runAdmissible());
        core.setBorrowLend(address(legP), 0, 1, 0);
        assertFalse(u.runAdmissible());
        core.setBorrowLendEmpty(address(legP), 0);
        assertTrue(u.runAdmissible());
        core.setBorrowLend(address(legP), HYPE, 1, 0);
        assertFalse(u.runAdmissible());
        core.setBorrowLend(address(legP), HYPE, 0, 5e8);
        assertTrue(u.runAdmissible());
        core.setPosition(address(legP), uint16(PERP), -100);
        assertFalse(u.runAdmissible());
        core.setPosition(address(legP), uint16(PERP), 0);
        core.setDexRefused(0, true);
        assertTrue(u.runAdmissible());
        vm.etch(address(0x800), hex"fe");
        assertFalse(u.runAdmissible());
    }

    /// In portfolio margin a borrow-lend read that fails is not flat.
    function test_aFailedLoanReadIsNotFlatInPortfolioMargin() public {
        on(Domains.HYPEREVM);
        _setExited(false);
        assertFalse(IHyperliquidPortfolioMarginLegUnwind(address(legP)).runAdmissible());
        core.setBorrowLendEmpty(address(legP), 0);
        assertFalse(IHyperliquidPortfolioMarginLegUnwind(address(legP)).runAdmissible()); // HYPE's read still fails
        core.setBorrowLendEmpty(address(legP), HYPE);
        assertTrue(IHyperliquidPortfolioMarginLegUnwind(address(legP)).runAdmissible());
        core.setBorrowLendRefused(address(legP), 0);
        assertFalse(IHyperliquidPortfolioMarginLegUnwind(address(legP)).runAdmissible());
    }

    /// `exited` is the namespace's last field: found by its value, set at creation.
    function _setExited(bool v) internal {
        bytes32 slot = _exitedSlot();
        bytes32 w = vm.load(address(legP), slot);
        assertEq(uint256(w) & 0xff, 1, "exited at creation");
        vm.store(address(legP), slot, v ? w : bytes32(uint256(w) & ~uint256(0xff)));
    }

    /// The slot of `exited`: the section (3 words), the params (1), the mode (1), the in flight (3), the
    /// budget (1), the pacing (1), then `exited`.
    function _exitedSlot() internal pure returns (bytes32) {
        return bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 10);
    }

    // ── creation: the section ────────────────────────────────────────────────────────────────────────

    function test_aValidSectionAndParamsAreAccepted() public {
        address leg = this.makePortfolioMarginLeg(address(portfolioMarginImpl), portfolioMarginProfileOf(portfolioMarginSection()), portfolioMarginParamsBytes(portfolioMarginParams()));
        on(Domains.HYPEREVM);
        assertEq(HyperliquidPortfolioMarginLeg(payable(leg)).MEMBER_TYPE(), MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN);
    }

    function test_aPerpCoinTheVenueDoesNotListIsRefused() public {
        core.setCoin(PERP, "HYPX");
        _profileRefused(portfolioMarginProfileOf(portfolioMarginSection()));
    }

    function test_aPerpSzDecimalsTheVenueDoesNotListIsRefused() public {
        HyperliquidPortfolioMarginSection memory s = portfolioMarginSection();
        s.perpSzDecimals = 3;
        _profileRefused(portfolioMarginProfileOf(s));
    }

    function test_aSpotPairOfOtherTokensIsRefused() public {
        core.setSpotBase(PAIR, 151);
        _profileRefused(portfolioMarginProfileOf(portfolioMarginSection()));
        core.setSpotBase(PAIR, HYPE);
        // the section naming another token than HYPE
        HyperliquidPortfolioMarginSection memory s = portfolioMarginSection();
        s.spotToken = 151;
        core.setSpotBase(PAIR, 151);
        tokens.setToken(151, "HYPE", 2, 8);
        _profileRefused(portfolioMarginProfileOf(s));
    }

    function test_aSpotSzDecimalsTheVenueDoesNotListIsRefused() public {
        tokens.setToken(HYPE, "HYPE", 3, 8);
        _profileRefused(portfolioMarginProfileOf(portfolioMarginSection()));
        // the venue's 3 and the section's 3 agree, yet the leg prices spot in 2 only
        HyperliquidPortfolioMarginSection memory s = portfolioMarginSection();
        s.spotSzDecimals = 3;
        _profileRefused(portfolioMarginProfileOf(s));
    }

    function test_aSpotTokenOfAnotherNameIsRefused() public {
        tokens.setToken(HYPE, "PURR", 2, 8);
        _profileRefused(portfolioMarginProfileOf(portfolioMarginSection()));
    }

    function test_aZeroLargestOrderOrCeilingIsRefused() public {
        HyperliquidPortfolioMarginSection memory s = portfolioMarginSection();
        s.maxOrderSz = 0;
        _profileRefused(portfolioMarginProfileOf(s));
        s = portfolioMarginSection();
        s.maxShortNtlCeil = 0;
        _profileRefused(portfolioMarginProfileOf(s));
    }

    /// A largest order whose size in 10^-8 units would not fit a uint64 is refused; the bound itself passes.
    function test_aLargestOrderPastTheBoundIsRefused() public {
        HyperliquidPortfolioMarginSection memory s = portfolioMarginSection();
        s.maxOrderSz = 1e11 + 1;
        _profileRefused(portfolioMarginProfileOf(s));
        s.maxOrderSz = type(uint64).max;
        _profileRefused(portfolioMarginProfileOf(s));
    }

    function test_aProfileOfAnotherUnderlyingOrHoldingIsRefused() public {
        Profile memory p = portfolioMarginProfileOf(portfolioMarginSection());
        p.underlying = bytes32("ETH");
        _profileRefused(p);
        p = portfolioMarginProfileOf(portfolioMarginSection());
        p.sections[0].holding = keccak256("dltx.asset.ETH");
        _profileRefused(p);
    }

    function test_aReadTheVenueRefusesRefusesTheProfile() public {
        vm.etch(TOKEN_INFO, hex"5f5ffd"); // every read reverts
        _profileRefused(portfolioMarginProfileOf(portfolioMarginSection()));
    }

    function _profileRefused(Profile memory p) internal {
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makePortfolioMarginLeg(address(portfolioMarginImpl), p, portfolioMarginParamsBytes(portfolioMarginParams()));
    }

    // ── creation: the owner's bounds ─────────────────────────────────────────────────────────────────

    function test_theRatioCapIsAtMostItsCeiling() public {
        HyperliquidPortfolioMarginLegParams memory p = portfolioMarginParams();
        p.maxRatioBp = 8_500;
        _valid(p);
        p.maxRatioBp = 8_501;
        _refused(p);
        p.maxRatioBp = 0;
        _refused(p);
    }

    function test_theShortNotionalIsAtMostTheSectionsCeiling() public {
        HyperliquidPortfolioMarginLegParams memory p = portfolioMarginParams();
        p.maxShortNtl = NTL_CEIL;
        _valid(p);
        p.maxShortNtl = NTL_CEIL + 1;
        _refused(p);
        p.maxShortNtl = 0;
        _refused(p);
    }

    function test_theBandsAreWithinTenBpToTenPercent() public {
        HyperliquidPortfolioMarginLegParams memory p = portfolioMarginParams();
        (p.orderBoundBp, p.growBoundBp, p.reduceBoundBp) = (1_000, 1_000, 500);
        _valid(p);
        p = portfolioMarginParams();
        p.orderBoundBp = 1_001;
        _refused(p);
        p = portfolioMarginParams();
        (p.orderBoundBp, p.growBoundBp, p.reduceBoundBp) = (10, 10, 10);
        _valid(p);
        p.orderBoundBp = 9;
        _refused(p);
        p = portfolioMarginParams();
        p.growBoundBp = 9;
        _refused(p);
        p = portfolioMarginParams();
        p.reduceBoundBp = 9;
        _refused(p);
        // a band wider than the order bound
        p = portfolioMarginParams();
        p.growBoundBp = p.orderBoundBp + 1;
        _refused(p);
        p = portfolioMarginParams();
        p.reduceBoundBp = p.orderBoundBp + 1;
        _refused(p);
    }

    function test_theReduceBandIsAtMostFivePercent() public {
        HyperliquidPortfolioMarginLegParams memory p = portfolioMarginParams();
        (p.orderBoundBp, p.reduceBoundBp) = (1_000, 500);
        _valid(p);
        p.reduceBoundBp = 501;
        _refused(p);
    }

    function test_theFeesAndTheMismatchAreWithinTheirCaps() public {
        HyperliquidPortfolioMarginLegParams memory p = portfolioMarginParams();
        (p.fastFeeCapBp, p.feeBudgetBp, p.maxMismatchBp) = (50, 500, 10_000);
        _valid(p);
        p = portfolioMarginParams();
        p.fastFeeCapBp = 51;
        _refused(p);
        p = portfolioMarginParams();
        p.feeBudgetBp = 0;
        _refused(p);
        p = portfolioMarginParams();
        p.feeBudgetBp = 501;
        _refused(p);
        p = portfolioMarginParams();
        p.maxMismatchBp = 10_001;
        _refused(p);
    }

    function test_paramsNotEightWordsAreRefused() public {
        bytes memory b = portfolioMarginParamsBytes(portfolioMarginParams());
        _refusedBytes(abi.encodePacked(b, uint256(0)));
        bytes memory short = new bytes(224);
        _refusedBytes(short);
    }

    function _valid(HyperliquidPortfolioMarginLegParams memory p) internal {
        this.makePortfolioMarginLeg(address(portfolioMarginImpl), portfolioMarginProfileOf(portfolioMarginSection()), portfolioMarginParamsBytes(p));
    }

    function _refused(HyperliquidPortfolioMarginLegParams memory p) internal {
        _refusedBytes(portfolioMarginParamsBytes(p));
    }

    function _refusedBytes(bytes memory params) internal {
        vm.expectRevert(HyperliquidPortfolioMarginLegState.BadParams.selector);
        this.makePortfolioMarginLeg(address(portfolioMarginImpl), portfolioMarginProfileOf(portfolioMarginSection()), params);
    }

    // ── the forward ──────────────────────────────────────────────────────────────────────────────────

    function test_theForwardIsTheExecutionKeys() public {
        _run();
        _usdcP().mint(address(legP), 100e6);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        legP.send(0, 100e6, false, 0);
        vm.prank(_key());
        legP.send(0, 100e6, false, 0);
        (uint256[4] memory sent,,) = legP.counters();
        assertEq(sent[0], 100e6);
    }

    /// A fast forward pays at most the fast fee cap (10 bp), and Circle's fees at most the 24-hour budget
    /// (1 %) of the account's cash value.
    function test_theForwardIsFeeCapped() public {
        _run();
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        vm.expectRevert(MemberState.FeeAboveCap.selector);
        legP.send(0, 100e6, true, 100_001);
        vm.prank(_key());
        legP.send(0, 100e6, true, 100_000);
    }

    /// The budget is a share of the account's cash value before the send: DEX 0's account value, USDC
    /// supplied less USDC borrowed, the leg's own USDC; its HYPE never. At 1 bp: $1,000 + $2,000 − $1,500
    /// + $200 = $1,700 allows 0.17 USDC; after $100 left, $1,600 allows 0.16 in all.
    function test_theFeeBudgetIsAShareOfTheCashValue() public {
        _run();
        _setFeeBudgetBp(1);
        core.setMargin(0, address(legP), 1_000e6, 0, 0);
        core.setBorrowLend(address(legP), 0, 1_500e8, 2_000e8);
        core.setBorrowLend(address(legP), HYPE, 0, 1_000e8);
        _usdcP().mint(address(legP), 200e6);
        vm.prank(_key());
        legP.send(0, 100e6, true, 100_000);
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legP.send(0, 100e6, true, 60_001);
        vm.prank(_key());
        legP.send(0, 100e6, true, 60_000);
    }

    /// With no borrow-lend state for USDC (the standard mode) the budget reads spot USDC instead: $100 on
    /// spot and the leg's $100 allow 0.02 USDC at 1 bp.
    function test_theFeeBudgetReadsSpotUsdcWithNoLoanState() public {
        _run();
        _setFeeBudgetBp(1);
        core.setSpot(address(legP), 0, 100e8);
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legP.send(0, 50e6, true, 20_001);
        vm.prank(_key());
        legP.send(0, 50e6, true, 20_000);
    }

    /// A loan above the cash counts as nothing, never below zero: only the leg's $100 counts.
    function test_theFeeBudgetNeverCountsBelowZero() public {
        _run();
        _setFeeBudgetBp(1);
        core.setBorrowLend(address(legP), 0, 1_000e8, 0);
        _usdcP().mint(address(legP), 100e6);
        vm.prank(_key());
        vm.expectRevert(MemberState.OverFeeBudget.selector);
        legP.send(0, 50e6, true, 10_001);
        vm.prank(_key());
        legP.send(0, 50e6, true, 10_000);
    }

    /// The fee budget in the leg's storage: the params' word (the namespace's fourth), its fifth uint16.
    function _setFeeBudgetBp(uint16 bp) internal {
        bytes32 slot = bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 3);
        uint256 w = uint256(vm.load(address(legP), slot));
        w = (w & ~(uint256(0xffff) << 64)) | (uint256(bp) << 64);
        vm.store(address(legP), slot, bytes32(w));
        assertEq(legP.limits().feeBudgetBp, bp);
    }

    // ── HYPE ─────────────────────────────────────────────────────────────────────────────────────────

    function test_hypeArrivesFromHyperCoreOnly() public {
        on(Domains.HYPEREVM);
        vm.deal(STRANGER, 1 ether);
        vm.prank(STRANGER);
        (bool ok,) = address(legP).call{value: 1}("");
        assertFalse(ok);
        vm.deal(0x2222222222222222222222222222222222222222, 1 ether);
        vm.prank(0x2222222222222222222222222222222222222222);
        (ok,) = address(legP).call{value: 1}("");
        assertTrue(ok);
    }

    /// HYPE reaches HyperCore only once the account exists, and only from the key while running.
    function test_topUpHypeWaitsForTheCoreAccount() public {
        _run();
        vm.deal(address(legP), 1 ether);
        vm.prank(_key());
        vm.expectRevert(HyperliquidPortfolioMarginLeg.NoCoreAccount.selector);
        legP.topUpHype(1e15);
        core.setExists(address(legP), true);
        vm.prank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        legP.topUpHype(1e15);
        vm.prank(_key());
        legP.topUpHype(1e15);
        assertEq(address(legP).balance, 1 ether - 1e15);
    }
}
