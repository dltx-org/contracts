// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CircleTest, MockERC20, MockTransmitter, MockTokenMessenger} from "./mocks/Mocks.sol";
import {AaveStore} from "../src/AaveV3LegState.sol";

Vm constant HEVM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

/// The test world's chains, as Circle's domains.
library Domains {
    uint32 internal constant ETHEREUM = 0;
    uint32 internal constant ARBITRUM = 3;
    uint32 internal constant HYPEREVM = 19;
}

/// An AAVE V3 family leg's losses counted in the current 24-hour window (USD, 8 decimals), read from its
/// storage: the day of its loss counter packed after its four bounds, then its two day buckets.
function lossInWindow(address leg) view returns (uint256) {
    uint256 s = uint256(AaveStore.SLOT);
    uint256 day = uint64(uint256(HEVM.load(leg, bytes32(s))) >> 112);
    uint256 w = uint256(HEVM.load(leg, bytes32(s + 1)));
    uint256 today = uint96(w);
    uint256 yesterday = uint96(w >> 96);
    uint256 now_ = block.timestamp / 1 days;
    if (now_ == day) return today + yesterday;
    if (now_ == day + 1) return today;
    return 0;
}

/// A member's kernel, as the owner stops it by its own call.
interface IKernelStop {
    function ownerStop() external;
}

/*
 * The test world: Ethereum, Arbitrum and HyperEVM in one EVM. Circle's transmitter and messenger are
 * etched at their real addresses (the same on every chain) and USDC at each chain's address; `on(domain)`
 * moves the world to a chain (its chain id and the transmitter's local domain). Everything sent waits in
 * the transmitter's outbox until relayed, each item on its destination chain, the world then back where
 * it was.
 */
abstract contract CrossChainWorld is Test {
    address internal constant TRANSMITTER = CircleTest.TRANSMITTER;
    address internal constant MESSENGER = CircleTest.MESSENGER;
    address internal constant USDC_ETHEREUM = CircleTest.USDC_ETHEREUM;
    address internal constant USDC_ARBITRUM = CircleTest.USDC_ARBITRUM;
    address internal constant USDC_HYPEREVM = CircleTest.USDC_HYPEREVM;

    uint256 internal constant KEY_A = 0xA11CE;
    uint256 internal constant KEY_B = 0xB0B;
    address internal constant STRANGER = address(0xBEEF03);
    address internal constant ADMIN = address(0xBEEF02);
    address internal constant FEES = address(0xFEE5);

    /// The chain the world is on.
    uint32 internal domain;

    /// Deploys `init` (creation code and constructor arguments) by a call to this test contract, so an
    /// expected revert in a constructor is checked as a call's and the test goes on after it: under this
    /// forge a `new` right after `vm.expectRevert` ends the test there, its later cases never run.
    function deployInit(bytes memory init) external returns (address made) {
        assembly ("memory-safe") {
            made := create(0, add(init, 0x20), mload(init))
            if iszero(made) {
                let p := mload(0x40)
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
        }
    }

    function setUp() public virtual {
        vm.etch(TRANSMITTER, type(MockTransmitter).runtimeCode);
        vm.etch(MESSENGER, type(MockTokenMessenger).runtimeCode);
        vm.etch(USDC_ETHEREUM, type(MockERC20).runtimeCode);
        vm.etch(USDC_ARBITRUM, type(MockERC20).runtimeCode);
        vm.etch(USDC_HYPEREVM, type(MockERC20).runtimeCode);
        on(Domains.ETHEREUM);
    }

    /// Each domain's chain id.
    function chainIdOf(uint32 d) internal pure returns (uint256) {
        if (d == Domains.ETHEREUM) return 1;
        if (d == Domains.ARBITRUM) return 42161;
        if (d == Domains.HYPEREVM) return 999;
        revert("unknown domain");
    }

    /// The owner's Stop at `member`, by its own call through the kernel (the caller pranks the owner).
    function _ownerStop(address member) internal {
        IKernelStop(member).ownerStop();
    }

    /// Moves the world to a chain.
    function on(uint32 d) internal {
        vm.chainId(chainIdOf(d));
        MockTransmitter(TRANSMITTER).setLocalDomain(d);
        domain = d;
    }

    /// Delivers every queued message and mint in send order, including those sent while delivering;
    /// nothing while Circle is blocked.
    function relayAll() internal {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        if (t.paused()) return;
        for (uint256 i; i < t.itemCount(); ++i) {
            if (!t.item(i).delivered) relayAt(i);
        }
    }

    /// Delivers outbox item `i` on its destination chain at its own finality, as its destination caller
    /// when it names one.
    function relayAt(uint256 i) internal {
        uint32 back = _toDestination(i);
        MockTransmitter(TRANSMITTER).relay(i);
        on(back);
    }

    /// Delivers message `i` early, unfinalized, on its destination chain.
    function relayUnfinalized(uint256 i) internal {
        uint32 back = _toDestination(i);
        MockTransmitter(TRANSMITTER).relayUnfinalized(i);
        on(back);
    }

    function _toDestination(uint256 i) private returns (uint32 back) {
        back = domain;
        MockTransmitter.Item memory it = MockTransmitter(TRANSMITTER).item(i);
        on(it.destinationDomain);
        if (it.destinationCaller != bytes32(0)) vm.prank(address(uint160(uint256(it.destinationCaller))));
    }

    /// Circle refuses (or accepts again) every send and every relay.
    function blockCircle(bool blocked) internal {
        MockTransmitter(TRANSMITTER).setPaused(blocked);
        MockTokenMessenger(MESSENGER).setPaused(blocked);
    }

    /// A group's execution key, and its private key.
    function GROUP_PK(uint64 g) internal pure returns (uint256) {
        // within [1, n − 1], n the secp256k1 group order
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        return uint256(keccak256(abi.encode("dltx.test.group", g))) % (n - 1) + 1;
    }

    function GROUP_KEY(uint64 g) internal pure returns (address) {
        return vm.addr(GROUP_PK(g));
    }
}
