// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {HyperliquidPortfolioMarginStore} from "../src/HyperliquidPortfolioMarginLegState.sol";

/*
 * The two fields an off-chain reader reads from the portfolio-margin leg's storage, because the leg has no
 * view of them: the 24-hour growth budget's level (`growLeft`) and time (`growAt`). What is in flight it
 * reads by the leg's `inFlight()` view. Each is written through the layout the leg's own code writes, then
 * loaded at the slot (the namespace plus the word's offset) and the byte offset such a reader reads it at.
 */
contract HyperliquidPortfolioMarginLayoutTest is Test {
    function _erc7201(string memory id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function _field(uint256 slotOffset, uint256 byteOffset, uint256 width) internal view returns (uint256) {
        uint256 word =
            uint256(vm.load(address(this), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + slotOffset)));
        return (word >> (8 * byteOffset)) & ((uint256(1) << (8 * width)) - 1);
    }

    function test_theNamespaceIsThePinnedSlot() public pure {
        assertEq(HyperliquidPortfolioMarginStore.SLOT, _erc7201("dltx.strategy.hyperliquid-portfolio-margin"));
        assertEq(
            uint256(HyperliquidPortfolioMarginStore.SLOT),
            0x26e4dc239725bd6fa23648409d73fdafe98bc1a19829cb047d726fa3a5f99c00
        );
    }

    function test_theBudgetSitsAtItsPinnedOffsets() public {
        HyperliquidPortfolioMarginStore.HyperliquidPortfolioMarginLayout storage s =
            HyperliquidPortfolioMarginStore.get();
        // neighbours set to all ones: a field read at the wrong offset or width would not match
        s.bootL1 = type(uint64).max;
        s.inFlight.debit = type(uint64).max;
        s.inFlight.cutSpotPx = type(uint64).max;
        s.inFlight.cutPerpPx = type(uint64).max;
        s.exited = true;
        s.growLeft = 0x0102030405060708;
        s.growAt = 0x1112131415161718;
        assertEq(_field(8, 0, 8), 0x0102030405060708, "growLeft: slot 8, byte 0, 8 wide");
        assertEq(_field(8, 8, 8), 0x1112131415161718, "growAt: slot 8, byte 8, 8 wide");
        assertEq(_field(8, 16, 16), 0, "nothing else in the budget's word");
    }
}
