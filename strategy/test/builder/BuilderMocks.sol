// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IKernelLogic} from "../../src/kernel/IKernelLogic.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {MemberInit} from "../../src/Types.sol";

/// Records every member's initialisation, in order, with the member's USDC balance at that moment.
contract InitRecorder {
    address[] public members;
    uint256[] public balances;

    function record(address member, uint256 balance) external {
        members.push(member);
        balances.push(balance);
    }

    function count() external view returns (uint256) {
        return members.length;
    }
}

interface IBalance {
    function balanceOf(address) external view returns (uint256);
}

/// A member logic that keeps the `MemberInit` it was handed and reports its initialisation. As a leg it
/// records a creation's run once the owner's signature of `Create(configHash, run)` holds (ECDSA, or
/// ERC-1271 of an owner with code); as a hub logic it answers the funding token it was built with.
contract MockMemberLogic is IKernelLogic {
    InitRecorder internal immutable RECORDER;
    address internal immutable TOKEN;

    bytes internal stored;
    uint64 public recordedEpoch;
    uint64 public recordedGroup;
    uint256 public runsRecorded;

    constructor(InitRecorder recorder, address token) {
        RECORDER = recorder;
        TOKEN = token;
    }

    function fundingToken() external view returns (address) {
        return TOKEN;
    }

    function kernelInit(bytes calldata data) external {
        stored = data;
        uint256 bal = TOKEN.code.length == 0 ? 0 : IBalance(TOKEN).balanceOf(address(this));
        RECORDER.record(address(this), bal);
    }

    function recordRun(OwnerMessages.Run calldata r, bytes32 configHash, bytes calldata sig) external {
        bytes32 d = OwnerSig.digest(OwnerMessages.hashCreate(configHash, r));
        require(OwnerSig.isOwnerSignature(Kernel(payable(address(this))).owner(), d, sig), "not the owner's");
        recordedEpoch = r.runEpoch;
        recordedGroup = r.group;
        runsRecorded++;
    }

    function kernelUpgraded(uint32) external {}

    function kernelStop() external {}

    function kernelStopState() external pure returns (uint64, uint64) {
        return (0, 0);
    }

    function kernelLinks() external pure returns (IKernelLogic.Link[] memory, bool) {}

    function kernelTransferred() external {}

    function kernelGroup() external pure returns (uint64) {
        return 0;
    }

    function memberInit() external view returns (MemberInit memory) {
        return abi.decode(stored, (MemberInit));
    }
}

/// A hub logic for a kind of the hub alone: it takes only a one-member `MemberInit` naming itself, records
/// run 1 in the creation's group, answers the kernel's Stop (each Stop raises its count of stops), links
/// to no other member, and keeps what each kernel hook handed it.
contract MockSoloHubLogic is IKernelLogic {
    InitRecorder internal immutable RECORDER;
    address internal immutable TOKEN;

    bytes internal stored;
    uint64 public runEpoch;
    uint64 public group;
    uint64 public stopCount;
    uint32 public upgradedFrom;
    uint256 public transfers;

    constructor(InitRecorder recorder, address token) {
        RECORDER = recorder;
        TOKEN = token;
    }

    function fundingToken() external view returns (address) {
        return TOKEN;
    }

    function kernelInit(bytes calldata data) external {
        MemberInit memory mi = abi.decode(data, (MemberInit));
        require(
            mi.members.length == 1 && mi.addresses.length == 1 && mi.index == 0 && mi.addresses[0] == address(this),
            "not a hub alone"
        );
        stored = data;
        runEpoch = 1;
        group = mi.group;
        RECORDER.record(address(this), IBalance(TOKEN).balanceOf(address(this)));
    }

    function kernelUpgraded(uint32 fromNumber) external {
        upgradedFrom = fromNumber;
    }

    function kernelStop() external {
        stopCount++;
    }

    function kernelStopState() external view returns (uint64, uint64) {
        return (runEpoch, stopCount);
    }

    function kernelLinks() external pure returns (IKernelLogic.Link[] memory, bool) {
        return (new IKernelLogic.Link[](0), true);
    }

    function kernelTransferred() external {
        transfers++;
    }

    function kernelGroup() external view returns (uint64) {
        return group;
    }

    function memberInit() external view returns (MemberInit memory) {
        return abi.decode(stored, (MemberInit));
    }
}

/// A minimal USDC with EIP-2612 `permit`. Its domain is computed from its own address and the chain, so it
/// works once etched at USDC's address.
contract MockUSDC {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public nonces;

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("USD Coin"),
                keccak256("2"),
                block.chainid,
                address(this)
            )
        );
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        require(a >= amount, "allowance");
        allowance[from][msg.sender] = a - amount;
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(block.timestamp <= deadline, "expired");
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner]++, deadline));
        bytes32 d = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
        address signer = ecrecover(d, v, r, s);
        require(signer != address(0) && signer == owner, "permit");
        allowance[owner][spender] = value;
    }
}

/// A contract wallet: ERC-1271 accepts every signature, and it relays any call its deployer makes.
contract MockWallet {
    address internal immutable DEPLOYER;

    constructor() {
        DEPLOYER = msg.sender;
    }

    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return 0x1626ba7e;
    }

    function exec(address target, bytes calldata data) external returns (bytes memory) {
        require(msg.sender == DEPLOYER, "deployer");
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        return ret;
    }
}
