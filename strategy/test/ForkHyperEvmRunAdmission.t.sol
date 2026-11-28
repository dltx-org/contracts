// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {Domains} from "./Helpers.sol";
import {ForkWorld} from "./fixtures/ForkWorld.sol";
import {MemberState} from "../src/MemberState.sol";
import {LegOwner} from "../src/LegOwner.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {StrategyConfig} from "../src/Types.sol";
import {RegistryReads} from "../src/lib/RegistryReads.sol";

interface IRunAdmissible {
    function runAdmissible() external view returns (bool);
}

/*
 * A remote leg's run admission on a HyperEVM fork: the owner's signed Run relayed with too little gas
 * for the leg's admission read reverts (`LowGas`) and uses nothing, so a second relay of the same message
 * with enough gas records the run.
 * And the admission read's own gas, with HyperCore's reads etched over the node's answers (`ForkWorld`),
 * against the `RUN_READ_GAS` it is given. Skipped when HyperEVM's node does not answer.
 */
/// forge-config: default.evm_version = "cancun"
contract ForkHyperEvmRunAdmissionTest is ForkWorld {
    /// `MemberState.RUN_READ_GAS`: what the leg gives its own admission read.
    uint256 internal constant RUN_READ_GAS = 150_000;

    bool internal live;
    StrategyConfig internal config;
    address internal hub;
    address internal hc;

    function setUp() public {
        live = _open(Domains.HYPEREVM);
        if (!live) return;
        config = _config(1);
        (hub,, hc) = _membersOf(config);
        _createRemote(config);
        _runFromHub(hub, hc, 1);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    /// The owner's signed Run 2, relayed first with too little gas for the leg's admission read, then
    /// with enough. The starved relay reverts with the leg's `LowGas`, nothing recorded; the same signed
    /// message relayed again records run 2.
    function test_hyperevm_aStarvedRunRelayRevertsAndRelaysAgain() public onFork {
        OwnerMessages.Run memory r;
        r.members = new OwnerMessages.RunMember[](1);
        r.members[0] = OwnerMessages.RunMember(block.chainid, hc, 0);
        r.runEpoch = 2;
        r.group = GROUP;
        r.deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 q, bytes32 s) = vm.sign(KEY_A, OwnerSig.digest(OwnerMessages.hash(r)));
        bytes memory call_ = abi.encodeCall(LegOwner.recordRun, (r, bytes32(0), abi.encodePacked(q, s, v)));

        // the least gas at which the leg's own check refuses the relay
        bool starved;
        for (uint256 g = 30_000; g < 400_000; g += 2_000) {
            (bool ok, bytes memory out) = hc.call{gas: g}(call_);
            assertFalse(ok, "the run needs more gas than this search gives");
            if (out.length == 4 && bytes4(out) == RegistryReads.LowGas.selector) {
                starved = true;
                console2.log("a relay with this gas reverts LowGas:", g);
                break;
            }
        }
        assertTrue(starved, "a starved relay reverts with the leg's LowGas");
        (uint64 epoch,,) = _control(hc);
        assertEq(epoch, 1, "nothing recorded");

        vm.prank(STRANGER);
        (bool done,) = hc.call(call_);
        assertTrue(done, "the same message, relayed again");
        (epoch,,) = _control(hc);
        assertEq(epoch, 2, "run 2 recorded");
    }

    /// The admission read as the leg makes it, cold, first in the call: on a flat account, and with a
    /// short open (the read then answers no). Both far under `RUN_READ_GAS`.
    function test_hyperevm_theAdmissionReadFitsItsGas() public onFork {
        vm.prank(hc);
        uint256 g = gasleft();
        bool flat = IRunAdmissible(hc).runAdmissible();
        uint256 usedFlat = g - gasleft();
        assertTrue(flat, "a flat account is admissible");
        core.setPosition(hc, uint16(ETH_PERP), -10_000);
        core.setMargin(0, hc, 1_000e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        vm.prank(hc);
        g = gasleft();
        bool open = IRunAdmissible(hc).runAdmissible();
        uint256 usedOpen = g - gasleft();
        assertFalse(open, "a short open is not");
        console2.log("runAdmissible gas, flat (cold):", usedFlat);
        console2.log("runAdmissible gas, short open (warm leg):", usedOpen);
        assertLt(usedFlat, RUN_READ_GAS / 2);
        assertLt(usedOpen, RUN_READ_GAS / 2);
    }
}
