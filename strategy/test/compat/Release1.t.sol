// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {Release1World} from "./Release1World.sol";
import {ReorderedMember, ReportOffsetHub} from "./Mutants.sol";
import {IDrillMember} from "../fixtures/DrillWorld.sol";
import {LegReport} from "../../src/lib/StrategyMessages.sol";

/*
 * The compatibility floor: a strategy made on release 1 (replayed from `releases/1/`) upgrades to the
 * current build, listed as release 2, by one signed upgrade relayed to each member, whichever applies
 * first: the hub first, the legs first, or interleaved with messages between. Across every mix of releases a
 * report, a stop, a run and a Circle mint mean what they meant, the books and the run are intact after
 * each apply, and the strategy then runs, stops, unwinds and pays its owner. Release 1's layout of every
 * namespace is a prefix of today's.
 *
 * Each drill is shown able to fail: listed with a mutated release 2 (one that reads a message field at
 * another offset, or a layout with two fields swapped), it breaks on one of its own checks.
 */
contract Release1Test is Release1World {
    // ── the orders ───────────────────────────────────────────────────────────────────────────────────

    /// The hub applies first, then the long, then the short; every report lands between.
    function test_upgrade_hub_first() public {
        runHubFirst();
    }

    /// The remote legs apply first, then the hub.
    function test_upgrade_legs_first() public {
        runLegsFirst();
    }

    /// The hub, the long, a message each way between the release-2 hub and the release-1 short (a mint
    /// to it, its report back), then the short.
    function test_upgrade_interleaved() public {
        runInterleaved();
    }

    /// Messages in flight across releases: a release-1 leg's REPORT and a release-1 hub's burn, both
    /// sent before the upgrade, read by the release-2 hub and minted at the release-2 long; the release-2
    /// hub's burn minted at the release-1 short; the release-2 hub's STOP and the owner's next run taken by the
    /// release-1 short (and the release-2 long), the unwind between them paying the owner; then the short
    /// applies, and run 2 goes on, stops and pays out.
    function test_messages_in_flight_across_releases() public {
        runInFlight();
    }

    function runHubFirst() public {
        _upgradeInOrder([uint256(0), 1, 2]);
    }

    function runLegsFirst() public {
        _upgradeInOrder([uint256(1), 2, 0]);
    }

    function runInterleaved() public {
        _makeOnRelease1();
        _signRelease2();
        Books memory b = _books();
        _apply(0);
        _landAndCheck(b);
        _apply(1);
        _landAndCheck(b);
        _send(1, 500e6); // the release-2 hub's burn, minted at the release-1 short
        _relay();
        _land(); // the release-1 short's report, read by the release-2 hub
        _assertQuiet();
        assertEq(_counters(short, 0)[1], 4_500e6, "compat: the release-1 short counts the mint");
        b = _books();
        _apply(2);
        _landAndCheck(b);
        _finish();
    }

    function runInFlight() public {
        _makeOnRelease1();
        _signRelease2();

        // sent on release 1: the long's report, the hub's burn to the long
        uint64 seq = hub.reportOf(0).seq;
        on(Domains.ARBITRUM);
        vm.prank(GROUP_KEY(G));
        IDrillMember(long).report();
        _send(0, 1_000e6);
        _apply(1);
        _apply(0);
        _relay();
        (,, LegReport memory r) = abi.decode(hub.reportOf(0).body, (bytes32, uint256, LegReport));
        assertEq(hub.reportOf(0).seq, seq + 1, "compat: the release-1 report stored by the release-2 hub");
        assertEq(r.receivedFrom[0], 4_000e6, "compat: the release-1 report's receipts, as sent");
        assertEq(r.sentTo[0], 0, "compat: the release-1 report's sends, as sent");
        assertEq(r.status.runEpoch, 1, "compat: the release-1 report's run, as sent");
        assertEq(_counters(long, 0)[1], 5_000e6, "compat: the release-2 long counts the release-1 burn");
        on(Domains.ARBITRUM);
        assertEq(_usdcArb().balanceOf(long), 5_000e6, "compat: the release-1 burn minted at the long");

        // sent on release 2, taken on release 1: a burn to the short
        _send(1, 500e6);
        _relay();
        assertEq(_counters(short, 0)[1], 4_500e6, "compat: the release-1 short counts the release-2 burn");
        _land();
        _assertQuiet();

        // the release-2 hub's STOP at both legs, the unwind across releases, the owner paid
        _stopAndSettle(FUNDED);
        // the owner's next run, taken by the release-1 short and the release-2 long
        _rerun(2_000e6, 4);
        _assertRun(2, 4);
        _land();
        _assertQuiet();

        // the short applies last: run 2 intact; then it runs, stops and pays out
        Books memory b = _books();
        _apply(2);
        _landAndCheck(b);
        _assertRelease(R2);
        _send(0, 500e6);
        _send(1, 500e6);
        _relay();
        _land();
        _assertQuiet();
        _stopAndSettle(2_000e6);
    }

    /// Release 1 made and run, release 2 signed, applied in `order`, every report landing and the books
    /// checked after each apply; then the strategy on release 2 runs, stops and pays out.
    function _upgradeInOrder(uint256[3] memory order) internal {
        _makeOnRelease1();
        _signRelease2();
        Books memory b = _books();
        for (uint256 i; i < 3; ++i) {
            _apply(order[i]);
            _landAndCheck(b);
        }
        _finish();
    }

    function _landAndCheck(Books memory b) internal {
        _land();
        _assertQuiet();
        _assertBooks(b);
    }

    /// Every member on release 2: the run's key sends more to the long, every report lands, and the owner's
    /// stop unwinds and settles, every dollar back in the owner's wallet.
    function _finish() internal {
        _assertRelease(R2);
        _assertRun(1, G);
        _send(0, 1_000e6);
        _relay();
        _land();
        _assertQuiet();
        _stopAndSettle(FUNDED);
    }

    // ── the layout ───────────────────────────────────────────────────────────────────────────────────

    /// Release 1's layout (`releases/1/layout.json`) against today's (`layout/Strategy.json`, which the
    /// layout check holds equal to the build): every namespace still there, of its type, its release-1
    /// fields its first fields, in order, each at its slot and offset, of its type, recursively.
    function test_release_one_layout_is_a_prefix() public view {
        checkPrefix(_read("/releases/1/layout.json"), _read("/layout/Strategy.json"));
    }

    function checkPrefix(string memory r1, string memory now_) public view {
        uint256 n;
        for (; vm.keyExistsJson(r1, _at("$", n)); ++n) {
            string memory p = _at("$", n);
            assertTrue(vm.keyExistsJson(now_, p), "compat: a release-1 namespace is gone");
            _same(r1, now_, string.concat(p, ".label"));
            _node(r1, now_, p, true);
        }
        assertGt(n, 0, "compat: release 1's layout has namespaces");
    }

    /// The node at `p`: its type and encoding; a field's label, slot and offset; a leaf's size (a struct
    /// may grow at its end); then its fields as a prefix, its key, value and base.
    function _node(string memory r1, string memory now_, string memory p, bool top) internal view {
        _same(r1, now_, string.concat(p, ".type"));
        _same(r1, now_, string.concat(p, ".encoding"));
        if (!top && vm.keyExistsJson(r1, string.concat(p, ".label"))) {
            _same(r1, now_, string.concat(p, ".label"));
            _same(r1, now_, string.concat(p, ".slot"));
            _same(r1, now_, string.concat(p, ".offset"));
        }
        string memory fields = string.concat(p, ".members");
        if (!vm.keyExistsJson(r1, fields)) {
            _same(r1, now_, string.concat(p, ".bytes"));
        } else {
            for (uint256 j; vm.keyExistsJson(r1, _at(fields, j)); ++j) {
                assertTrue(vm.keyExistsJson(now_, _at(fields, j)), "compat: a release-1 field is gone");
                _node(r1, now_, _at(fields, j), false);
            }
        }
        string[3] memory inner = [".key", ".value", ".base"];
        for (uint256 i; i < 3; ++i) {
            string memory q = string.concat(p, inner[i]);
            if (vm.keyExistsJson(r1, q)) _node(r1, now_, q, false);
        }
    }

    function _same(string memory r1, string memory now_, string memory key) internal view {
        assertTrue(vm.keyExistsJson(now_, key), string.concat("compat: the layout lost ", key));
        assertEq(vm.parseJson(r1, key), vm.parseJson(now_, key), string.concat("compat: the layout changed ", key));
    }

    function _at(string memory p, uint256 i) internal pure returns (string memory) {
        return string.concat(p, "[", vm.toString(i), "]");
    }

    function _read(string memory path) internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), path));
    }

    // ── each drill can fail ──────────────────────────────────────────────────────────────────────────

    /// `call` (one of the drills, on this contract) must fail on a check of its own starting `expected`.
    function _breaks(bytes memory call, string memory expected) internal {
        (bool ok, bytes memory why) = address(this).call(call);
        assertFalse(ok, "the mutation survived the drill");
        // a failed check reverts as the cheatcodes do, `CheatcodeError(string)`, its message the check's
        bytes4 sel = bytes4(why);
        assertTrue(
            sel == bytes4(keccak256("CheatcodeError(string)")) || sel == bytes4(keccak256("Error(string)")),
            "the drill broke on no check of its own"
        );
        bytes memory body = new bytes(why.length - 4);
        for (uint256 i; i < body.length; ++i) {
            body[i] = why[i + 4];
        }
        string memory message = abi.decode(body, (string));
        bytes memory want = bytes(expected);
        bytes memory got = bytes(message);
        bool prefix = got.length >= want.length;
        for (uint256 i; prefix && i < want.length; ++i) {
            prefix = got[i] == want[i];
        }
        assertTrue(prefix, message);
        emit log_named_string("the drill broke on", message);
    }

    /// A release-2 hub reading a report's sends at its receipts' offset: the hub-first drill breaks.
    function test_mutation_hub_reads_report_at_another_offset() public {
        r2Hub = address(new ReportOffsetHub(address(hubImpl)));
        _breaks(abi.encodeCall(this.runHubFirst, ()), "compat: the hub's report of the leg's sends");
    }

    /// A release-2 hub whose layout swaps two counters: the legs-first drill breaks.
    function test_mutation_hub_layout_reordered() public {
        r2Hub = address(new ReorderedMember(address(hubImpl)));
        _breaks(abi.encodeCall(this.runLegsFirst, ()), "compat: the hub's sends reached the leg");
    }

    /// A release-2 short whose layout swaps two counters: the interleaved drill breaks.
    function test_mutation_leg_layout_reordered() public {
        on(Domains.HYPEREVM);
        r2Short = address(new ReorderedMember(address(hcImpl)));
        on(Domains.ETHEREUM);
        _breaks(abi.encodeCall(this.runInterleaved, ()), "compat: the hub's sends reached the leg");
    }

    /// Today's layout with a release-1 field renamed, or moved to another slot: the prefix check breaks.
    function test_mutation_layout_changed() public {
        string memory r1 = _read("/releases/1/layout.json");
        string memory now_ = _read("/layout/Strategy.json");
        string memory renamed = vm.replace(now_, '"label": "registry"', '"label": "registrar"');
        _breaks(abi.encodeCall(this.checkPrefix, (r1, renamed)), "compat: the layout changed $[0].members[1].label");
        string memory moved =
            vm.replace(now_, '"label": "registry",\n        "slot": "1"', '"label": "registry",\n        "slot": "2"');
        _breaks(abi.encodeCall(this.checkPrefix, (r1, moved)), "compat: the layout changed $[0].members[1].slot");
    }
}
