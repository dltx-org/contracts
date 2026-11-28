// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ControlStore, MemberStore, TransferStore} from "../src/MemberState.sol";
import {HubFeeStore, HubReportStore, HubKindStore, HubUnwindStore} from "../src/HubState.sol";
import {AaveStore} from "../src/AaveV3LegState.sol";
import {HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {KernelStore} from "../src/kernel/KernelStore.sol";
import {OwnerStore} from "../src/OwnerStore.sol";

/*
 * Every storage namespace sits at its ERC-7201 slot: keccak256(abi.encode(uint256(keccak256(id)) - 1))
 * with its last byte cleared. A namespace is never moved or reused by a later version.
 */
contract StorageTest is Test {
    function _erc7201(string memory id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function test_namespacesAreTheirErc7201Slots() public pure {
        assertEq(MemberStore.SLOT, _erc7201("dltx.strategy.member"), "member");
        assertEq(ControlStore.SLOT, _erc7201("dltx.strategy.control"), "control");
        assertEq(TransferStore.SLOT, _erc7201("dltx.strategy.transfers"), "money");
        assertEq(HubFeeStore.SLOT, _erc7201("dltx.strategy.hub.fee"), "hub fee");
        assertEq(HubReportStore.SLOT, _erc7201("dltx.strategy.hub.reports"), "hub reports");
        assertEq(HubUnwindStore.SLOT, _erc7201("dltx.strategy.hub.unwind"), "hub unwind");
        assertEq(HubKindStore.SLOT, _erc7201("dltx.strategy.hub.kind"), "hub kind");
        assertEq(AaveStore.SLOT, _erc7201("dltx.strategy.aave"), "aave");
        assertEq(HyperliquidStore.SLOT, _erc7201("dltx.strategy.hyperliquid"), "hypercore");
        assertEq(KernelStore.SLOT, _erc7201("dltx.kernel"), "kernel");
        assertEq(OwnerStore.SLOT, _erc7201("dltx.strategy.owner"), "owner");
    }

    /// The Hyperliquid leg's namespace in its order: the perp, the short's id, the size decimals packed
    /// with the owner's bounds, the referral's opt-in and whether it ever ordered; what is in flight, two
    /// words; the budget's level and time and the builder fee; the profile; the unwind's purchases and last
    /// read; the pacing; the unwind the purchases count in, packed with its clocks, the purchases' step,
    /// its end and the last send's HyperCore block; the pinned tokens' offers; the referral's attempts; the
    /// builder fee's raise waiting.
    function test_theHyperCoreNamespaceKeepsItsFieldOrder() public {
        HyperliquidStore.HyperliquidLayout storage h = HyperliquidStore.get();
        bytes32 slot;
        assembly ("memory-safe") {
            slot := h.slot
        }
        assertEq(slot, HyperliquidStore.SLOT);
        uint256 s = uint256(HyperliquidStore.SLOT);
        h.perp = 1;
        h.asset = bytes32(uint256(2));
        h.szDecimals = 3;
        h.orderBoundBp = 4;
        h.fastFeeCapBp = 5;
        h.feeBudgetBp = 6;
        h.side = 7;
        h.maxLeverageX100 = 8;
        h.growBoundBp = 9;
        h.reduceBoundBp = 10;
        h.referral = true;
        h.ordered = true;
        h.inFlight = HyperliquidStore.InFlight(36, 37, 38, 39, 40, 41, 42);
        h.growLeft = 12;
        h.growAt = 13;
        h.profile = bytes32(uint256(15));
        h.purchases = 16;
        h.toEvmRead = 17;
        h.lastSent[bytes32(uint256(18))] = 19;
        h.purchasesFor = 20;
        h.closeFrom = 21;
        h.spotFrom = 22;
        h.purchasesStep = 23;
        h.ended = true;
        h.moveL1 = 24;
        h.offers[0] = HyperliquidStore.Offer(25, 26, 27, 28);
        h.offers[3] = HyperliquidStore.Offer(29, 30, 31, 32);
        h.referralAttempts.push(
            HyperliquidStore.ReferralAttempt(address(33), 34, 35, bytes32(uint256(43)), bytes32(uint256(44)))
        );
        assertEq(uint256(vm.load(address(this), bytes32(s))), 1, "perp");
        assertEq(uint256(vm.load(address(this), bytes32(s + 1))), 2, "asset");
        assertEq(
            uint256(vm.load(address(this), bytes32(s + 2))),
            3 | (4 << 8) | (5 << 24) | (6 << 40) | (7 << 56) | (8 << 64) | (9 << 80) | (10 << 96) | (1 << 112)
                | (1 << 120),
            "bounds, the referral's opt-in, ordered"
        );
        assertEq(
            uint256(vm.load(address(this), bytes32(s + 3))),
            36 | (37 << 64) | (38 << 128) | (39 << 192),
            "in flight: steps, px, debit, at"
        );
        assertEq(uint256(vm.load(address(this), bytes32(s + 4))), 40 | (41 << 64) | (42 << 128), "in flight: the cuts");
        assertEq(uint256(vm.load(address(this), bytes32(s + 5))), 12 | (13 << 64), "the budget");
        assertEq(uint256(vm.load(address(this), bytes32(s + 6))), 15, "profile");
        assertEq(uint256(vm.load(address(this), bytes32(s + 7))), 16 | (17 << 8), "purchases, last read");
        assertEq(uint256(vm.load(address(this), keccak256(abi.encode(uint256(18), s + 8)))), 19, "lastSent");
        assertEq(
            uint256(vm.load(address(this), bytes32(s + 9))),
            20 | (21 << 64) | (22 << 104) | (23 << 144) | (1 << 176) | (24 << 184),
            "purchasesFor, the clocks, the purchases' step, ended, the send's HyperCore block"
        );
        assertEq(uint256(vm.load(address(this), bytes32(s + 10))), 25 | (26 << 40) | (27 << 80) | (28 << 144), "offers[0]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 11))), 0, "offers[1]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 13))), 29 | (30 << 40) | (31 << 80) | (32 << 144), "offers[3]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 14))), 1, "referralAttempts' length");
        bytes32 a0 = keccak256(abi.encode(s + 14));
        assertEq(uint256(vm.load(address(this), a0)), 33 | (34 << 160), "attempt 0: agent, nonce");
        assertEq(uint256(vm.load(address(this), bytes32(uint256(a0) + 1))), 35, "attempt 0: expiry");
        assertEq(uint256(vm.load(address(this), bytes32(uint256(a0) + 2))), 43, "attempt 0: s");
        assertEq(uint256(vm.load(address(this), bytes32(uint256(a0) + 3))), 44, "attempt 0: code");
        assertEq(uint256(vm.load(address(this), bytes32(s + 15))), 0, "nothing after");
    }

    /// The AAVE leg's namespace in its order: the owner's bounds and the loss day packed, the two loss
    /// buckets, the swap under way (its pool and direction packed, its most), the profile, the asset and
    /// its packed facts with the pool set's size, the aToken, the rate feed, the pegged source's two
    /// feeds, the holding, the pause, the debt
    /// route, its cap and the attempts' unwind packed, the four attempts, the four pools of the set (each
    /// with its fee tier).
    function test_theAaveNamespaceKeepsItsFieldOrder() public {
        AaveStore.AaveLayout storage a = AaveStore.get();
        bytes32 slot;
        assembly ("memory-safe") {
            slot := a.slot
        }
        assertEq(slot, AaveStore.SLOT);
        uint256 s = uint256(AaveStore.SLOT);
        a.healthFloor = 1;
        a.oracleBoundBp = 2;
        a.dailyLossBp = 3;
        a.fastFeeCapBp = 4;
        a.lossDay = 5;
        a.lossToday = 6;
        a.lossYesterday = 7;
        a.swapActive = address(8);
        a.swapZeroForOne = true;
        a.swapMax = 9;
        a.profile = bytes32(uint256(10));
        a.asset = address(11);
        a.decimals = 12;
        a.isToken0 = true;
        a.minBoundBp = 13;
        a.rateMaxAge = 14;
        a.poolCount = 4;
        a.aAsset = address(15);
        a.rateFeed = address(16);
        a.assetToPeg = address(17);
        a.pegToBase = address(18);
        a.holdingAsset = bytes32(uint256(19));
        a.paused = true;
        a.debtRoute = 1;
        a.debtCapBp = 19;
        a.attemptsFor = 18;
        for (uint256 i; i < 4; ++i) {
            a.pools[i] = AaveStore.SwapPool(address(uint160(20 + i)), uint24(100 + i));
        }
        assertEq(uint256(vm.load(address(this), bytes32(s))), 1 | (2 << 64) | (3 << 80) | (4 << 96) | (5 << 112), "bounds");
        assertEq(uint256(vm.load(address(this), bytes32(s + 1))), 6 | (7 << 96), "losses");
        assertEq(uint256(vm.load(address(this), bytes32(s + 2))), 8 | (1 << 160), "the swap's pool and direction");
        assertEq(uint256(vm.load(address(this), bytes32(s + 3))), 9, "the swap's most");
        assertEq(uint256(vm.load(address(this), bytes32(s + 4))), 10, "profile");
        assertEq(
            uint256(vm.load(address(this), bytes32(s + 5))),
            11 | (12 << 160) | (1 << 168) | (13 << 176) | (14 << 192) | (4 << 224),
            "asset"
        );
        // aAsset, rateFeed, assetToPeg, pegToBase, holdingAsset
        for (uint256 i = 6; i < 11; ++i) {
            assertEq(uint256(vm.load(address(this), bytes32(s + i))), i + 9);
        }
        assertEq(
            uint256(vm.load(address(this), bytes32(s + 11))),
            1 | (1 << 8) | (19 << 16) | (18 << 32),
            "paused, debtRoute, debtCapBp, attemptsFor"
        );
        for (uint256 i; i < 4; ++i) {
            assertEq(uint256(vm.load(address(this), bytes32(s + 16 + i))), (20 + i) | ((100 + i) << 160), "a pool");
        }
        assertEq(uint256(vm.load(address(this), bytes32(s + 20))), 0, "nothing after");
    }

    function test_theHubsLayoutsPointAtTheirSlots() public pure {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        HubReportStore.HubReportLayout storage r = HubReportStore.get();
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        HubKindStore.HubKindLayout storage q = HubKindStore.get();
        bytes32 fs;
        bytes32 rs;
        bytes32 us;
        bytes32 qs;
        assembly ("memory-safe") {
            fs := f.slot
            rs := r.slot
            us := u.slot
            qs := q.slot
        }
        assertEq(fs, HubFeeStore.SLOT);
        assertEq(rs, HubReportStore.SLOT);
        assertEq(us, HubUnwindStore.SLOT);
        assertEq(qs, HubKindStore.SLOT);
    }

    /// The control namespace's last field: the hub's stops not yet told, after the lock.
    function test_theControlNamespaceEndsWithTheStopTells() public {
        ControlStore.ControlLayout storage c = ControlStore.get();
        c.lock = 7;
        c.stopTellPending = 6;
        uint256 s = uint256(ControlStore.SLOT);
        assertEq(uint256(vm.load(address(this), bytes32(s + 2))), 7, "lock");
        assertEq(uint256(vm.load(address(this), bytes32(s + 3))), 6, "stopTellPending");
    }

    /// The hub's fee namespace in its order: the bounds and rates and the fee's clock packed, the mark,
    /// the fees set aside, the performance raise waiting packed with its time, the profile, its
    /// price pins, the snapshot's time and the snapshots.
    function test_theHubFeeNamespaceKeepsItsFieldOrder() public {
        HubFeeStore.HubFeeLayout storage f = HubFeeStore.get();
        uint256 s = uint256(HubFeeStore.SLOT);
        f.fastFeeCapBp = 1;
        f.feeBudgetBp = 2;
        f.feeRateBp = 3;
        f.lastFeeAt = 5;
        f.mark = -6;
        f.feeOwed = 7;
        f.pendingFeeRateBp = 12;
        f.pendingFeeRateAt = 15;
        f.profile = bytes32(uint256(16));
        f.priceSources.push();
        f.snapshotAt = 17;
        f.snapshots[2] = hex"1234";
        assertEq(uint256(vm.load(address(this), bytes32(s))), 1 | (2 << 16) | (3 << 32) | (5 << 48), "packed");
        assertEq(int256(uint256(vm.load(address(this), bytes32(s + 1)))), -6, "mark");
        assertEq(uint256(vm.load(address(this), bytes32(s + 2))), 7, "feeOwed");
        assertEq(uint256(vm.load(address(this), bytes32(s + 3))), 12 | (15 << 16), "the raise waiting and its time");
        assertEq(uint256(vm.load(address(this), bytes32(s + 4))), 16, "profile");
        assertEq(uint256(vm.load(address(this), bytes32(s + 5))), 1, "priceSources");
        assertEq(uint256(vm.load(address(this), bytes32(s + 6))), 17, "snapshotAt");
        assertEq(vm.load(address(this), keccak256(abi.encode(uint256(2), s + 7))), bytes32(hex"1234") | bytes32(uint256(4)), "snapshots");
    }

    /// The money namespace's last fields: the three counters, the fee buckets, the report's sequence
    /// with the counts of operations and of moves, the hub's booked balance, then a leg's local exit.
    function test_theMoneyNamespaceEndsWithTheLocalExit() public {
        TransferStore.TransferLayout storage y = TransferStore.get();
        y.feesFrom[3] = 1;
        y.feeDay = 2;
        y.lastMoveBlock = 3;
        y.booked = 4;
        y.localExited = true;
        uint256 s = uint256(TransferStore.SLOT);
        assertEq(uint256(vm.load(address(this), bytes32(s + 11))), 1, "feesFrom[3]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 12))), 2, "feeDay");
        assertEq(uint256(vm.load(address(this), bytes32(s + 13))) >> 128, 3, "lastMoveBlock");
        assertEq(uint256(vm.load(address(this), bytes32(s + 14))), 4, "booked");
        assertEq(uint256(vm.load(address(this), bytes32(s + 15))), 1, "localExited");
    }

    /// The reports namespace: one stored report per link, its three times packed, then its body; then
    /// each link's stream reset by the owner.
    function test_theHubReportNamespaceKeepsItsFieldOrder() public {
        HubReportStore.StoredReport storage r = HubReportStore.get().reports[1];
        r.seq = 3;
        r.observedAt = 4;
        r.receivedAt = 5;
        r.body = hex"ab";
        bytes32 slot = keccak256(abi.encode(uint256(1), uint256(HubReportStore.SLOT)));
        assertEq(uint256(vm.load(address(this), slot)), 3 | (4 << 64) | (5 << 128), "times");
        assertEq(vm.load(address(this), bytes32(uint256(slot) + 1)), bytes32(hex"ab") | bytes32(uint256(2)), "body");
        HubReportStore.get().streamResetAt[1] = 6;
        bytes32 reset = keccak256(abi.encode(uint256(1), uint256(HubReportStore.SLOT) + 1));
        assertEq(uint256(vm.load(address(this), reset)), 6, "streamResetAt");
    }

    /// The unwind namespace in its order: the unwind's fee counters, then the legs' debt readings.
    function test_theHubUnwindNamespaceKeepsItsFieldOrder() public {
        HubUnwindStore.HubUnwindLayout storage u = HubUnwindStore.get();
        uint256 s = uint256(HubUnwindStore.SLOT);
        u.exitPaid = 1;
        u.exitFeePaid = 2;
        u.exitFeeForgiven = 3;
        for (uint256 i; i < 3; ++i) {
            assertEq(uint256(vm.load(address(this), bytes32(s + i))), i + 1);
        }
        assertEq(uint256(vm.load(address(this), bytes32(s + 3))), 0, "the debt readings' mapping after");
    }

    /// Each namespace's `get()` points at its slot.
    function test_layoutsPointAtTheirSlots() public pure {
        MemberStore.MemberLayout storage m = MemberStore.get();
        ControlStore.ControlLayout storage c = ControlStore.get();
        TransferStore.TransferLayout storage y = TransferStore.get();
        bytes32 ms;
        bytes32 cs;
        bytes32 ys;
        assembly ("memory-safe") {
            ms := m.slot
            cs := c.slot
            ys := y.slot
        }
        assertEq(ms, MemberStore.SLOT);
        assertEq(cs, ControlStore.SLOT);
        assertEq(ys, TransferStore.SLOT);
    }

    /// The member namespace in its order: the link count and the two link bitmaps packed, the four links,
    /// their four domains packed, their four chain ids packed.
    function test_theMemberNamespaceKeepsItsFieldOrder() public {
        MemberStore.MemberLayout storage m = MemberStore.get();
        m.linkCount = 3;
        m.localLinks = 4;
        m.readyLinks = 5;
        m.links[0] = address(0xA0);
        m.links[3] = address(0xA3);
        m.linkDomains[0] = 7;
        m.linkDomains[3] = 19;
        uint256 s = uint256(MemberStore.SLOT);
        assertEq(uint256(vm.load(address(this), bytes32(s))), 3 | (4 << 8) | (5 << 16), "counts");
        assertEq(uint256(vm.load(address(this), bytes32(s + 1))), 0xA0, "links[0]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 4))), 0xA3, "links[3]");
        assertEq(uint256(vm.load(address(this), bytes32(s + 5))), 7 | (uint256(19) << 96), "linkDomains");
        m.linkChains[0] = 2;
        m.linkChains[3] = 42_161;
        assertEq(uint256(vm.load(address(this), bytes32(s + 6))), 2 | (uint256(42_161) << 192), "linkChains");
        assertEq(uint256(vm.load(address(this), bytes32(s + 7))), 0, "nothing after");
    }

    /// The control namespace's head: the run, its 64-bit group, the three flags, the unwind's start, who
    /// stopped, the tell pending; the count of stops in the next word.
    function test_theControlNamespaceKeepsItsHead() public {
        ControlStore.ControlLayout storage c = ControlStore.get();
        c.runEpoch = 1;
        c.group = type(uint64).max;
        c.revoked = true;
        c.unwindStartedAt = 2;
        c.stopCount = 3;
        uint256 s = uint256(ControlStore.SLOT);
        uint256 w = 1 | (uint256(type(uint64).max) << 64) | (uint256(1) << 136) | (uint256(2) << 152);
        assertEq(uint256(vm.load(address(this), bytes32(s))), w, "head");
        assertEq(uint256(vm.load(address(this), bytes32(s + 1))), 3, "stopCount");
    }
}
