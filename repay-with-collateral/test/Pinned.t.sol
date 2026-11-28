// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {IPool, ISwapRouter02, IUsdsPsmWrapper, RepayWithCollateral} from "../src/RepayWithCollateral.sol";

/*
 * THE PINNED BUILD. The receiver lands through the deterministic deployer, so its address follows its
 * creation code: any change to its source or the compiler profile moves `CODE` and the address below,
 * and `script/Deploy.s.sol` refuses a build that is not this one. Update both, and every pin of the
 * address (the script's header lists them), before it is deployed.
 */
contract PinnedTest is Test {
    address constant DETERMINISTIC_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes constant DEPLOYER_RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3";
    address constant AAVE_ARBITRUM = 0x794a61358D6845594F94dc1DB02A252b5b4814aD;
    address constant SWAP_ROUTER_02 = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    /// keccak256(type(RepayWithCollateral).creationCode).
    bytes32 constant CODE = 0x13a07b23f6769bd09c06afb2a4fe8e55b526f1cdaed022b90a920fe60f7e2c69;
    /// Where the receiver lands on Arbitrum for (AAVE V3's pool, SwapRouter02).
    address constant ARBITRUM = 0x11b392AAa2B6a3f3a9043e9f44f20b1A4599f924;

    function test_buildIsPinned() public {
        Deploy script = new Deploy();
        assertEq(keccak256(type(RepayWithCollateral).creationCode), CODE, "RepayWithCollateral's build moved");
        assertEq(script.CODE(), CODE, "script/Deploy.s.sol pins another build");
        assertEq(script.SALT(), keccak256("dltx.repay-with-collateral"));
        assertEq(
            script.predict(script.initOf(AAVE_ARBITRUM, SWAP_ROUTER_02, address(0))), ARBITRUM, "the Arbitrum address"
        );
    }

    /// The script's prediction is where the deterministic deployer really puts it, with its two pins.
    function test_landsWherePredicted() public {
        vm.etch(DETERMINISTIC_DEPLOYER, DEPLOYER_RUNTIME);
        Deploy script = new Deploy();
        bytes memory init = script.initOf(AAVE_ARBITRUM, SWAP_ROUTER_02, address(0));
        (bool ok, bytes memory ret) = DETERMINISTIC_DEPLOYER.call(abi.encodePacked(script.SALT(), init));
        require(ok && ret.length == 20, "deterministic deployment failed");
        address made = address(bytes20(ret));
        assertEq(made, ARBITRUM);
        assertEq(address(RepayWithCollateral(made).POOL()), AAVE_ARBITRUM);
        assertEq(address(RepayWithCollateral(made).ROUTER()), SWAP_ROUTER_02);
        assertEq(address(RepayWithCollateral(made).PSM()), address(0));
    }

    /// On an Arbitrum fork: the canonical deployer exists there, and the receiver's address holds nothing or
    /// this very build with its two pins (the immutables are in the runtime), so the tests stay green once it is
    /// deployed and goes red if anything else is there. `script/Deploy.s.sol` still refuses an address with code.
    function test_arbitrumHasTheDeployer() public {
        vm.createSelectFork(vm.rpcUrl("arbitrum"));
        assertEq(DETERMINISTIC_DEPLOYER.codehash, keccak256(DEPLOYER_RUNTIME), "no canonical deployer on Arbitrum");
        if (ARBITRUM.code.length == 0) return;
        RepayWithCollateral built =
            new RepayWithCollateral(IPool(AAVE_ARBITRUM), ISwapRouter02(SWAP_ROUTER_02), IUsdsPsmWrapper(address(0)));
        assertEq(ARBITRUM.codehash, address(built).codehash, "another build at the receiver's address");
    }

    /// The same check against a receiver already there: this build passes, any other code fails.
    function test_aDeployedReceiverMustBeThisBuild() public {
        RepayWithCollateral built =
            new RepayWithCollateral(IPool(AAVE_ARBITRUM), ISwapRouter02(SWAP_ROUTER_02), IUsdsPsmWrapper(address(0)));
        vm.etch(ARBITRUM, address(built).code);
        assertEq(ARBITRUM.codehash, address(built).codehash);
        RepayWithCollateral other =
            new RepayWithCollateral(IPool(SWAP_ROUTER_02), ISwapRouter02(AAVE_ARBITRUM), IUsdsPsmWrapper(address(0)));
        assertTrue(address(other).codehash != ARBITRUM.codehash, "the pins are in the runtime");
    }
}
