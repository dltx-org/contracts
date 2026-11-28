// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/// The generic registry: one per chain, the same address everywhere. It lists entries in one admin call
/// and interprets none of them.
interface IRegistry {
    struct Entry {
        uint8 category;
        bytes32 line;
        bytes data;
        uint64 listedAt;
        uint64 retiredAt;
    }

    error NotAllowed();
    error Exists();
    error Unknown();
    error Retired();
    error BadReferralCode();

    event Listed(bytes32 indexed id, uint8 indexed category, bytes32 indexed line, bytes data);
    event RetiredEntry(bytes32 indexed id, bytes32 indexed line);
    event AdminProposed(address indexed current, address indexed next);
    event AdminSet(address indexed previous, address indexed next);
    event FeeAddressProposed(address indexed current, address indexed next);
    event FeeAddressSet(address indexed previous, address indexed next);
    event ReferralCodeSet(bytes32 previous, bytes32 next);
    event ExecutionKeySet(uint64 indexed group, address indexed previous, address indexed next);
    event CheckedIn(uint64 indexed group, uint256 checkedInAt);

    function KIND() external view returns (uint8);
    function VERSION() external view returns (uint8);
    function PROFILE() external view returns (uint8);
    function SUCCESSOR() external view returns (uint8);
    function STOP_AFTER() external view returns (uint256);

    function list(uint8 category, bytes32 line, bytes calldata data) external returns (bytes32 id);
    function retire(bytes32 id) external;

    function newest(bytes32 line) external view returns (bytes32);
    function entry(bytes32 id) external view returns (Entry memory);
    function isOpen(bytes32 id) external view returns (bool);

    function admin() external view returns (address);
    function pendingAdmin() external view returns (address);
    function proposeAdmin(address next) external;
    function acceptAdmin() external;

    function feeAddress() external view returns (address);
    function pendingFeeAddress() external view returns (address);
    function proposeFeeAddress(address next) external;
    function acceptFeeAddress() external;

    function referralCode() external view returns (bytes32);
    function setReferralCode(bytes32 code) external;

    function setExecutionKey(uint64 group, address key) external;
    function executionKey(uint64 group) external view returns (address);
    function checkIn(uint64 group) external;
    function stopped(uint64 group) external view returns (bool);
}
