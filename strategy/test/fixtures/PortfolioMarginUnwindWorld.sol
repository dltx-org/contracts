// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {GasBar} from "./GasBar.sol";
import {PortfolioMarginWorld} from "./PortfolioMarginWorld.sol";
import {MockCoreWriter} from "../mocks/Mocks.sol";
import {PortfolioMarginCoreState, PortfolioMarginDepositWallet, PortfolioMarginPrecompileStub} from "../mocks/PortfolioMarginMocks.sol";
import {IHyperliquidPortfolioMarginLegRoute, IHyperliquidPortfolioMarginLegUnwind} from "../../src/interfaces/IHyperliquidPortfolioMarginLeg.sol";
import {HyperCore} from "../../src/lib/HyperCore.sol";
import {HyperliquidPortfolioMarginStore} from "../../src/HyperliquidPortfolioMarginLegState.sol";
import {HyperliquidPortfolioMarginLegUnwind} from "../../src/HyperliquidPortfolioMarginLegUnwind.sol";

/// The cheatcode that makes an account cold again.
interface VmCoolU {
    function cool(address target) external;
}

/*
 * The portfolio-margin leg's unwind world: `PortfolioMarginWorld` with HyperCore's portfolio-margin reads (refused
 * or at their cap on demand), a run recorded, and the helpers the unwind's tests share: the account set
 * on the mock HyperCore (`_play`), a step by a stranger, the expected order of the search, and a call's
 * gas from cold on HyperEVM's real CoreWriter. A test contract on it runs at Cancun, which that
 * CoreWriter's code needs.
 */
abstract contract PortfolioMarginUnwindWorld is PortfolioMarginWorld, GasBar {
    uint256 internal constant BAR = 1_500_000;
    address internal constant PORTFOLIO_MARGIN_STATE = 0x00000000000000000000000000000000c0eC0dE1;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    uint32 internal constant SPOT_DEX = type(uint32).max;
    uint64 internal constant USDC = 0;
    /// The least HYPE kept for the transfers' fee at a zero base fee, Core wei
    uint64 internal constant RESERVE = 20_000;
    /// The reduce band of the world's owner
    uint16 internal constant BAND = 15;

    PortfolioMarginCoreState internal portfolioMargin;
    uint128 internal cloid;
    uint256 internal rawActions;

    /// The account the search plays: HYPE held (8 decimals), the short (0.01 HYPE), the net USDC (8
    /// decimals, below zero a loan).
    struct Sim {
        uint64 hype8;
        uint64 short_;
        int256 net8;
    }

    function setUp() public virtual override {
        super.setUp();
        vm.etch(PORTFOLIO_MARGIN_STATE, type(PortfolioMarginCoreState).runtimeCode);
        portfolioMargin = PortfolioMarginCoreState(PORTFOLIO_MARGIN_STATE);
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            if (a != 0x80C) vm.etch(address(a), type(PortfolioMarginPrecompileStub).runtimeCode);
        }
        vm.etch(CDW, type(PortfolioMarginDepositWallet).runtimeCode);
        portfolioMargin.setReserve(HYPE, 0, 6_500, SPOT_PX);
        portfolioMargin.setReserve(USDC, 1e17, 0, 1);
        _run();
    }

    function _u() internal view returns (IHyperliquidPortfolioMarginLegUnwind) {
        return IHyperliquidPortfolioMarginLegUnwind(address(legP));
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    function _step() internal {
        vm.prank(address(0xBEEF));
        _u().unwindStep();
    }

    function _order(bool spot, bool isBuy, uint64 steps, bool reduceOnly) internal {
        if (steps == 0) {
            // a sale and a buyback on record, each one step, so every clock is read
            core.setBorrowLend(address(legP), HYPE, 0, 1e8);
            core.setPosition(address(legP), uint16(PERP), -26);
            vm.prank(_key());
            IHyperliquidPortfolioMarginLegRoute(address(legP)).order(true, false, 1e6, false, ++cloid);
            vm.prank(_key());
            IHyperliquidPortfolioMarginLegRoute(address(legP)).order(false, true, 1e6, true, ++cloid);
            core.setPosition(address(legP), uint16(PERP), 0);
            core.setBorrowLend(address(legP), HYPE, 0, 0);
            return;
        }
        vm.prank(_key());
        IHyperliquidPortfolioMarginLegRoute(address(legP)).order(spot, isBuy, steps * 1e6, reduceOnly, ++cloid);
    }

    /// The bootstrap's short sent and shown, read by the next order, the flight settled.
    function _portfolioMarginOn() internal {
        IHyperliquidPortfolioMarginLegRoute(address(legP)).enablePortfolioMargin();
        _order(false, false, 26, false);
        core.setPosition(address(legP), uint16(PERP), -26);
        _order(false, true, 1, true);
        _settle();
    }

    /// The switch back applied on the mock: `hype8` HYPE moved from the reserve to spot, the reserve empty.
    function _switchApplied(uint64 hype8) internal {
        core.setBorrowLend(address(legP), HYPE, 0, 0);
        core.setSpot(address(legP), HYPE, hype8);
    }

    /// The id of the last CoreWriter action.
    function _lastActionId() internal view returns (uint24) {
        bytes memory d = MockCoreWriter(CORE_WRITER).action(MockCoreWriter(CORE_WRITER).count() - 1).data;
        return uint24(bytes3(_slice(d, 1, 3)));
    }

    function _settle() internal {
        core.setL1Block(core.l1Block() + 260);
    }

    /// The leg stopped by its escape hatch, the registry's group stopped.
    function _stopped() internal {
        reg.setStopped(GROUP, true);
        legP.stopStopped();
        core.setMargin(0, address(legP), 0, 0, 0);
        vm.roll(block.number + 3);
    }

    /// The account of `m` on the mock HyperCore, in portfolio margin.
    function _play(Sim memory m) internal {
        core.setBorrowLend(address(legP), HYPE, 0, m.hype8);
        core.setPosition(address(legP), uint16(PERP), -int64(m.short_));
        if (m.net8 < 0) core.setBorrowLend(address(legP), USDC, uint64(uint256(-m.net8)), 0);
        else core.setBorrowLend(address(legP), USDC, 0, uint64(uint256(m.net8)));
        core.setMargin(0, address(legP), 0, 0, 0);
    }

    /// The sale the unwind may send of `hype8` (all in flight settled): whether HYPE is above the reserve,
    /// its steps, and whether it meets the $10 at the sale's limit.
    function _saleOf(uint64 hype8) internal pure returns (bool, uint64 st, bool meets) {
        if (hype8 <= RESERVE) return (false, 0, false);
        st = (hype8 - RESERVE) / 1e6;
        if (st > MAX_ORDER_SZ) st = MAX_ORDER_SZ;
        uint64 limit = HyperCore.boundedPx(uint256(SPOT_PX) * 100, BAND, false, 6);
        meets = uint256(st) * limit / 100 >= 10e8;
        return (true, st, meets);
    }

    /// The order the unwind should send for `m`: whether any, whether a sale, and its steps.
    function _expected(Sim memory m) internal pure returns (bool any, bool sell, uint64 n) {
        (, uint64 st, bool meets) = _saleOf(m.hype8);
        uint256 avail = m.hype8 > RESERVE ? m.hype8 - RESERVE : 0;
        if (m.short_ != 0 && (!meets || avail < uint256(m.short_) * 1e6)) {
            return (true, false, m.short_ < MAX_ORDER_SZ ? m.short_ : MAX_ORDER_SZ);
        }
        if (meets) return (true, true, st);
        return (false, false, 0);
    }

    function _bandOfNextStep() internal returns (uint16 band) {
        vm.recordLogs();
        _step();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == HyperliquidPortfolioMarginLegUnwind.UnwindOrder.selector) {
                (,,,, band) = abi.decode(logs[i].data, (uint32, bool, uint64, uint64, uint16));
                return band;
            }
        }
        revert("no order");
    }

    /// Whether the logs recorded since `vm.recordLogs` hold `topic` (they are read, and so cleared).
    function _logged(bytes32 topic) internal returns (bool) {
        return _has(vm.getRecordedLogs(), topic);
    }

    function _has(Vm.Log[] memory logs, bytes32 topic) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) return true;
        }
        return false;
    }

    function _refuseAll(bool r) internal {
        for (uint160 a = 0x800; a <= 0x812; ++a) {
            portfolioMargin.setRefused(address(a), r);
        }
    }

    /// `portfolioMarginSeen`, the mode word's first byte.
    function _portfolioMarginSeen() internal view returns (bool) {
        return uint256(vm.load(address(legP), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 4))) & 0xff == 1;
    }

    /// `exited`, the namespace's tenth word's first byte.
    function _exited() internal view returns (bool) {
        return uint256(vm.load(address(legP), bytes32(uint256(HyperliquidPortfolioMarginStore.SLOT) + 10))) & 0xff == 1;
    }

    function _slice(bytes memory d, uint256 from, uint256 n) internal pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out[i] = d[from + i];
        }
    }

    function _assertSendHome(uint256 i, uint64 amount) internal view {
        (address to,, uint32 s, uint32 d, uint64 t, uint64 a) = MockCoreWriter(CORE_WRITER).sendAssetAt(i);
        assertEq(to, USDC_SYSTEM);
        assertEq(s, SPOT_DEX);
        assertEq(d, SPOT_DEX);
        assertEq(t, USDC);
        assertEq(a, amount);
    }

    /// Every account `data` touches made cold again.
    function _coolAll(bytes memory data) internal {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        (bool went,) = address(legP).call(data);
        went;
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account != address(vm) && acc[i].account != address(this)) {
                VmCoolU(address(vm)).cool(acc[i].account);
            }
        }
    }

    /// `from`'s call `data` as one transaction from cold, on HyperEVM's real CoreWriter. Its gas with the
    /// intrinsic cost; `ok` whether it must succeed. The test's writer is put back after.
    function _coldGas(address from, bytes memory data, bool ok) internal returns (uint256) {
        _coolAll(data);
        bytes memory mock = CORE_WRITER.code;
        _realCoreWriter();
        vm.recordLogs();
        vm.prank(from);
        (bool went,) = address(legP).call{gas: 5_000_000}(data);
        assertEq(went, ok);
        uint256 used = vm.lastCallGas().gasTotalUsed + _intrinsic(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        rawActions = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == CORE_WRITER) ++rawActions;
        }
        vm.etch(CORE_WRITER, mock);
        emit log_named_uint("gas", used);
        return used;
    }
}
