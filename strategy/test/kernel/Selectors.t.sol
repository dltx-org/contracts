// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";

/*
 * The kernel answers its own selectors before any logic: a logic or module function with the same
 * selector would never be reached through a member. No member logic nor any module it routes to shares a
 * selector with the kernel, read from the compiler's own method identifiers. And no two modules of one
 * member share a selector the member does not answer itself: the member's fallback could run only one.
 */
contract SelectorsTest is Test {
    string[17] internal LOGICS = [
        "Hub",
        "HubFee",
        "HubUnwind",
        "HubOwner",
        "HubValue",
        "AaveV3Leg",
        "AaveV3LegMarket",
        "AaveV3LegUnwindDebt",
        "AaveV3LegUnwindResidue",
        "AaveV3LegReadings",
        "AaveV3LegRewards",
        "AaveV3LegLever",
        "HyperliquidLeg",
        "HyperliquidLegRoute",
        "HyperliquidLegUnwind",
        "HyperliquidLegMargin",
        "LegOwner"
    ];

    function _selectors(string memory name) internal view returns (string[] memory sigs, bytes4[] memory sels) {
        string memory json = vm.readFile(string.concat("out/", name, ".sol/", name, ".json"));
        sigs = vm.parseJsonKeys(json, ".methodIdentifiers");
        sels = new bytes4[](sigs.length);
        for (uint256 i; i < sigs.length; ++i) {
            sels[i] = bytes4(keccak256(bytes(sigs[i])));
        }
    }

    function test_no_logic_selector_shadows_the_kernel() public view {
        (string[] memory kernelSigs, bytes4[] memory kernel) = _selectors("Kernel");
        assertGt(kernel.length, 10, "the kernel's own selectors read");
        for (uint256 l; l < LOGICS.length; ++l) {
            (string[] memory sigs, bytes4[] memory sels) = _selectors(LOGICS[l]);
            assertGt(sels.length, 0, LOGICS[l]);
            for (uint256 i; i < sels.length; ++i) {
                for (uint256 k; k < kernel.length; ++k) {
                    if (sels[i] == kernel[k]) {
                        revert(string.concat(LOGICS[l], ".", sigs[i], " shadows Kernel.", kernelSigs[k]));
                    }
                }
            }
        }
    }

    function _has(bytes4[] memory sels, bytes4 s) internal pure returns (bool) {
        for (uint256 i; i < sels.length; ++i) {
            if (sels[i] == s) return true;
        }
        return false;
    }

    /// The hub's modules: a selector two of them hold is one the hub answers itself (none reaches either).
    function test_no_two_hub_modules_share_a_selector() public view {
        string[] memory modules = new string[](4);
        (modules[0], modules[1], modules[2], modules[3]) = ("HubFee", "HubUnwind", "HubOwner", "HubValue");
        _noTwoShare("Hub", modules);
    }

    /// The AAVE V3 leg's modules, the legs' owner module among them: likewise.
    function test_no_two_aave_leg_modules_share_a_selector() public view {
        string[] memory modules = new string[](7);
        (modules[0], modules[1], modules[2]) = ("AaveV3LegMarket", "AaveV3LegUnwindDebt", "AaveV3LegUnwindResidue");
        (modules[3], modules[4], modules[5]) = ("AaveV3LegReadings", "AaveV3LegRewards", "AaveV3LegLever");
        modules[6] = "LegOwner";
        _noTwoShare("AaveV3Leg", modules);
    }

    /// The Hyperliquid leg's modules, the legs' owner module among them: likewise.
    function test_no_two_hyperliquid_leg_modules_share_a_selector() public view {
        string[] memory modules = new string[](4);
        (modules[0], modules[1], modules[2], modules[3]) =
            ("HyperliquidLegRoute", "HyperliquidLegUnwind", "HyperliquidLegMargin", "LegOwner");
        _noTwoShare("HyperliquidLeg", modules);
    }

    function _noTwoShare(string memory member, string[] memory modules) internal view {
        (, bytes4[] memory answered) = _selectors(member);
        for (uint256 a; a < modules.length; ++a) {
            (string[] memory sigs, bytes4[] memory mine) = _selectors(modules[a]);
            for (uint256 b = a + 1; b < modules.length; ++b) {
                (, bytes4[] memory theirs) = _selectors(modules[b]);
                for (uint256 i; i < mine.length; ++i) {
                    if (_has(theirs, mine[i]) && !_has(answered, mine[i])) {
                        revert(string.concat(modules[a], ".", sigs[i], " is also ", modules[b], "'s"));
                    }
                }
            }
        }
    }
}
