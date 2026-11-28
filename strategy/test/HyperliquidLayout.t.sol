// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {HyperliquidStore} from "../src/HyperliquidLegState.sol";

/*
 * The three fields an off-chain reader reads from the Hyperliquid leg's storage, because the leg has no view of
 * them: the growth budget's level (`growLeft`) and time (`growAt`), and the HyperCore block of the latest
 * move of money (`moveL1`). What is in flight it reads by the leg's `inFlight()` view. Each
 * is written through the layout the leg's own code writes, then loaded at the slot (the namespace plus
 * the word's offset) and the byte offset such a reader reads it at.
 */
contract HyperliquidLayoutTest is Test {
    function _erc7201(string memory id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function _field(uint256 slotOffset, uint256 byteOffset, uint256 width) internal view returns (uint256) {
        uint256 word = uint256(vm.load(address(this), bytes32(uint256(HyperliquidStore.SLOT) + slotOffset)));
        return (word >> (8 * byteOffset)) & ((uint256(1) << (8 * width)) - 1);
    }

    function test_theNamespaceIsThePinnedSlot() public pure {
        assertEq(HyperliquidStore.SLOT, _erc7201("dltx.strategy.hyperliquid"));
        assertEq(uint256(HyperliquidStore.SLOT), 0xc129cd89bc6ab640c400fa22e52132fc2a909a57a98ed840a6b5e32cd7759200);
    }

    function test_theBudgetAndTheLastMoveSitAtTheirPinnedOffsets() public {
        HyperliquidStore.HyperliquidLayout storage h = HyperliquidStore.get();
        // neighbours set to all ones: a field read at the wrong offset or width would not match
        h.maxLeverageX100 = type(uint16).max;
        h.reduceBoundBp = type(uint16).max;
        h.purchasesFor = type(uint64).max;
        h.inFlight = HyperliquidStore.InFlight(
            type(uint64).max,
            type(uint64).max,
            type(uint64).max,
            type(uint64).max,
            type(uint64).max,
            type(uint64).max,
            type(uint64).max
        );
        h.growLeft = 0x0102030405060708;
        h.growAt = 0x1112131415161718;
        h.moveL1 = 0x2122232425262728;
        assertEq(_field(5, 0, 8), 0x0102030405060708, "growLeft: slot 5, byte 0, 8 wide");
        assertEq(_field(5, 8, 8), 0x1112131415161718, "growAt: slot 5, byte 8, 8 wide");
        assertEq(_field(9, 23, 8), 0x2122232425262728, "moveL1: slot 9, byte 23, 8 wide");
    }
}
