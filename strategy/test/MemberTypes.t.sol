// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveWorld} from "./fixtures/AaveWorld.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {MemberTypes} from "../src/Types.sol";

/*
 * The member types of the AAVE V3 family: AAVE V3 on Arbitrum (2), AAVE V3 on Ethereum (4), Spark on
 * Ethereum (5). Which types a deployment of the family accepts, and what each needs: a sequencer feed on
 * Arbitrum only, the pool's virtual accounting as a reserve's cash on AAVE and the aToken's holding on
 * Spark. The chain a member lives on is its kind's.
 */
contract MemberTypesTest is AaveWorld {
    /// A family deployment is of one of its three types only.
    function test_theFamilyIsTheAaveTypesAndSpark() public {
        assertEq(MemberTypes.SPARK_ETHEREUM, 5);
        AaveDeployment memory d = eth.d;
        new AaveV3LegMarket(d); // AAVE V3 on Ethereum
        new AaveV3LegMarket(arbm.d); // AAVE V3 on Arbitrum
        uint8[4] memory others = [uint8(0), MemberTypes.HUB, MemberTypes.HYPERCORE, 6];
        for (uint256 i; i < others.length; ++i) {
            d.memberType = others[i];
            _refused(d);
        }
    }

    function test_sparkConstructorRule() public {
        eth.aave.setNoVirtual(true); // an AAVE V3.0 pool: no virtual accounting
        AaveDeployment memory d = eth.d;
        d.memberType = MemberTypes.SPARK_ETHEREUM;
        d.virtualLiquidity = false;
        new AaveV3LegMarket(d); // no sequencer, the aToken's holding
        // with a sequencer feed
        d.sequencer = address(0x5E9);
        _refused(d);
        d.sequencer = address(0);
        // reading virtual accounting, on a pool that answers it
        eth.aave.setNoVirtual(false);
        d.virtualLiquidity = true;
        _refused(d);
    }

    function test_aaveTypesReadVirtualAccountingOnly() public {
        // on pools that answer none, so that the type's own rule refuses
        eth.aave.setNoVirtual(true);
        arbm.aave.setNoVirtual(true);
        AaveDeployment memory d = eth.d;
        d.virtualLiquidity = false;
        _refused(d);
        d = arbm.d;
        d.virtualLiquidity = false;
        _refused(d);
        eth.aave.setNoVirtual(false);
        d = eth.d;
        d.memberType = MemberTypes.HYPERCORE;
        _refused(d);
    }

    function _refused(AaveDeployment memory d) internal {
        vm.expectRevert(AaveV3LegState.BadDeployment.selector);
        this.deployInit(abi.encodePacked(type(AaveV3LegMarket).creationCode, abi.encode(d)));
    }
}
