// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Holding, MAX_MEMBERS} from "../Types.sol";

/// A member's standing, as it reports it.
struct LegStatus {
    uint64 runEpoch; // the run it last recorded
    bool revoked; // the execution key may not act
    bool unwinding; // anyone may drive its unwind
    bool settled; // debts repaid, assets home, nothing in flight, residue dust or quarantined
    bool quarantined; // part of its residue cannot be sold now
    uint256 owed; // the USDC it needs from the hub to repay its debt, 6 decimals
}

/// What a member tells its hub: what it holds, what it moved, and its status.
struct LegReport {
    uint64 seq; // increases with every report the member sends
    uint64 observedAt; // the time of the reading
    uint64 observationBlock; // the block of the reading, on the venue it reads
    uint64 lastMoveBlock; // the block of its latest move of money, on that venue
    Holding[] holdings; // what it holds, by asset
    uint256[MAX_MEMBERS - 1] sentTo; // USDC sent to each of its links, ever
    uint256[MAX_MEMBERS - 1] receivedFrom; // USDC received from each of its links, ever
    uint256[MAX_MEMBERS - 1] feesFrom; // Circle's fees taken on what each link sent it, ever
    LegStatus status;
}

/*
 * The messages members of one strategy send each other through Circle. Each body starts with its tag and
 * the sender's release number; a later release only appends fields, so every release reads what an
 * earlier one wrote, and a member decodes a later release's message by its own layout. They carry money's
 * readiness, reports and protective stops, never a run, a group or any authority.
 *   READY  (tag, version)                     a member can receive
 *   STOP   (tag, version, runEpoch, by)       a run stopped (`StopBy`)
 *   REPORT (tag, version, LegReport)          a leg's report to its hub
 */
library StrategyMessages {
    bytes32 internal constant READY = keccak256("dltx.strategy.ready");
    bytes32 internal constant STOP = keccak256("dltx.strategy.stop");
    bytes32 internal constant REPORT = keccak256("dltx.strategy.report");

    /// A body too short, of version 0, or not of the expected kind.
    error BadMessage();

    function ready(uint32 version) internal pure returns (bytes memory) {
        return abi.encode(READY, version);
    }

    function stop(uint32 version, uint64 runEpoch, uint8 by) internal pure returns (bytes memory) {
        return abi.encode(STOP, version, runEpoch, by);
    }

    function report(uint32 version, LegReport memory r) internal pure returns (bytes memory) {
        return abi.encode(REPORT, version, r);
    }

    /// A body's tag; refuses a body under two words, a version word above `uint32`, and version 0.
    function tagOf(bytes calldata body) internal pure returns (bytes32 tag) {
        if (body.length < 64) revert BadMessage();
        tag = bytes32(body[0:32]);
        uint256 v = uint256(bytes32(body[32:64]));
        if (v == 0 || v > type(uint32).max) revert BadMessage();
    }

    /// STOP's run epoch and who stopped it, from a body `tagOf` read as a STOP.
    function decodeStop(bytes calldata body) internal pure returns (uint64 runEpoch, uint8 by) {
        (,, runEpoch, by) = abi.decode(body, (bytes32, uint32, uint64, uint8));
    }
}
