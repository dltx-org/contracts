// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/*
 * The selectors a member's logic answers only for the kernel, itself or through a module it routes them
 * to. The kernel refuses each of them from outside, so only the kernel's own paths (initialisation, an
 * applied upgrade, a migration, the owner's Stop, an ownership transfer) ever reach them.
 */
interface IKernelLogic {
    /// Another member of the member's strategy: its chain and its address.
    struct Link {
        uint256 chainId;
        address member;
    }

    /// Called once, when the member is initialised, under the kernel's guard.
    function kernelInit(bytes calldata data) external;

    /// Called once after an upgrade is applied, with the number of the release it replaced.
    function kernelUpgraded(uint32 fromNumber) external;

    /// Called by the owner's Stop: the member stops its recorded run, which raises its count of stops,
    /// or reverts.
    function kernelStop() external;

    /// The member's recorded run and its count of stops, read before and after the owner's Stop.
    function kernelStopState() external view returns (uint64 runEpoch, uint64 stopCount);

    /// The group of the member's recorded run, read before a migration applies: a member migrates only
    /// from a run recorded in a group the successor registry keys.
    function kernelGroup() external view returns (uint64);

    /// The member's strategy, read before an ownership transfer applies: its links (every other member,
    /// each on its chain, as many as the logic's kind has), and whether every member lives on this chain.
    function kernelLinks() external view returns (Link[] memory links, bool oneChain);

    /// Called once an ownership transfer applied, with the new owner in place.
    function kernelTransferred() external;
}
