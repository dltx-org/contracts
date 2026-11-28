// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test, console} from "forge-std/Test.sol";
import {Builder} from "../src/builder/Builder.sol";
import {KernelMessages} from "../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {AaveLegParams, HubParams, HyperliquidLegParams, StrategyConfig} from "../src/Types.sol";

/*
 * The owner's signed messages and the builder's derivations at fixed inputs: every digest the owner
 * signs (the kernel's envelopes, each member message, a `Run` and the creation's `Create` carrying it),
 * one configuration's hash and its members' addresses. The inputs and the expected outputs are read from the vectors file, so any
 * other implementation of these encodings is held to the same values; each output is logged, and the
 * file's outputs are copied from this log.
 */
contract OwnerVectorsTest is Test {
    string internal json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/owner-vectors.json"));
    }

    function test_vectors_match_fixture() public {
        _check("upgrade", OwnerSig.digest(KernelMessages.hash(_upgrade())));
        _check("stop", OwnerSig.digest(KernelMessages.hash(_stop())));
        _check("transfer", OwnerSig.digest(KernelMessages.hash(_transfer())));
        _check("allow", OwnerSig.digest(OwnerMessages.hash(_allow())));
        _check("run", OwnerSig.digest(OwnerMessages.hash(_run())));
        _check("set_setting", OwnerSig.digest(OwnerMessages.hash(_setSetting())));
        _check("request_withdraw", OwnerSig.digest(OwnerMessages.hash(_requestWithdraw())));

        Builder b = _builder();
        StrategyConfig memory c = _config(address(b));
        bytes32 h = keccak256(abi.encode(c));
        assertEq(b.configHashOf(c), h, "configHashOf");
        console.log("configHash");
        console.logBytes32(h);
        assertEq(h, vm.parseJsonBytes32(json, ".configHash"), "configHash");
        _check("create_run", OwnerSig.digest(OwnerMessages.hashCreate(h, _run())));

        address owner = vm.parseJsonAddress(json, ".inputs.owner");
        address[] memory members = vm.parseJsonAddressArray(json, ".members");
        assertEq(members.length, 3, "members");
        for (uint256 i = 0; i < 3; ++i) {
            address member = b.memberAddress(owner, h, i);
            console.log("member", i);
            console.logAddress(member);
            assertEq(member, members[i], "member");
        }
    }

    // ── the outputs ──────────────────────────────────────────────────────────────────────────────────

    function _check(string memory name, bytes32 got) internal view {
        console.log(name);
        console.logBytes32(got);
        assertEq(got, vm.parseJsonBytes32(json, string.concat(".digests.", name)), name);
    }

    // ── the inputs ───────────────────────────────────────────────────────────────────────────────────

    function _u(string memory path) internal view returns (uint256) {
        return vm.parseJsonUint(json, string.concat(".inputs.", path));
    }

    function _a(string memory path) internal view returns (address) {
        return vm.parseJsonAddress(json, string.concat(".inputs.", path));
    }

    function _w(string memory path) internal view returns (bytes32) {
        return vm.parseJsonBytes32(json, string.concat(".inputs.", path));
    }

    function _bool(string memory path) internal view returns (bool) {
        return vm.parseJsonBool(json, string.concat(".inputs.", path));
    }

    function _upgrade() internal view returns (KernelMessages.Upgrade memory u) {
        u.items = new KernelMessages.UpgradeItem[](2);
        for (uint256 i = 0; i < 2; ++i) {
            string memory p = string.concat("upgrade.items[", vm.toString(i), "].");
            u.items[i] = KernelMessages.UpgradeItem({
                chainId: _u(string.concat(p, "chainId")),
                member: _a(string.concat(p, "member")),
                what: uint8(_u(string.concat(p, "what"))),
                target: _w(string.concat(p, "target")),
                generation: uint64(_u(string.concat(p, "generation"))),
                nonce: uint64(_u(string.concat(p, "nonce")))
            });
        }
        u.deadline = _u("upgrade.deadline");
    }

    function _stop() internal view returns (KernelMessages.Stop memory s) {
        s.items = new KernelMessages.StopItem[](2);
        for (uint256 i = 0; i < 2; ++i) {
            string memory p = string.concat("stop.items[", vm.toString(i), "].");
            s.items[i] = KernelMessages.StopItem({
                chainId: _u(string.concat(p, "chainId")),
                member: _a(string.concat(p, "member")),
                runEpoch: uint64(_u(string.concat(p, "runEpoch"))),
                stopCount: uint64(_u(string.concat(p, "stopCount"))),
                generation: uint64(_u(string.concat(p, "generation")))
            });
        }
        s.deadline = _u("stop.deadline");
    }

    function _transfer() internal view returns (KernelMessages.Transfer memory t) {
        t.members = new KernelMessages.TransferMember[](3);
        for (uint256 i = 0; i < 3; ++i) {
            string memory p = string.concat("transfer.members[", vm.toString(i), "].");
            t.members[i] = KernelMessages.TransferMember({
                chainId: _u(string.concat(p, "chainId")),
                member: _a(string.concat(p, "member")),
                generation: uint64(_u(string.concat(p, "generation")))
            });
        }
        t.newOwner = _a("transfer.newOwner");
        t.deadline = _u("transfer.deadline");
    }

    function _allow() internal view returns (OwnerMessages.Allow memory) {
        return OwnerMessages.Allow({
            chainId: _u("allow.chainId"),
            member: _a("allow.member"),
            runEpoch: uint64(_u("allow.runEpoch")),
            stopCount: uint64(_u("allow.stopCount")),
            generation: uint64(_u("allow.generation")),
            nonce: uint64(_u("allow.nonce")),
            deadline: _u("allow.deadline")
        });
    }

    function _run() internal view returns (OwnerMessages.Run memory r) {
        r.members = new OwnerMessages.RunMember[](2);
        for (uint256 i = 0; i < 2; ++i) {
            string memory p = string.concat("run.members[", vm.toString(i), "].");
            r.members[i] = OwnerMessages.RunMember({
                chainId: _u(string.concat(p, "chainId")),
                member: _a(string.concat(p, "member")),
                generation: uint64(_u(string.concat(p, "generation")))
            });
        }
        r.runEpoch = uint64(_u("run.runEpoch"));
        r.group = uint64(_u("run.group"));
        r.deadline = _u("run.deadline");
    }

    function _setSetting() internal view returns (OwnerMessages.SetSetting memory) {
        return OwnerMessages.SetSetting({
            chainId: _u("set_setting.chainId"),
            member: _a("set_setting.member"),
            key: uint8(_u("set_setting.key")),
            value: _w("set_setting.value"),
            generation: uint64(_u("set_setting.generation")),
            nonce: uint64(_u("set_setting.nonce")),
            deadline: _u("set_setting.deadline")
        });
    }

    function _requestWithdraw() internal view returns (OwnerMessages.RequestWithdraw memory) {
        return OwnerMessages.RequestWithdraw({
            chainId: _u("request_withdraw.chainId"),
            member: _a("request_withdraw.member"),
            amount: _u("request_withdraw.amount"),
            generation: uint64(_u("request_withdraw.generation")),
            nonce: uint64(_u("request_withdraw.nonce")),
            deadline: _u("request_withdraw.deadline")
        });
    }

    /// The builder's code at the vectors' builder address, so `memberAddress` derives from that address.
    function _builder() internal returns (Builder) {
        address deployed = _a("builder");
        vm.etch(deployed, address(new Builder(_a("registry"))).code);
        return Builder(deployed);
    }

    /// One AAVE x Hyperliquid configuration: the hub, an AAVE V3 long, a Hyperliquid short.
    function _config(address builder) internal view returns (StrategyConfig memory c) {
        c.builder = builder;
        c.salt = _w("config.salt");
        c.kind = _w("config.kind");
        c.releases = vm.parseJsonBytes32Array(json, ".inputs.config.releases");
        c.kernels = vm.parseJsonBytes32Array(json, ".inputs.config.kernels");
        c.profile = _w("config.profile");
        c.params = new bytes[](3);
        c.params[0] = abi.encode(
            HubParams({
                fastFeeCapBp: uint16(_u("config.hub.fastFeeCapBp")),
                feeBudgetBp: uint16(_u("config.hub.feeBudgetBp")),
                feeRateBp: uint16(_u("config.hub.feeRateBp")),
                collect: _bool("config.hub.collect")
            })
        );
        address[] memory pools = vm.parseJsonAddressArray(json, ".inputs.config.aave.pools");
        c.params[1] = abi.encode(
            AaveLegParams({
                healthFloor: uint64(_u("config.aave.healthFloor")),
                oracleBoundBp: uint16(_u("config.aave.oracleBoundBp")),
                dailyLossBp: uint16(_u("config.aave.dailyLossBp")),
                fastFeeCapBp: uint16(_u("config.aave.fastFeeCapBp")),
                pools: [pools[0], pools[1], pools[2], pools[3]],
                debtRoute: uint8(_u("config.aave.debtRoute")),
                debtCapBp: uint16(_u("config.aave.debtCapBp"))
            })
        );
        c.params[2] = abi.encode(
            HyperliquidLegParams({
                orderBoundBp: uint16(_u("config.hyperliquid.orderBoundBp")),
                fastFeeCapBp: uint16(_u("config.hyperliquid.fastFeeCapBp")),
                feeBudgetBp: uint16(_u("config.hyperliquid.feeBudgetBp")),
                side: uint8(_u("config.hyperliquid.side")),
                maxLeverageX100: uint16(_u("config.hyperliquid.maxLeverageX100")),
                growBoundBp: uint16(_u("config.hyperliquid.growBoundBp")),
                reduceBoundBp: uint16(_u("config.hyperliquid.reduceBoundBp")),
                hyperliquidReferral: _bool("config.hyperliquid.hyperliquidReferral")
            })
        );
    }
}
