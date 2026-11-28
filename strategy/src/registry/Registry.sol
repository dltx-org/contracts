// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ReferralCode} from "../lib/ReferralCode.sol";
import {IRegistry} from "./IRegistry.sol";

/*
 * The REGISTRY: one per chain, created through the deterministic deployer with the admin as its only
 * argument, so it has the same bytes and address on every chain. It is immutable and holds only DLTX's
 * shared operational data: the entries (kinds, versions, asset profiles, successors, and any other
 * category a reader names), the execution keys and their check-ins, the admin, DLTX's fee address and
 * the Hyperliquid referral code that new referral attempts set. It interprets no entry's data and holds
 * nothing about any user.
 *
 * An entry is listed by the admin in one call and is open from that call on; it may be retired later.
 * Listing a version makes it its line's newest; retiring the newest leaves the line with none until a
 * newer version is listed. Order between versions is the reader's to check, not the registry's.
 */
contract Registry is IRegistry {
    uint8 public constant KIND = 1;
    uint8 public constant VERSION = 2;
    uint8 public constant PROFILE = 3;
    uint8 public constant SUCCESSOR = 4;

    uint256 public constant STOP_AFTER = 7 days;

    address public admin;
    address public pendingAdmin;
    address public feeAddress;
    address public pendingFeeAddress;
    /// The Hyperliquid referral code, its ASCII bytes left-aligned and zero-padded; zero: none.
    bytes32 public referralCode;

    mapping(bytes32 => Entry) private entries;
    mapping(bytes32 => bytes32) public newest;

    mapping(uint64 => address) public executionKey;
    mapping(uint64 => uint256) public lastCheckIn;
    mapping(uint64 => uint256) public firstKeyAt;

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAllowed();
        _;
    }

    constructor(address firstAdmin) {
        admin = firstAdmin;
        emit AdminSet(address(0), firstAdmin);
    }

    // ── entries ──────────────────────────────────────────────────────────────────────────────────────

    function list(uint8 category, bytes32 line, bytes calldata data) external onlyAdmin returns (bytes32 id) {
        id = keccak256(abi.encode(category, line, data));
        if (entries[id].listedAt != 0) revert Exists();
        entries[id] =
            Entry({category: category, line: line, data: data, listedAt: uint64(block.timestamp), retiredAt: 0});
        if (category == VERSION) newest[line] = id;
        emit Listed(id, category, line, data);
    }

    function retire(bytes32 id) external onlyAdmin {
        Entry storage e = entries[id];
        if (e.listedAt == 0) revert Unknown();
        if (e.retiredAt != 0) revert Retired();
        e.retiredAt = uint64(block.timestamp);
        if (newest[e.line] == id) delete newest[e.line];
        emit RetiredEntry(id, e.line);
    }

    function entry(bytes32 id) external view returns (Entry memory) {
        return entries[id];
    }

    /// Listed and not retired.
    function isOpen(bytes32 id) external view returns (bool) {
        Entry storage e = entries[id];
        return e.listedAt != 0 && e.retiredAt == 0;
    }

    // ── the admin and the fee address ────────────────────────────────────────────────────────────────

    function proposeAdmin(address next) external onlyAdmin {
        pendingAdmin = next;
        emit AdminProposed(admin, next);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotAllowed();
        emit AdminSet(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    function proposeFeeAddress(address next) external onlyAdmin {
        pendingFeeAddress = next;
        emit FeeAddressProposed(feeAddress, next);
    }

    function acceptFeeAddress() external {
        if (msg.sender != pendingFeeAddress) revert NotAllowed();
        emit FeeAddressSet(feeAddress, msg.sender);
        feeAddress = msg.sender;
        pendingFeeAddress = address(0);
    }

    // ── the referral code ────────────────────────────────────────────────────────────────────────────

    /// Sets the referral code at once, for referral attempts made from then on; zero turns them off. A
    /// code that is not 1 to 20 bytes of ASCII capitals and digits, left-aligned with zeros after, is
    /// refused (`BadReferralCode`). It moves no money, so it has no propose and accept.
    function setReferralCode(bytes32 code) external onlyAdmin {
        if (code != 0 && !ReferralCode.isValid(code)) revert BadReferralCode();
        emit ReferralCodeSet(referralCode, code);
        referralCode = code;
    }

    // ── execution keys and check-ins ─────────────────────────────────────────────────────────────────

    /// Sets a group's key (zero clears it). The first key a group ever gets starts its clock.
    function setExecutionKey(uint64 group, address key) external onlyAdmin {
        emit ExecutionKeySet(group, executionKey[group], key);
        executionKey[group] = key;
        if (key != address(0) && firstKeyAt[group] == 0) firstKeyAt[group] = block.timestamp;
    }

    function checkIn(uint64 group) external {
        address key = executionKey[group];
        if (key == address(0) || msg.sender != key) revert NotAllowed();
        lastCheckIn[group] = block.timestamp;
        emit CheckedIn(group, block.timestamp);
    }

    /// True while the group has never had a key, and once more than STOP_AFTER has passed since its last
    /// check-in (or since its first key, if it never checked in). A cleared key cannot check in, so its
    /// group stops when that time runs out.
    function stopped(uint64 group) external view returns (bool) {
        if (firstKeyAt[group] == 0) return true;
        uint256 from = lastCheckIn[group];
        uint256 first = firstKeyAt[group];
        if (first > from) from = first;
        return block.timestamp > from + STOP_AFTER;
    }
}
