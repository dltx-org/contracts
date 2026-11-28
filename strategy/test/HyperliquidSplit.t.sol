// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {HyperCoreWorld} from "./fixtures/HyperCoreWorld.sol";
import {Domains} from "./Helpers.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegState, HyperliquidModules} from "../src/HyperliquidLegState.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";

/*
 * The Hyperliquid leg and its modules fit 20,480 bytes of runtime code each, read from the compiler's own
 * output.
 */
contract HyperliquidSizesTest is Test {
    uint256 internal constant LIMIT = 20_480;

    function _runtime(string memory name) internal view returns (uint256) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        return vm.parseJsonBytes(json, ".deployedBytecode.object").length;
    }

    function test_hyperliquid_family_sizes() public view {
        string[5] memory family =
            ["HyperliquidLeg", "HyperliquidLegRoute", "HyperliquidLegUnwind", "HyperliquidLegMargin", "LegOwner"];
        for (uint256 i; i < family.length; ++i) {
            uint256 size = _runtime(family[i]);
            assertGt(size, 0, family[i]);
            assertLe(size, LIMIT, family[i]);
        }
    }
}

/*
 * What moved keeps its guards: through the leg, a stranger meets each moved selector's old refusal (none
 * falls to the owner module's `Unsupported`); the moved views answer through the leg as before; the
 * margin module, and the leg's logic, refuse a call at their own address; the leg takes only the margin
 * module whose code and deployment it pins.
 */
contract HyperliquidSplitTest is HyperCoreWorld {
    function test_moved_selectors_keep_their_guards() public {
        on(Domains.HYPEREVM);
        vm.startPrank(STRANGER);
        vm.expectRevert(MemberState.NotExecution.selector);
        mg(legH).toMargin(1e6);
        vm.expectRevert(MemberState.NotExecution.selector);
        mg(legH).fromMargin(1e6);
        vm.expectRevert(MemberState.NotExecution.selector);
        mg(legH).prime();
        vm.expectRevert(MemberState.NotExecution.selector);
        mg(legH).prepareAndApproveReferral(bytes32(0));
        vm.stopPrank();
    }

    function test_moved_views_answer_through_the_leg() public {
        on(Domains.HYPEREVM);
        assertEq(mg(legH).referralAttempts(), 0);
        vm.expectRevert();
        mg(legH).referralAttempt(0);
        (uint16 orderBp,,,, uint16 lev,,) = legH.limits();
        assertEq(orderBp, ORDER_BP);
        assertEq(lev, 1_000);
    }

    function test_the_margin_module_never_runs_on_its_own() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.toMargin(1);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.fromMargin(1);
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.prime();
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.prepareAndApproveReferral(bytes32(0));
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.referralAttempts();
        vm.expectRevert(MemberState.NotAllowed.selector);
        hcMargin.referralAttempt(0);
        // the leg's logic forwards to modules that refuse to run on it
        vm.expectRevert(MemberState.NotAllowed.selector);
        mg(hcImpl).toMargin(1);
        vm.expectRevert(MemberState.NotAllowed.selector);
        mg(hcImpl).referralAttempts();
        vm.stopPrank();
    }

    function test_the_leg_pins_the_margin_modules_code_and_deployment() public {
        HyperliquidModules memory m = hcModules(address(route), address(hcUnwind));
        m.marginHash = bytes32(uint256(1));
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, m)));
        m = hcModules(address(route), address(hcUnwind));
        (m.margin, m.marginHash) = (address(arbm.market), address(arbm.market).codehash);
        vm.expectRevert(MemberBase.BadModule.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLeg).creationCode, abi.encode(USDC_HYPEREVM, m)));
        // a margin module of another deployment
        vm.expectRevert(HyperliquidLegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(HyperliquidLegMargin).creationCode, abi.encode(USDC_ARBITRUM)));
        assertEq(hcImpl.MARGIN(), address(hcMargin));
        assertEq(hcMargin.DEPLOYMENT(), hcImpl.DEPLOYMENT());
    }
}
