// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {LegReport, StrategyMessages} from "../../src/lib/StrategyMessages.sol";

/// A REPORT's report, read by this version's layout: fields a later version appends are ignored.
function decodedReport(bytes calldata body) pure returns (LegReport memory r) {
    bytes32 tag = StrategyMessages.tagOf(body);
    if (tag != StrategyMessages.REPORT) revert StrategyMessages.BadMessage();
    (,, r) = abi.decode(body, (bytes32, uint32, LegReport));
}
