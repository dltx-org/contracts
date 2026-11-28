// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Holding, MAX_MEMBERS} from "../Types.sol";
import {LegStatus} from "../lib/StrategyMessages.sol";

/// A leg, as its hub reaches it on the same chain.
interface ILeg {
    function status() external view returns (LegStatus memory);

    /// What it holds and moved, read now: the holdings, USDC sent to and received from each link, the
    /// reading's block, the block of its latest move, and its count of operations.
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

    /// The USDC it needs from the hub to repay its debt: the debt net of the USDC it holds itself, so that
    /// money the hub sent and that landed is never asked for again before it is spent. The same figure on
    /// the hub's chain (this call) and in its reports (its status's `owed`).
    function owed() external view returns (uint256);

    function stopFromHub(uint8 by) external;

    /// Books USDC its hub sent it on the same chain.
    function receiveLocal(uint256 amount) external;
}

/// A leg's own settings, as its owner module applies them in the leg, and an AAVE V3 family leg's profile
/// switch, as its hub on the same chain also reaches it.
interface ISettingsLeg {
    /// Reverts unless `value` is within setting `key`'s bounds as the leg stands now.
    function checkSetting(uint8 key, bytes32 value) external view;

    /// Setting `key` to `value`, checked against the leg's bounds as it stands now.
    function applySetting(uint8 key, bytes32 value) external;

    function switchProfile(bytes calldata profile) external;
}

/// A member's kernel, as another member of its strategy reads who owns it.
interface IKernelOwner {
    function owner() external view returns (address);

    function generation() external view returns (uint64);
}

/// The hub, as a leg reaches it on the same chain.
interface IHubLink {
    function receiveReport(bytes calldata body) external;

    function legStopped(uint64 runEpoch) external;
}
