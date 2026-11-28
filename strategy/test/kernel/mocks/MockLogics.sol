// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IKernelLogic} from "../../../src/kernel/IKernelLogic.sol";
import {KernelMessages} from "../../../src/kernel/KernelMessages.sol";
import {Kernel} from "../../../src/kernel/Kernel.sol";
import {KernelStore} from "../../../src/kernel/KernelStore.sol";

/// A counter logic: its own storage at slots 0..2, far from the kernel's namespace.
contract MockCounter is IKernelLogic {
    error Boom(uint256 code);

    uint256 public count;
    uint256 public initValue;
    uint32 public upgradedFrom;
    uint32 public upgradedCalls;
    uint64 public group;

    function kernelInit(bytes calldata data) external virtual {
        initValue = abi.decode(data, (uint256));
        count = initValue;
    }

    function kernelUpgraded(uint32 fromNumber) external virtual {
        upgradedFrom = fromNumber;
        upgradedCalls += 1;
    }

    function kernelStop() external virtual {}

    function kernelStopState() external pure virtual returns (uint64, uint64) {
        return (0, 0);
    }

    function kernelLinks() external pure virtual returns (IKernelLogic.Link[] memory, bool) {}

    function kernelTransferred() external virtual {}

    function kernelGroup() external view virtual returns (uint64) {
        return group;
    }

    function setGroup(uint64 g) external {
        group = g;
    }

    function inc() external payable {
        count += 1;
    }

    function fail() external pure {
        revert Boom(42);
    }

    function echo(bytes calldata data) external pure returns (bytes memory) {
        return data;
    }
}

/// Writes any slot of the member, directly or through a helper it delegatecalls.
contract MockSlotWriter is MockCounter {
    function writeSlot(bytes32 slot, bytes32 value) external {
        assembly {
            sstore(slot, value)
        }
    }

    function writeVia(address helper, bytes32 slot, bytes32 value) external {
        (bool ok,) = helper.delegatecall(abi.encodeCall(SlotHelper.write, (slot, value)));
        require(ok, "helper");
    }

    /// Calls the kernel's switch through the member from inside a delegated call.
    function callSwitch(bytes32 release) external {
        Kernel(payable(address(this))).switchKernel(release);
    }

    /// Re-enters the kernel's signed upgrade from inside a delegated call.
    function relay(KernelMessages.Upgrade calldata u, bytes calldata sig) external {
        Kernel(payable(address(this))).upgradeSigned(u, sig);
    }
}

contract SlotHelper {
    function write(bytes32 slot, bytes32 value) external {
        assembly {
            sstore(slot, value)
        }
    }
}

/// A logic whose initialisation hook writes the kernel's namespace.
contract MockBadInit is MockCounter {
    bytes32 internal immutable TARGET;

    constructor(bytes32 target) {
        TARGET = target;
    }

    function kernelInit(bytes calldata) external override {
        bytes32 t = TARGET;
        assembly {
            sstore(t, 1)
        }
    }
}

/// A logic whose upgrade hook writes the kernel's namespace.
contract MockBadUpgraded is MockCounter {
    bytes32 internal immutable TARGET;

    constructor(bytes32 target) {
        TARGET = target;
    }

    function kernelUpgraded(uint32) external override {
        bytes32 t = TARGET;
        assembly {
            sstore(t, 1)
        }
    }
}

/// An ERC-1271 wallet that accepts every signature.
contract MockWallet1271 {
    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return 0x1626ba7e;
    }
}

/// A logic that holds a run, a count of stops and a strategy's links, and records the kernel's calls.
/// Its Stop refuses a member already stopped (`AlreadyStopped`) and one with no run (`NoRun`), else
/// stops and raises the count, as a member does. `mode` makes it misbehave: 1 its Stop writes the
/// kernel's word `poke`, 2 its Stop reverts, 3 its state read writes word `poke`, 4 its state read
/// reverts, 5 its Stop re-delivers a stored call to the member, 6 its state read does, 7 its Stop leaves
/// the count as it was, 8 its transfer hook writes word `poke`, 9 its links read writes word `poke`, 10
/// its transfer hook reverts. It does not inherit `IKernelLogic` so that its reads may write storage.
contract MockStop {
    error StopFailed();
    error StateFailed();
    error TransferFailed();
    error AlreadyStopped();
    error NoRun();

    uint64 public runEpoch;
    uint64 public stopCount;
    bool public stopped;
    uint32 public stopCalls;
    uint32 public transferCalls;
    uint8 public mode;
    uint256 public poke = 1;
    bytes internal replay;
    IKernelLogic.Link[] internal links;
    bool internal oneChain;

    function kernelInit(bytes calldata data) external {
        runEpoch = abi.decode(data, (uint64));
    }

    function kernelUpgraded(uint32) external {}

    function kernelGroup() external pure returns (uint64) {
        return 0;
    }

    function kernelStopState() external returns (uint64, uint64) {
        uint8 md = mode;
        if (md == 3) _poke();
        if (md == 4) revert StateFailed();
        if (md == 6) _replay();
        return (runEpoch, stopCount);
    }

    function kernelStop() external {
        uint8 md = mode;
        if (md == 1) _poke();
        if (md == 2) revert StopFailed();
        if (stopped) revert AlreadyStopped();
        if (runEpoch == 0) revert NoRun();
        stopped = true;
        if (md != 7) ++stopCount;
        stopCalls += 1;
        if (md == 5) _replay();
    }

    function kernelLinks() external returns (IKernelLogic.Link[] memory, bool) {
        if (mode == 9) _poke();
        return (links, oneChain);
    }

    function kernelTransferred() external {
        if (mode == 8) _poke();
        if (mode == 10) revert TransferFailed();
        transferCalls += 1;
    }

    function setEpoch(uint64 e) external {
        runEpoch = e;
    }

    /// The owner's Allow, as a member takes it: the stop lifted, the count kept.
    function allow() external {
        stopped = false;
    }

    function setMode(uint8 md, bytes calldata data) external {
        mode = md;
        replay = data;
    }

    function setPoke(uint256 word) external {
        poke = word;
    }

    /// The strategy as the kernel reads it: its links (any number, each on its chain), and whether all
    /// live on this chain.
    function setLinks(IKernelLogic.Link[] calldata links_, bool oneChain_) external {
        delete links;
        for (uint256 i; i < links_.length; ++i) {
            links.push(links_[i]);
        }
        oneChain = oneChain_;
    }

    /// A logic's own call to the reserved Stop through the member.
    function callStop() external {
        IKernelLogic(address(this)).kernelStop();
    }

    /// Flips the top bit of kernel word `poke`, so the write always changes it, whatever it holds.
    function _poke() internal {
        bytes32 t = bytes32(uint256(KernelStore.SLOT) + poke);
        assembly {
            sstore(t, xor(sload(t), shl(255, 1)))
        }
    }

    /// Replays once: the mode is cleared first, so the replayed call does not replay again.
    function _replay() internal {
        mode = 0;
        (bool ok, bytes memory ret) = address(this).call(replay);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}
