// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Domains, lossInWindow} from "./Helpers.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {AaveModules, AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegLever} from "../src/AaveV3LegLever.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {AaveV3LegRewards} from "../src/AaveV3LegRewards.sol";
import {AaveV3LegUnwindDebt} from "../src/AaveV3LegUnwindDebt.sol";
import {AaveV3LegUnwindResidue} from "../src/AaveV3LegUnwindResidue.sol";
import {MemberBase} from "../src/MemberBase.sol";
import {MemberState} from "../src/MemberState.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";

/*
 * The AAVE V3 leg's family fits 20,480 bytes of runtime code each, read from the compiler's own output.
 */
contract AaveSizesTest is Test {
    uint256 internal constant LIMIT = 20_480;

    function _runtime(string memory name) internal view returns (uint256) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        return vm.parseJsonBytes(json, ".deployedBytecode.object").length;
    }

    function test_aave_family_sizes() public view {
        string[7] memory family = [
            "AaveV3Leg",
            "AaveV3LegMarket",
            "AaveV3LegUnwindDebt",
            "AaveV3LegUnwindResidue",
            "AaveV3LegReadings",
            "AaveV3LegRewards",
            "LegOwner"
        ];
        for (uint256 i; i < family.length; ++i) {
            uint256 size = _runtime(family[i]);
            assertGt(size, 0, family[i]);
            assertLe(size, LIMIT, family[i]);
        }
    }
}

/*
 * What moved keeps its guards: through the leg, a stranger meets each moved selector's old refusal (none
 * falls to the owner module's `Unsupported`); the moved views answer through the leg as before; each new
 * module, and the leg's logic, refuses a call at its own address; the leg takes only the modules whose
 * code it pins.
 */
contract AaveSplitTest is AaveWorld {
    function _u(AaveV3Leg l) internal pure returns (IAaveLegUnwind) {
        return IAaveLegUnwind(address(l));
    }

    function test_moved_selectors_keep_their_guards() public {
        _run(hubE);
        _run(hubA);
        on(Domains.ETHEREUM);
        vm.startPrank(STRANGER);
        // the unwind debt module's: the leg's own call only; the key's repay
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u(legE).unwindPart(7, 0);
        vm.expectRevert(MemberState.NotExecution.selector);
        _u(legE).repay(1e6);
        // the unwind residue module's: only while unwinding or revoked; the key's send and collateral off
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u(legE).unwindStep(0, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        _u(legE).sendHome();
        vm.expectRevert(MemberState.NotExecution.selector);
        _u(legE).collateralOff(USDC_ETHEREUM);
        vm.expectRevert(MemberState.NotExecution.selector);
        legE.send(0, 1e6, false, 0);
        // the rewards module's: without a path, refused; with one, the key's while the leg runs
        vm.expectRevert(AaveV3LegState.NoRewards.selector);
        rw(legE).claimRewards();
        vm.stopPrank();
        on(Domains.ARBITRUM);
        vm.startPrank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        rw(legA).rewardPart(8);
        vm.expectRevert(MemberState.NotExecution.selector);
        rw(legA).claimRewards();
        vm.expectRevert(MemberState.NotExecution.selector);
        rw(legA).claimMerkl(new address[](0), new uint256[](0), new bytes32[][](0));
        vm.expectRevert(MemberState.NotExecution.selector);
        rw(legA).swapReward(1, 0);
        vm.stopPrank();
    }

    function test_moved_views_answer_through_the_leg() public {
        (uint64 floor,,,, bool paused) = legE.limits();
        assertEq(floor, 1.2e18);
        assertFalse(paused);
        assertEq(lossInWindow(address(legE)), 0);
        (address[2] memory sources, address reward,,,,,) = rw(legA).rewardPins();
        assertEq(sources[0], address(rewards));
        assertEq(reward, address(arb));
        (uint256 n, uint24[4] memory fees) =
            rw(legE).checkPools(address(eth.weth), poolsOf(eth.pool), 100);
        assertEq(n, 1);
        assertEq(fees[0], 500);
        rw(legE).checkSource(address(eth.weth), address(0), address(0));
        assertFalse(rw(legE).peggedLive(address(eth.wethSource), ETH_PRICE, address(0), address(0)));
    }

    function test_new_modules_never_run_on_their_own() public {
        vm.startPrank(STRANGER);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IAaveLegUnwind(address(eth.unwindDebt)).unwindPart(7, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        IAaveLegUnwind(address(eth.unwindResidue)).sendHome();
        vm.expectRevert(MemberState.NotAllowed.selector);
        IAaveLegUnwind(address(eth.unwindDebt)).repay(1);
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3Leg(payable(address(eth.unwindResidue))).send(0, 1, false, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        arbm.rewards.claimRewards();
        vm.expectRevert(MemberState.NotAllowed.selector);
        arbm.rewards.rewardPins();
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.rewards.checkPools(address(eth.weth), poolsOf(eth.pool), 100);
        vm.expectRevert(MemberState.NotAllowed.selector);
        AaveV3LegReadings(address(eth.readings)).limits();
        // the leg's logic forwards to modules that refuse to read it
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.impl.send(0, 1, false, 0);
        vm.expectRevert(MemberState.NotAllowed.selector);
        eth.impl.limits();
        vm.stopPrank();
    }

    function test_the_leg_pins_each_new_modules_code() public {
        AaveModules memory m = modulesOf(eth);
        m.unwindDebtHash = bytes32(uint256(1));
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        m = modulesOf(eth);
        m.unwindResidueHash = address(eth.unwindDebt).codehash;
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        m = modulesOf(eth);
        m.rewards = address(eth.readings);
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        // a rewards module of another market's deployment
        m = modulesOf(eth);
        (m.rewards, m.rewardsHash) = (address(arbm.rewards), address(arbm.rewards).codehash);
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        // the lever module of another market's deployment, and a lever hash that is not its code's
        m = modulesOf(eth);
        (m.lever, m.leverHash) = (address(arbm.lever), address(arbm.lever).codehash);
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        m = modulesOf(eth);
        m.leverHash = address(eth.market).codehash;
        vm.expectRevert(MemberBase.BadModule.selector);
        new AaveV3Leg(eth.d, m);
        // each new module checks its deployment as the others do
        AaveDeployment memory bad = eth.d;
        bad.maxOracleBoundBp = 0;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegUnwindDebt).creationCode, abi.encode(bad)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegUnwindResidue).creationCode, abi.encode(bad)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegRewards).creationCode, abi.encode(bad)));
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegLever).creationCode, abi.encode(bad)));
        AaveV3Leg ok = new AaveV3Leg(eth.d, modulesOf(eth));
        assertEq(ok.UNWIND_DEBT(), address(eth.unwindDebt));
        assertEq(ok.UNWIND_RESIDUE(), address(eth.unwindResidue));
        assertEq(ok.REWARDS(), address(eth.rewards));
        assertEq(ok.LEVER(), address(eth.lever));
        assertEq(AaveV3LegRewards(address(eth.rewards)).DEPLOYMENT(), keccak256(abi.encode(eth.d)));
    }
}
