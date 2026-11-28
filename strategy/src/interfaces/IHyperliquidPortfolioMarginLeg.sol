// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {HyperliquidPortfolioMarginStore} from "../HyperliquidPortfolioMarginLegState.sol";
import {Holding, MAX_MEMBERS, HyperliquidPortfolioMarginSection} from "../Types.sol";
import {LegStatus} from "../lib/StrategyMessages.sol";

/// The portfolio-margin leg's route module: the execution key's orders, the switch to portfolio margin,
/// the owner's settings and the checks at the leg's creation. Every instance routes these selectors (but
/// `checkCreation`, which the leg runs itself) to the module its implementation pins.
interface IHyperliquidPortfolioMarginLegRoute {
    function order(bool spot, bool isBuy, uint64 sz, bool reduceOnly, uint128 cloid) external;

    function enablePortfolioMargin() external;

    function applySetting(uint8 key, bytes32 value) external;

    function inFlight() external view returns (HyperliquidPortfolioMarginStore.InFlightPortfolioMargin memory);

    function checkCreation(HyperliquidPortfolioMarginSection calldata a, bytes32 holding, bytes32 underlying, bytes calldata params)
        external
        view;
}

/// The portfolio-margin leg's margin module: money between HyperEVM and HyperCore, the local exit and the
/// leg's Circle mints.
interface IHyperliquidPortfolioMarginLegMargin {
    function toCore(uint256 usdc) external;

    function withdraw(uint64 usdc1e8) external;

    function exitReady() external view returns (bool);

    function localExit() external;

    function receiveMint(bytes calldata message, bytes calldata attestation) external;
}

/// The portfolio-margin leg's unwind module: its permissionless unwind, the switch back to the standard
/// mode, its readings and its reports.
interface IHyperliquidPortfolioMarginLegUnwind {
    function unwindStep() external;

    function exitStandard() external;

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
