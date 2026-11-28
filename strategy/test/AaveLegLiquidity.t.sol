// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "./Helpers.sol";
import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../src/AaveV3LegReadings.sol";
import {AaveV3LegUnwindDebt} from "../src/AaveV3LegUnwindDebt.sol";
import {MemberState} from "../src/MemberState.sol";
import {Assets, MemberTypes, Profile} from "../src/Types.sol";

/// The unwind debt module with its read of a reserve's cash exposed.
contract AvailableProbe is AaveV3LegUnwindDebt {
    constructor(AaveDeployment memory d) AaveV3LegUnwindDebt(d) {}

    function available(address asset, address aToken) external view returns (uint256) {
        return _available(asset, aToken);
    }
}

/*
 * How the family leg reads a reserve's withdrawable cash, as its deployment says: the pool's virtual
 * accounting (AAVE 3.1 and later) or the underlying the aToken holds (AAVE 3.0 and its forks). A
 * deployment saying either is refused on a pool that answers otherwise, and a profile's reserve must
 * keep virtual accounting exactly when the deployment reads it.
 */
contract AaveLegLiquidityTest is AaveWorld {
    function test_deploymentRefusesVirtualOnV30Pool() public {
        eth.aave.setNoVirtual(true);
        AaveDeployment memory d = eth.d;
        assertTrue(d.virtualLiquidity);
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
        d.memberType = MemberTypes.SPARK_ETHEREUM; // the type reading the aToken's holding
        d.virtualLiquidity = false;
        new AaveV3LegMarket(d);
    }

    function test_deploymentRefusesBalanceOnV31Pool() public {
        AaveDeployment memory d = eth.d;
        d.memberType = MemberTypes.SPARK_ETHEREUM; // the type reading the aToken's holding
        d.virtualLiquidity = false;
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
    }

    function test_availableReadsATokenBalanceWithoutVirtual() public {
        eth.weth.mint(address(eth.aWeth), 3e18);
        eth.aave.setLiquidity(address(eth.weth), 7e18);
        AvailableProbe virtualRead = new AvailableProbe(eth.d);
        assertEq(virtualRead.available(address(eth.weth), address(eth.aWeth)), 7e18, "the pool's answer");
        eth.aave.setNoVirtual(true);
        AaveDeployment memory d = eth.d;
        d.memberType = MemberTypes.SPARK_ETHEREUM; // the type reading the aToken's holding
        d.virtualLiquidity = false;
        AvailableProbe balanceRead = new AvailableProbe(d);
        assertEq(balanceRead.available(address(eth.weth), address(eth.aWeth)), 3e18, "what the aToken holds");
    }

    function test_theProfileKeepsVirtualAccountingAsTheDeploymentReads() public {
        uint256 noVirtualBit = eth.aave.GOOD_CONFIG() & ~(uint256(1) << 252);
        // a virtual deployment: the reserve without virtual accounting refused at the leg's creation
        eth.aave.setConfiguration(address(eth.weth), noVirtualBit);
        Profile memory p = profileOf(eth, 30);
        bytes memory params = legParams(eth);
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeMarketLeg(false, p, params);
        // a deployment reading the aToken's balance: accepted without, refused with
        eth.aave.setNoVirtual(true);
        AaveDeployment memory d = eth.d;
        d.memberType = MemberTypes.SPARK_ETHEREUM; // the type reading the aToken's holding
        d.virtualLiquidity = false;
        AaveV3Leg balanceRead = implOf(d);
        Profile memory spark = profileWithSection(MemberTypes.SPARK_ETHEREUM, sectionOf(eth, 30), Assets.ETH);
        this.makeLeg(MemberTypes.SPARK_ETHEREUM, Domains.ETHEREUM, address(balanceRead), spark, params);
        eth.aave.setConfiguration(address(eth.weth), eth.aave.GOOD_CONFIG());
        vm.expectRevert(MemberState.BadProfile.selector);
        this.makeLeg(MemberTypes.SPARK_ETHEREUM, Domains.ETHEREUM, address(balanceRead), spark, params);
    }
}
