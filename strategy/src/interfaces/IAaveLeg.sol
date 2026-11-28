// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Holding, MAX_MEMBERS} from "../Types.sol";
import {LegStatus} from "../lib/StrategyMessages.sol";

/// The AAVE V3 leg's permissionless functions: its unwind (its steps the unwind residue module's, its parts
/// the unwind debt module's), its readings and its reports (the readings module); and the execution key's
/// moves of its debt (its borrow the readings module's, its repay the unwind debt module's). Every instance
/// routes these selectors to the module that runs them.
interface IAaveLegUnwind {
    function borrow(uint256 amount) external;

    function repay(uint256 amount) external;

    function unwindStep(uint256 debtChunk, uint256 assetChunk) external;

    function unwindPart(uint8 part, uint256 arg) external;

    function collateralOff(address asset) external;

    function sendHome() external;

    function owed() external view returns (uint256);

    function status() external view returns (LegStatus memory);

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

    function receiveMint(bytes calldata message, bytes calldata attestation) external;
}
