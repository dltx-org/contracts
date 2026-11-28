// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {OwnerMessages} from "../lib/OwnerMessages.sol";
import {Permit, StrategyConfig} from "../Types.sol";

/// The builder: creates every member of every kind, at an address fixed by its owner and its configuration.
interface IBuilder {
    error WrongChain();
    error BadConfig();
    error NotListed();
    error NotNewest();
    error BadSignature();
    /// The creation's run is not run 1 of this strategy, naming every leg at owner generation 0 within
    /// its deadline.
    error BadRun();
    error AlreadyCreated();
    error DeployFailed();
    /// A named kernel has no code, is an EIP-7702 delegation, or its code is not the listed one.
    error BadKernel();
    /// A named kernel's own number is not the one its entry lists.
    error NumberMismatch();
    /// `proxyImplementation()` asked outside a member's creation.
    error NoKernel();

    event MemberCreated(
        address indexed member, address indexed owner, bytes32 indexed configHash, uint8 index, bytes32 release
    );

    function REGISTRY() external view returns (address);

    function create(
        StrategyConfig calldata c,
        uint256 amount,
        OwnerMessages.Run calldata run,
        Permit calldata p,
        bytes calldata createSig
    ) external returns (address hub);

    function createRemote(address owner, StrategyConfig calldata c, uint256 index) external returns (address member);

    function proxyImplementation() external view returns (address);

    function configHashOf(StrategyConfig calldata c) external pure returns (bytes32);

    function memberAddress(address owner, bytes32 configHash, uint256 index) external view returns (address);

    function lineOf(bytes32 kind, uint256 index) external pure returns (bytes32);
}
