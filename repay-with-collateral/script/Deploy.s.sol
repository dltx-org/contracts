// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Script, console} from "forge-std/Script.sol";
import {IPool, ISwapRouter02, IUsdsPsmWrapper, RepayWithCollateral} from "../src/RepayWithCollateral.sol";

/*
 * Deploy the receiver (`RepayWithCollateral`) for one (pool, router, PSM wrapper; the wrapper zero where a
 * debt is never converted, as on Arbitrum), through the canonical deterministic deployer (0x4e59…956C), as
 * the strategy contracts are: its address is
 * CREATE2(deployer, SALT, keccak256(creation code ‖ abi.encode(pool, router, psm))), so it is known before it
 * exists and the strategy contracts can pin it first. The contract has no owner, so the sender
 * keeps no power over it. The script refuses a build that is not the pinned one (`CODE`, the hash of
 * the creation code without its arguments: test/Pinned.t.sol holds the same constant and the expected
 * Arbitrum address), a chain without the canonical deployer, and an address that already has code.
 *
 *   POOL=0x794a61358D6845594F94dc1DB02A252b5b4814aD ROUTER=0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45 \
 *   forge script script/Deploy.s.sol --rpc-url arbitrum --broadcast --verify --private-key $DEPLOYER_KEY
 *
 * On Ethereum add `PSM=0xA188EEC8F81263234dA3622A406892F3D630f98c` (Sky's USDS PSM wrapper).
 * `PRINT_CALLDATA=1` checks everything, prints the deployer's calldata and the address, and broadcasts
 * nothing (send it with `cast send` instead). Verify with the constructor arguments
 * `abi.encode(pool, router, psm)`.
 *
 * Nothing to pin afterwards: the strategy block pins this build's creation code
 * (its `test/fixtures/RepayWithCollateral.hex`) and derives each receiver's address from it
 * (its `Deploy.s.sol`'s `receiverOf`), a constructor argument of the AAVE leg and its modules. The build
 * version 1 deployed on Arbitrum (`0xE8712A5F8a8CBE74c13E8882522a2c61CBc06792`, without the converted
 * debt) and version 0's stay the receivers of the legs that name them: never change
 * those pins.
 */
contract Deploy is Script {
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 constant DEPLOYER_CODEHASH = keccak256(
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffe03601600081602082378035828234f58015156039578182fd5b8082525050506014600cf3"
    );
    bytes32 public constant SALT = keccak256("dltx.repay-with-collateral");
    /// keccak256(type(RepayWithCollateral).creationCode): any change to the source or the profile moves it.
    bytes32 public constant CODE = 0x13a07b23f6769bd09c06afb2a4fe8e55b526f1cdaed022b90a920fe60f7e2c69;

    function run() external returns (address made) {
        address pool = vm.envAddress("POOL");
        address router = vm.envAddress("ROUTER");
        address psm = vm.envOr("PSM", address(0));
        require(keccak256(type(RepayWithCollateral).creationCode) == CODE, "not the pinned RepayWithCollateral");
        require(DEPLOYER.codehash == DEPLOYER_CODEHASH, "no canonical deterministic deployer on this chain");
        require(pool.code.length > 0 && router.code.length > 0, "POOL and ROUTER must be contracts on this chain");
        require(psm == address(0) || psm.code.length > 0, "PSM must be a contract on this chain, or zero");
        bytes memory init = initOf(pool, router, psm);
        address predicted = predict(init);
        require(predicted.code.length == 0, "already deployed here");
        if (vm.envOr("PRINT_CALLDATA", false)) {
            console.log("send to the deterministic deployer", DEPLOYER, "this calldata; it lands at", predicted);
            console.logBytes(abi.encodePacked(SALT, init));
            return predicted;
        }
        vm.startBroadcast();
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(SALT, init));
        vm.stopBroadcast();
        require(ok && ret.length == 20 && address(bytes20(ret)) == predicted, "deployment failed");
        made = predicted;
        require(address(RepayWithCollateral(made).POOL()) == pool, "POOL");
        require(address(RepayWithCollateral(made).ROUTER()) == router, "ROUTER");
        require(address(RepayWithCollateral(made).PSM()) == psm, "PSM");
        console.log("RepayWithCollateral", made, "pool", pool);
        console.log("router", router);
    }

    function initOf(address pool, address router, address psm) public pure returns (bytes memory) {
        return abi.encodePacked(
            type(RepayWithCollateral).creationCode, abi.encode(IPool(pool), ISwapRouter02(router), IUsdsPsmWrapper(psm))
        );
    }

    function predict(bytes memory init) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), DEPLOYER, SALT, keccak256(init))))));
    }
}
