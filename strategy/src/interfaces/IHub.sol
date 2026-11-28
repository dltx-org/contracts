// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {OwnerMessages} from "../lib/OwnerMessages.sol";
import {PriceSourcePin} from "../lib/PriceSource.sol";
import {MAX_MEMBERS} from "../Types.sol";

/// The hub's value module, run by DELEGATECALL in the hub's storage: the hub's fallback routes these
/// selectors to it.
interface IHubValue {
    function snapshot() external;

    /// The hub's own DELEGATECALL only, never routed from outside: link `k`'s report, stored.
    function storeReport(uint8 k, bytes calldata body) external;

    /// The strategy's value, with the sequence number of the report of each link it used (0 for a leg on
    /// the hub's chain): the fee module's charges ask it of their own hub.
    function valuation(uint80[] calldata rounds)
        external
        view
        returns (bool ok, int256 v, bytes4 why, uint64[MAX_MEMBERS - 1] memory seqs);

    function preview(uint80[] calldata rounds)
        external
        view
        returns (
            bool ok,
            bytes32 why,
            int256 v,
            int256 markSynced,
            uint256 profit,
            uint256 cappedProfit,
            uint256 fee,
            uint256 chargeableAt
        );

    function payoutPreview(uint256 amount) external view returns (uint256 toOwner, uint256 fee, int256 markAfter);

    function collectable() external view returns (uint256);
}

/// The hub's fee module, run by DELEGATECALL in the hub's storage: the hub's fallback routes these
/// selectors to it, except `initProfile`, which the hub reaches by its own DELEGATECALL only, and `send`,
/// which the hub's own `send` runs there. Its callers read the value beside the fees: the value module's
/// selectors come with it.
interface IHubFee is IHubValue {
    /// Anyone: the fees set aside, to DLTX's fee address.
    function claimFee() external;

    /// The hub's own DELEGATECALL only, once, at its creation: the profile's data (the registry entry's).
    function initProfile(bytes calldata profile) external;

    function send(uint8 k, uint256 amount, bool fast, uint256 maxFee) external;

    function crystallize(uint80[] calldata rounds) external;

    function payout(uint256 amount) external;

    /// The execution key, in collect mode: `amount` of the profit already charged to the owner, fee-free.
    function collect(uint256 amount) external;

    function setFeeRate(uint16 rateBp) external;

}

/// The hub's owner module, run by DELEGATECALL in the hub's storage: the hub's fallback routes these
/// selectors to it.
interface IHubOwner {
    function addCapital(uint256 amount, uint64 group) external;

    function requestWithdraw(uint256 amount) external;

    /// The owner: the key of the hub's run `runEpoch` may act again at the hub, if its count of stops is
    /// still `stopCount`.
    function allow(uint64 runEpoch, uint64 stopCount) external;

    /// The owner: the hub's setting `key` (`Settings`) to `value`, checked and in force at once.
    function setSetting(uint8 key, bytes32 value) external;

    /// The hub's own bounds in force: its fast fee cap and its fee budget, bp.
    function limits() external view returns (uint16 fastFeeCapBp, uint16 feeBudgetBp);

    /// The profile's registry entry id and the price pins the hub values with.
    function pricePins() external view returns (bytes32 profile, PriceSourcePin[] memory pins);

    /// The owner, at once: collect (true) or compound.
    function setPayout(bool collect) external;

    function payoutSettings() external view returns (bool collect);

    /// The owner: link `k`'s report stream reset, so its next report is kept whatever its sequence number.
    function resetReports(uint8 k) external;
    function releaseDebtReserve() external;

    /// Anyone, with the owner's signed message for this hub: each as the owner's call of the same name,
    /// using its nonce.
    function allowSigned(OwnerMessages.Allow calldata m, bytes calldata sig) external;

    function requestWithdrawSigned(OwnerMessages.RequestWithdraw calldata m, bytes calldata sig) external;

    function setSettingSigned(OwnerMessages.SetSetting calldata m, bytes calldata sig) external;

    /// The highest owner nonce used at this hub; 0 none yet.
    function lastOwnerNonce() external view returns (uint64);
}

/// The hub's unwind module, run by DELEGATECALL in the hub's storage: the hub's fallback routes these
/// selectors to it, except `stopStopped`, `memberStopped` and `ownerStopped`, which the hub reaches by its
/// own DELEGATECALL only.
interface IHubUnwind {
    /// Anyone, in every state: a Circle mint bound to the hub, completed and counted.
    function receiveMint(bytes calldata message, bytes calldata attestation) external;

    function stopStopped() external;

    /// The hub's own DELEGATECALL only, once it checked that link `link` stopped the current run or a later one.
    function memberStopped(uint8 link) external;

    /// The hub's own DELEGATECALL only, for the owner's Stop through the kernel.
    function ownerStopped() external;

    function tellStop(uint8 link) external;

    function unwindStep() external;

    function unwindRoute(uint8 link) external;

    function unwindSettle() external;

    function finishIfSettled() external;

    function payHome() external;

    function unwindState()
        external
        view
        returns (
            uint256 exitPaid,
            uint256 exitFeePaid,
            uint256 exitFeeForgiven,
            uint64 unwindStartedAt,
            uint8 stopBy,
            uint8 stopTellPending
        );
}
