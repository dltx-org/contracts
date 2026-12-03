// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Holding, MAX_MEMBERS} from "../Types.sol";
import {LegStatus} from "../lib/StrategyMessages.sol";

/// The Hyperliquid leg's unwind module: its permissionless unwind, its readings and its reports. Every
/// instance routes these selectors to the module its implementation pins.
interface IHyperliquidLegUnwind {
    function unwindBandBp() external view returns (uint16);

    function unwindStep() external;

    function unwindStepAtMost(uint64 maxSteps) external;

    function sendHome() external;

    function owed() external view returns (uint256);

    function status() external view returns (LegStatus memory);

    function runAdmissible() external view returns (bool);

    function holdings()
        external
        view
        returns (
            Holding[] memory h,
            uint256[MAX_MEMBERS - 1] memory sent,
            uint256[MAX_MEMBERS - 1] memory received,
            uint64 observationBlock,
            uint64 lastMoveBlock,
            uint64 ops
        );

    function report() external;
}
