// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {Test} from "forge-std/Test.sol";
import {HyperCore} from "../../src/lib/HyperCore.sol";

/// A cheatcode the pinned forge-std does not declare: marks an address and its storage cold.
interface VmCoolGB {
    function cool(address target) external;
}

/*
 * Stands in for a contract while a call is measured: it runs the real code (by DELEGATECALL, in the
 * stood-in-for contract's storage), then, for one of its listed selectors in a frame that began with at
 * most `CAP` gas (a capped read), burns what the frame has left but its return's own. A capped read then
 * spends its whole allowance and still answers as the real code does, so the path measured is the real
 * one and its gas is that of the nested allowances.
 */
contract GasHog {
    address internal immutable REAL;
    uint256 internal immutable CAP;
    /// Up to eight selectors, packed from the high end; zero ends the list.
    bytes32 internal immutable SELS;

    constructor(address real, uint256 cap, bytes4[] memory sels) {
        require(sels.length <= 8, "eight at most");
        bytes32 packed;
        for (uint256 i; i < sels.length; ++i) {
            packed |= bytes32(sels[i]) >> (32 * i);
        }
        (REAL, CAP, SELS) = (real, cap, packed);
    }

    fallback(bytes calldata) external payable returns (bytes memory) {
        bool burn = gasleft() <= CAP && _listed(msg.sig);
        (bool ok, bytes memory out) = REAL.delegatecall(msg.data);
        if (burn) {
            while (gasleft() > 6_000) {}
        }
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(out, 0x20), mload(out))
            }
        }
        return out;
    }

    function _listed(bytes4 s) internal view returns (bool) {
        bytes32 packed = SELS;
        for (uint256 i; i < 8; ++i) {
            bytes4 one = bytes4(packed << (32 * i));
            if (one == bytes4(0)) return false;
            if (one == s) return true;
        }
        return false;
    }
}

/// The test world's HyperCore state, as the read precompiles' stubs ask it.
interface ICoreStateGB {
    function answer(address precompile, bytes calldata input) external view returns (bool ok, bytes memory out);
}

/// The borrow-lend reserve's answer (0x812) of a world that holds one (`PortfolioMarginCoreState` at `PORTFOLIO_MARGIN_STATE`), as
/// `PortfolioMarginPrecompileStub` gives it; empty when the world holds none for the token.
library ReserveAnswerGB {
    address internal constant PORTFOLIO_MARGIN_STATE = 0x00000000000000000000000000000000c0eC0dE1;

    function answer(bytes calldata input) internal view returns (bytes memory out) {
        if (uint160(address(this)) != 0x812 || PORTFOLIO_MARGIN_STATE.code.length == 0) return out;
        (bool ok, bytes memory r) =
            PORTFOLIO_MARGIN_STATE.staticcall(abi.encodeWithSignature("reserves(uint64)", abi.decode(input, (uint64))));
        if (!ok) return out;
        (uint64 balance, uint64 util, uint64 px, uint64 ltv, uint64 supplied, uint64 borrowed, bool set) =
            abi.decode(r, (uint64, uint64, uint64, uint64, uint64, uint64, bool));
        if (set) out = abi.encode(uint64(0), uint64(0), balance, util, px, ltv, supplied, borrowed);
    }
}

/*
 * A HyperCore read precompile that refuses every capped read as HyperEVM refuses one (an unknown or
 * delisted perp, token or DEX): in a frame that began with at most `HyperCore.READ_GAS` (a capped read,
 * `staticcall{gas: READ_GAS}`) it halts on INVALID, which spends the frame's whole allowance and fails the
 * call, so the caller takes its refusal path (a `try` read's false or 0, a skip, a revert) and the figure
 * holds each capped read at its cap. An uncapped read (all the gas) is answered from the world's
 * `CoreState` as `PrecompileStub` does, unless it is entered with under `READ_GAS` left, which only
 * refuses it.
 */
contract RefusingPrecompileStub {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;

    fallback(bytes calldata input) external returns (bytes memory) {
        if (gasleft() <= HyperCore.READ_GAS) {
            assembly ("memory-safe") {
                invalid()
            }
        }
        bytes memory reserve = ReserveAnswerGB.answer(input);
        if (reserve.length != 0) return reserve;
        (bool ok, bytes memory out) = ICoreStateGB(STATE).answer(address(this), input);
        if (!ok) revert("precompile error");
        return out;
    }
}

/*
 * A HyperCore read precompile whose capped reads are answered at their whole cost: it answers from the
 * world's `CoreState` as `PrecompileStub` does, then, in a frame that began with at most
 * `HyperCore.READ_GAS` (a capped read), burns the frame down to `AtCapPrecompileStub.KEPT` gas before it
 * returns; an uncapped read is answered and not burnt. The call then takes its whole answered path with
 * each capped read at its cap, whatever HyperCore would answer: the bound for any mix of refused and
 * answered reads, a refused read costing its cap and taking a branch that answers no more. The gas a burnt
 * read keeps is at most `GasBar.AT_CAP_SLACK`, added back for every read made (`<name>_reads_at_cap`).
 */
contract AtCapPrecompileStub {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    /// The gas the burn stops at; it keeps at most this and one turn of its loop.
    uint256 internal constant KEPT = 100;

    fallback(bytes calldata input) external returns (bytes memory) {
        bool capped = gasleft() <= HyperCore.READ_GAS;
        bytes memory out = ReserveAnswerGB.answer(input);
        if (out.length == 0) {
            bool ok;
            (ok, out) = ICoreStateGB(STATE).answer(address(this), input);
            if (!ok) revert("precompile error");
        }
        if (capped) {
            assembly ("memory-safe") {
                let p := add(out, 0x20)
                let n := mload(out)
                // bounded by a count too: a read made while a mock has gas metering paused would never end
                for { let i := 0 } and(gt(gas(), KEPT), lt(i, 20000)) { i := add(i, 1) } {}
                return(p, n)
            }
        }
        return out;
    }
}

/*
 * The gas bar: every call at most half the smallest block gas limit of the chain it runs on, measured as
 * a whole transaction from cold. `_need` finds the least gas limit a transaction sending the call needs
 * for the call to do exactly what it does with all the gas it wants (the same logs and the same storage
 * written: every nested allowance and admission floor met, no `try` taking a cheaper failure), every
 * account the call touches cold, plus the transaction's intrinsic gas (21,000 and its calldata, 4 a zero
 * byte and 16 any other). The state is then left as the call leaves it.
 *
 * On HyperEVM, with HyperCore's read precompiles stubbed, each call is measured a second time with every
 * capped precompile read refused at its whole `READ_GAS` (`RefusingPrecompileStub`), as a delisted perp
 * or token makes it, and held to the same bar: `<name>_reads_refused` when the call goes on past its
 * refused reads, or `<name>_reads_refused_reverts` when it fails closed on them (a gate that cannot read
 * the leg flat, a reading that cannot be taken, a creation that cannot read its perp), measured as the
 * reverting transaction's gas from cold. Which of the two the design requires is the caller's to assert
 * (`_readsRefusedGoOn`, `_readsRefusedFailClosed`). A third time with every capped read answered at its
 * whole cap (`AtCapPrecompileStub`, `<name>_reads_at_cap`): the call's answered path at its reads' caps, the
 * bound for any mix of refused and answered reads, the burnt reads' kept gas added back (`AT_CAP_SLACK` per read
 * made), held to the bar too; a call that fails there where it goes on as answered fails the test.
 */
abstract contract GasBar is Test {
    /// HyperEVM: half its small block's 3,000,000, the most a wallet sends without the big-block opt-in.
    uint256 internal constant HYPEREVM_BAR = 1_500_000;
    /// Arbitrum: half the 32,000,000 a transaction may use there.
    uint256 internal constant ARBITRUM_BAR = 16_000_000;
    /// Ethereum: a transaction's cap (2^24, EIP-7825), under half its block of 60,000,000.
    uint256 internal constant ETHEREUM_BAR = 16_777_216;
    /// The gas the reference run of a measured call is given.
    uint256 internal constant REFERENCE_GAS = 30_000_000;

    address internal constant CORE_WRITER_AT = 0x3333333333333333333333333333333333333333;
    /// HyperEVM's CoreWriter as deployed at 0x3333…3333 (its runtime code read from the chain): it spends
    /// about 20,000 gas in a loop and logs the action, nothing else. The behaviour worlds' CoreWriter keeps
    /// every action in storage, which the real one never does; a figure is measured on this one.
    bytes internal constant CORE_WRITER_CODE =
        hex"608060405234801561000f575f5ffd5b5060043610610029575f3560e01c806317938e131461002d575b5f5ffd5b61004760048036038101906100429190610123565b610049565b005b5f5f90505b61019081101561006557808060010191505061004e565b503373ffffffffffffffffffffffffffffffffffffffff167f8c7f585fb295f7eb1e6aeb8fba61b23a4fe60beda405f0045073b185c74412e383836040516100ae9291906101c8565b60405180910390a25050565b5f5ffd5b5f5ffd5b5f5ffd5b5f5ffd5b5f5ffd5b5f5f83601f8401126100e3576100e26100c2565b5b8235905067ffffffffffffffff811115610100576100ff6100c6565b5b60208301915083600182028301111561011c5761011b6100ca565b5b9250929050565b5f5f60208385031215610139576101386100ba565b5b5f83013567ffffffffffffffff811115610156576101556100be565b5b610162858286016100ce565b92509250509250929050565b5f82825260208201905092915050565b828183375f83830152505050565b5f601f19601f8301169050919050565b5f6101a7838561016e565b93506101b483858461017e565b6101bd8361018c565b840190509392505050565b5f6020820190508181035f8301526101e181848661019c565b9050939250505056fea2646970667358221220f01517e1fbaff8af4bd72cb063cccecbacbb00b07354eea7dd52265d355474fb64736f6c634300081c0033";
    /// The RawAction event the real CoreWriter logs.
    bytes32 internal constant RAW_ACTION = keccak256("RawAction(address,bytes)");

    /// The real CoreWriter's code at 0x3333…3333 (the behaviour mock's storage stays, unread).
    function _realCoreWriter() internal {
        vm.etch(CORE_WRITER_AT, CORE_WRITER_CODE);
    }

    /// How many CoreWriter actions the last measured call sent (its RawAction logs).
    uint256 internal lastActions;
    /// When set, a figure over its bar is recorded in `overBar` instead of failing the test: for a layout
    /// measured to show it cannot be listed.
    bool internal recordOnly;
    string[] internal overBar;
    /// Whether the last measured call reverted with every capped HyperCore read refused, and the selector
    /// of its error (both clear off HyperEVM).
    bool internal lastRefusedReverted;
    bytes4 internal lastRefusedError;

    /// The bar on chain `chainId`.
    function _barOf(uint256 chainId) internal pure returns (uint256) {
        if (chainId == 999) return HYPEREVM_BAR;
        if (chainId == 42161) return ARBITRUM_BAR;
        if (chainId == 1) return ETHEREUM_BAR;
        revert("no bar for this chain");
    }

    /// Accounts never cooled: the cheatcodes and the test, which a transaction never touches.
    address[] internal _neverCool;

    /// The capped reads of a leg (the hub's `status()`, `holdings()` and `owed()`, and the leg's own
    /// `runAdmissible()` and `exitReady()`), each spending its whole allowance (at most `OWED_GAS`, the
    /// largest) at the leg logic `logic`.
    function _hogLeg(address logic) internal {
        bytes4[] memory s = new bytes4[](5);
        s[0] = bytes4(keccak256("status()"));
        s[1] = bytes4(keccak256("holdings()"));
        s[2] = bytes4(keccak256("owed()"));
        s[3] = bytes4(keccak256("runAdmissible()"));
        s[4] = bytes4(keccak256("exitReady()"));
        _hog(logic, 300_000, s);
    }

    /// The registry's two bounded reads (`stopped`, `feeAddress`), each spending its whole 30,000.
    function _hogRegistry(address registry) internal {
        bytes4[] memory s = new bytes4[](2);
        s[0] = bytes4(keccak256("stopped(uint64)"));
        s[1] = bytes4(keccak256("feeAddress()"));
        _hog(registry, 30_000, s);
    }

    /// `real`'s code moved to a fresh address and a `GasHog` over it put in its place: each listed
    /// selector's capped call spends its whole allowance. Returns the copy's address.
    function _hog(address real, uint256 cap, bytes4[] memory sels) internal returns (address copy) {
        copy = address(uint160(uint256(keccak256(abi.encode("dltx.test.hog", real)))));
        vm.etch(copy, real.code);
        GasHog h = new GasHog(copy, cap, sels);
        vm.etch(real, address(h).code);
        _neverCool.push(copy);
    }

    /// The least gas limit a transaction from `from` sending `data` (and `value`) to `target` needs, from
    /// cold; written to the `group` snapshot as `name`, and held to the bar of the chain the world is on.
    /// On HyperEVM the call is measured with its capped HyperCore reads refused first (`_needReadsRefused`).
    /// The call is then made with all the gas it wants, its state kept.
    function _need(string memory group, string memory name, address from, address target, bytes memory data, uint256 value)
        internal
        returns (uint256 figure)
    {
        (lastRefusedReverted, lastRefusedError) = (false, bytes4(0));
        if (_hyperCoreStubbed()) {
            _needReadsRefused(group, name, from, target, data, value);
            _needReadsAtCap(group, name, from, target, data, value);
        }
        uint256 snap = vm.snapshotState();
        // each run in a frame of its own, so that what it records is freed with it
        (bool ok, address[] memory touched) = this.gasBarTouched(from, target, data, value);
        vm.revertToState(snap);
        if (!ok) _send(from, target, data, value, REFERENCE_GAS, true); // the reference run's own reason
        figure = _least(snap, touched, from, target, data, value);
        vm.revertToState(snap);
        _cool(touched);
        lastActions = this.gasBarFinal(from, target, data, value);
        _held(group, name, figure);
    }

    /// Whether the world is on HyperEVM with HyperCore's read precompiles stubbed (code at 0x800).
    function _hyperCoreStubbed() internal view returns (bool) {
        return block.chainid == 999 && HyperCore.PX_POSITION.code.length != 0;
    }

    /// The call measured from the same state with every read precompile (0x800–0x812) replaced by
    /// `RefusingPrecompileStub`, so each capped read spends its whole `READ_GAS` and fails; the state, the
    /// stubs' code included, is then undone, and the figure held.
    function _needReadsRefused(
        string memory group,
        string memory name,
        address from,
        address target,
        bytes memory data,
        uint256 value
    ) internal {
        uint256 before = vm.snapshotState();
        bytes memory refusing = type(RefusingPrecompileStub).runtimeCode;
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            vm.etch(address(a), refusing);
        }
        uint256 snap = vm.snapshotState();
        (bool ok, address[] memory touched) = this.gasBarTouched(from, target, data, value);
        vm.revertToState(snap);
        uint256 figure;
        bytes4 err;
        if (ok) {
            figure = _least(snap, touched, from, target, data, value);
        } else {
            (bool succeeded,, uint256 used) = _attempt(snap, touched, from, target, data, value, REFERENCE_GAS);
            require(!succeeded, "the refusal did not repeat");
            figure = used + _intrinsic(data);
            vm.revertToState(snap);
            bytes memory why = this.gasBarReason(from, target, data, value);
            if (why.length >= 4) err = bytes4(why);
        }
        // the state undone first: what follows is recorded in the test's own storage (`overBar`)
        vm.revertToState(before);
        (lastRefusedReverted, lastRefusedError) = (!ok, err);
        _held(group, string.concat(name, ok ? "_reads_refused" : "_reads_refused_reverts"), figure);
    }

    /// The call measured from the same state with every read precompile (0x800–0x812) replaced by
    /// `AtCapPrecompileStub`, each capped read answered at its whole `READ_GAS`, `AT_CAP_SLACK` added per read
    /// made; the state, the stubs' code included, is then undone, and the figure held.
    function _needReadsAtCap(
        string memory group,
        string memory name,
        address from,
        address target,
        bytes memory data,
        uint256 value
    ) internal {
        uint256 before = vm.snapshotState();
        bytes memory atCap = type(AtCapPrecompileStub).runtimeCode;
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            vm.etch(address(a), atCap);
        }
        uint256 snap = vm.snapshotState();
        (bool ok, address[] memory touched) = this.gasBarTouched(from, target, data, value);
        vm.revertToState(snap);
        uint256 figure;
        if (ok) {
            uint256 reads = this.gasBarReads(from, target, data, value);
            figure = _least(snap, touched, from, target, data, value) + reads * AT_CAP_SLACK;
        }
        // the state undone first: what follows is recorded in the test's own storage (`overBar`)
        vm.revertToState(before);
        string memory as_ = string.concat(name, "_reads_at_cap");
        if (!ok) {
            if (!recordOnly) revert(string.concat(as_, ": fails with its reads answered at their caps"));
            overBar.push(string.concat(as_, "_reverts"));
            return;
        }
        _held(group, as_, figure);
    }

    /// What a read `AtCapPrecompileStub` burnt may keep (`KEPT`, its loop's last turn and its return), added
    /// back per read made; `ExitSmallBlockTest` holds a burnt read to it.
    uint256 internal constant AT_CAP_SLACK = 200;

    /// How many reads of HyperCore's precompiles (0x800–0x812) the call makes, capped or not, from a run
    /// whose state the caller undoes.
    function gasBarReads(address from, address target, bytes memory data, uint256 value)
        external
        returns (uint256 n)
    {
        vm.startStateDiffRecording();
        _send(from, target, data, value, REFERENCE_GAS, true);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        for (uint256 i; i < acc.length; ++i) {
            uint160 a = uint160(acc[i].account);
            bool read = acc[i].kind == VmSafe.AccountAccessKind.StaticCall || acc[i].kind == VmSafe.AccountAccessKind.Call;
            if (a >= 0x800 && a <= 0x812 && read) ++n;
        }
    }

    /// On HyperEVM: the last measured call went on with every capped HyperCore read refused.
    function _readsRefusedGoOn(string memory name) internal view {
        if (_hyperCoreStubbed()) assertFalse(lastRefusedReverted, string.concat(name, ": goes on past refused reads"));
    }

    /// On HyperEVM: the last measured call failed closed with `err` with every capped HyperCore read refused.
    function _readsRefusedFailClosed(string memory name, bytes4 err) internal view {
        if (!_hyperCoreStubbed()) return;
        assertTrue(lastRefusedReverted, string.concat(name, ": fails closed on refused reads"));
        assertEq(bytes32(lastRefusedError), bytes32(err), string.concat(name, ": its refusal"));
    }

    /// The call's revert data, from a run whose state the caller undoes.
    function gasBarReason(address from, address target, bytes memory data, uint256 value)
        external
        returns (bytes memory why)
    {
        vm.deal(from, from.balance + value);
        vm.prank(from);
        (, why) = target.call{gas: REFERENCE_GAS, value: value}(data);
    }

    /// The least gas limit, from cold and its intrinsic gas included, at which the call from the state
    /// `snap` does exactly what it does with all the gas it wants.
    function _least(
        uint256 snap,
        address[] memory touched,
        address from,
        address target,
        bytes memory data,
        uint256 value
    ) internal returns (uint256) {
        (bool ok, bytes32 want, uint256 used) = _attempt(snap, touched, from, target, data, value, REFERENCE_GAS);
        require(ok, "the reference run reverted");
        uint256 lo = used;
        uint256 hi = used + used / 4 + 700_000;
        if (hi > REFERENCE_GAS) hi = REFERENCE_GAS;
        (bool same, bytes32 got,) = _attempt(snap, touched, from, target, data, value, hi);
        if (!same || got != want) hi = REFERENCE_GAS;
        while (hi - lo > 2_000) {
            uint256 mid = (lo + hi) / 2;
            (same, got,) = _attempt(snap, touched, from, target, data, value, mid);
            if (same && got == want) hi = mid;
            else lo = mid;
        }
        return hi + _intrinsic(data);
    }

    /// `figure` written to the `group` snapshot as `name` and held to the bar of the chain the world is on.
    function _held(string memory group, string memory name, uint256 figure) internal {
        vm.snapshotValue(group, name, figure);
        emit log_named_uint(name, figure);
        if (!recordOnly) assertLe(figure, _barOf(block.chainid), name);
        else if (figure > _barOf(block.chainid)) overBar.push(name);
    }

    /// Whether the call succeeds and the accounts it touches, from a run whose state the caller undoes.
    function gasBarTouched(address from, address target, bytes memory data, uint256 value)
        external
        returns (bool ok, address[] memory)
    {
        vm.startStateDiffRecording();
        ok = _send(from, target, data, value, REFERENCE_GAS, false);
        return (ok, _touched(vm.stopAndReturnStateDiff()));
    }

    /// The call with all the gas it wants, its state kept: how many CoreWriter actions it sent.
    function gasBarFinal(address from, address target, bytes memory data, uint256 value) external returns (uint256 n) {
        vm.recordLogs();
        _send(from, target, data, value, REFERENCE_GAS, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == CORE_WRITER_AT && logs[i].topics[0] == RAW_ACTION) ++n;
        }
    }

    /// One run of the call given `gasLimit` from the state `snap`, in a frame of its own.
    function _attempt(
        uint256 snap,
        address[] memory touched,
        address from,
        address target,
        bytes memory data,
        uint256 value,
        uint256 gasLimit
    ) internal returns (bool, bytes32, uint256) {
        vm.revertToState(snap);
        return this.gasBarAttempt(touched, from, target, data, value, gasLimit);
    }

    /// One run of the call given `gasLimit`, every touched account cold: whether it succeeded, a digest of
    /// what it did (its logs and the storage it wrote), and the gas it used.
    function gasBarAttempt(
        address[] memory touched,
        address from,
        address target,
        bytes memory data,
        uint256 value,
        uint256 gasLimit
    ) external returns (bool ok, bytes32 digest, uint256 used) {
        _cool(touched);
        vm.recordLogs();
        vm.startStateDiffRecording();
        ok = _send(from, target, data, value, gasLimit, false);
        used = vm.lastCallGas().gasTotalUsed;
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok) digest = _digest(acc, logs);
    }

    /// The call sent by `from` with `gasLimit`; reverts with the call's reason when `must`.
    function _send(address from, address target, bytes memory data, uint256 value, uint256 gasLimit, bool must)
        internal
        returns (bool ok)
    {
        vm.deal(from, from.balance + value);
        vm.prank(from);
        bytes memory ret;
        (ok, ret) = target.call{gas: gasLimit, value: value}(data);
        if (!ok && must) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    /// A transaction's intrinsic gas for `data`: 21,000, then 4 a zero byte and 16 any other.
    function _intrinsic(bytes memory data) internal pure returns (uint256 g) {
        g = 21_000;
        for (uint256 i; i < data.length; ++i) {
            g += data[i] == 0 ? 4 : 16;
        }
    }

    /// The logs and every storage write that stayed (account, slot, value), in order.
    function _digest(Vm.AccountAccess[] memory acc, Vm.Log[] memory logs) internal pure returns (bytes32 d) {
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].reverted) continue;
            Vm.StorageAccess[] memory s = acc[i].storageAccesses;
            for (uint256 j; j < s.length; ++j) {
                if (!s[j].isWrite || s[j].reverted) continue;
                d = keccak256(abi.encode(d, s[j].account, s[j].slot, s[j].newValue));
            }
        }
        for (uint256 i; i < logs.length; ++i) {
            d = keccak256(abi.encode(d, logs[i].emitter, logs[i].topics, logs[i].data));
        }
    }

    /// Every account a recorded call touched, but the cheatcodes', the test's and the hogs' copies.
    function _touched(Vm.AccountAccess[] memory acc) internal view returns (address[] memory out) {
        address[] memory all = new address[](acc.length * 2);
        uint256 n;
        for (uint256 i; i < acc.length; ++i) {
            n = _add(all, n, acc[i].account);
            n = _add(all, n, acc[i].accessor);
        }
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = all[i];
        }
    }

    /// `a` added to the first `n` of `all` unless there or never cooled; the new count.
    function _add(address[] memory all, uint256 n, address a) internal view returns (uint256) {
        if (a == address(vm) || a == address(this) || _excluded(a)) return n;
        for (uint256 j; j < n; ++j) {
            if (all[j] == a) return n;
        }
        all[n] = a;
        return n + 1;
    }

    function _excluded(address a) internal view returns (bool) {
        for (uint256 i; i < _neverCool.length; ++i) {
            if (_neverCool[i] == a) return true;
        }
        return false;
    }

    function _cool(address[] memory touched) internal {
        for (uint256 i; i < touched.length; ++i) {
            VmCoolGB(address(vm)).cool(touched[i]);
        }
    }
}
