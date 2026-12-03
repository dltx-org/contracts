// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Listing} from "./Listing.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IRegistry} from "../src/registry/IRegistry.sol";
import {Registry} from "../src/registry/Registry.sol";
import {KernelLine} from "../src/lib/KernelLine.sol";

/*
 * The listing of one chain's registry, for its admin: a wallet, or a Safe. Every entry the pins name: the
 * launch entries, then each later release (`Listing.entriesOn`); a run lists only what is missing, so a
 * new release is listed by running this again once its pieces are deployed.
 *
 *   forge script script/List.s.sol --fork-url <chain>
 *
 * Against a fork of the chain (or a node holding the deployment), at the pinned registry and builder,
 * it builds the chain's entries from the pinned data (`Listing.entriesOn`) and lists each entry not yet
 * listed as the registry's admin (`registry.admin()`), each call's id the one computed, then checks the
 * registry's state: every entry listed with its data and open (a release the line's later pinned release
 * replaces may be retired), each line's newest exactly the release pinned last on it and deployed with its
 * code hash (kernel release 1 the kernel line's, its kernel answering number 1), each line the builder's.
 * It lists a release only onto the release pinned before it on its line: that one the line's newest, or
 * retired with the line holding none; a line's first only onto a line with no newest.
 *
 * An admin that is a wallet (no code) sends the listing itself: the run above simulates it, and
 *
 *   forge script script/List.s.sol --rpc-url <chain> --broadcast --sender <admin> <its signer>
 *
 * sends each listing as one transaction from the admin (`--ledger`, `--trezor`, `--account <keystore>`
 * or `--interactive` for the signer).
 *
 * An admin that is a Safe is never sent to by this script: on the fork it lists as the impersonated admin
 * (`SAFE=<address>`, when set, must be that admin), measures each call's gas and writes the calls in
 * Safe Transaction Builder batch files, `listing/<chain>-<n>.json`, each batch under `BATCH_GAS` (default:
 * 2,000,000 on HyperEVM, whose small blocks hold 3,000,000; 10,000,000 elsewhere). The admin loads each
 * file in the Transaction Builder of its Safe on that chain, checks it and signs it.
 *
 * Run again on the live chain once the listing is executed: nothing is left to list, the checks pass,
 * and nothing is sent or written. An entry already listed is never listed again (the registry refuses
 * it); one listed but retired, or a line whose newest is a release the pins do not name, fails the checks
 * and is never listed over.
 */
contract List is Listing {
    /// A batch call's cost beyond its own execution: its calldata and the Safe's multi-send step.
    uint256 internal constant CALL_OVERHEAD = 10_000;
    string internal constant TX_BUILDER_VERSION = "1.18.0";

    /// The calls the fork made, with their measured cost.
    struct Call {
        bytes data;
        uint256 gas;
        string label;
    }

    function run() external {
        if (_registry(chainName(block.chainid)).admin().code.length == 0) {
            send();
            return;
        }
        require(
            !vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && !vm.isContext(VmSafe.ForgeContext.ScriptResume),
            "the admin is a Safe: never broadcast, load the batch files in the Safe"
        );
        Call[] memory calls = dryRun();
        write(calls);
    }

    /// Lists every entry missing on this chain from the admin, a wallet: each listing one
    /// transaction from it once broadcast. Then checks the registry's state. Returns how many it listed.
    function send() public returns (uint256 n) {
        uint256 chainId = block.chainid;
        string memory chain = chainName(chainId);
        Registry r = _registry(chain);
        address admin = r.admin();
        require(admin.code.length == 0, "the registry's admin is a Safe: write the batch files instead");
        Entry[] memory e = entriesOn(chainId);
        for (uint256 i; i < e.length; ++i) {
            if (r.entry(e[i].id).listedAt != 0) {
                console.log("listed already:", e[i].label);
                continue;
            }
            _listable(r, e, i);
            vm.broadcast(admin);
            bytes32 id = r.list(e[i].category, e[i].line, e[i].data);
            require(id == e[i].id, string.concat("the registry's id is not the computed one: ", e[i].label));
            console.log("  listed:", e[i].label);
            ++n;
        }
        check(chainId);
        console.log(string.concat(chain, ": ", vm.toString(e.length), " entries, ", vm.toString(n), " listed"));
    }

    /// Lists every entry missing on this chain as the impersonated admin, then checks the
    /// registry's state. Returns the calls made, for a Safe's batch files.
    function dryRun() public returns (Call[] memory calls) {
        uint256 chainId = block.chainid;
        string memory chain = chainName(chainId);
        Registry r = _registry(chain);
        address admin = r.admin();
        require(admin == _safe(admin), "the registry's admin is not SAFE: hand the admin to the Safe first");
        Entry[] memory e = entriesOn(chainId);
        calls = new Call[](e.length);
        uint256 n;
        for (uint256 i; i < e.length; ++i) {
            if (r.entry(e[i].id).listedAt != 0) {
                console.log("listed already:", e[i].label);
                continue;
            }
            _listable(r, e, i);
            bytes memory data = abi.encodeCall(Registry.list, (e[i].category, e[i].line, e[i].data));
            uint256 before = gasleft();
            vm.prank(admin);
            bytes32 id = r.list(e[i].category, e[i].line, e[i].data);
            uint256 used = before - gasleft();
            require(id == e[i].id, string.concat("the registry's id is not the computed one: ", e[i].label));
            calls[n++] = Call(data, used + 16 * data.length + CALL_OVERHEAD, e[i].label);
        }
        assembly ("memory-safe") {
            mstore(calls, n)
        }
        check(chainId);
        console.log(string.concat(chain, ": ", vm.toString(e.length), " entries, ", vm.toString(n), " to list"));
    }

    /// Every entry of chain `chainId` listed with its data and open, but a release the line's later pinned
    /// release replaces, which may be retired (a faulty release, superseded); each line's newest exactly
    /// its last pinned release, deployed with its code; each line the builder's; the registry's referral
    /// code read back and shown, for the admin to compare with the code it set (the registry admits only a
    /// well-formed code, so there is nothing more to check).
    function check(uint256 chainId) public view virtual {
        string memory chain = chainName(chainId);
        Registry r = _registry(chain);
        bytes32 code = r.referralCode();
        console.log(string.concat(chain, ": referral code ", code == 0 ? "none" : _word(code)));
        Builder b = Builder(vm.parseJsonAddress(_pins(), ".BUILDER"));
        Entry[] memory e = entriesOn(chainId);
        for (uint256 i; i < e.length; ++i) {
            IRegistry.Entry memory got = r.entry(e[i].id);
            require(
                got.listedAt != 0 && got.category == e[i].category && got.line == e[i].line
                    && keccak256(got.data) == keccak256(e[i].data),
                string.concat("not as computed: ", e[i].label)
            );
            bool version = e[i].category == VERSION;
            bytes32 last = version ? _lastOn(e, e[i].line) : e[i].id;
            require(r.isOpen(e[i].id) || e[i].id != last, string.concat("not open: ", e[i].label));
            if (!version) continue;
            // the line's newest is the release pinned last on it, never one the pins do not name
            require(r.newest(e[i].line) == last, string.concat("not its line's newest: ", e[i].label));
            if (e[i].id != last) continue;
            // the newest deployed with its code: a newest whose code is missing refuses every creation on
            // its line
            (, address logic, bytes32 codeHash) = abi.decode(e[i].data, (uint32, address, bytes32));
            require(
                logic.code.length != 0 && logic.codehash == codeHash,
                string.concat("not deployed with its code: the newest on the line of ", e[i].label)
            );
        }
        (, address kernel,) = abi.decode(r.entry(kernelId(chainId)).data, (uint32, address, bytes32));
        require(r.newest(KernelLine.LINE) == kernelId(chainId), "kernel release 1 is not the kernel line's newest");
        require(KernelLine.answers(kernel, RELEASE), "the listed kernel does not answer number 1");
        uint8[3] memory longs = launchLongs();
        for (uint256 k; k < 3; ++k) {
            bytes32 kind = kindId(launchKind(longs[k]));
            for (uint256 j; j < 3; ++j) {
                require(b.lineOf(kind, j) == lineOf(kind, j), "a line is not the builder's");
            }
        }
    }

    /// Entry `e[i]`, not yet listed, listable now: a release only onto the release pinned before it on its
    /// line (`_priorOn`), that release its line's newest, or retired with the line holding none (a faulty
    /// release, replaced); a line's first release only onto a line with no newest. Any other newest is a
    /// listing the pins do not name, which this release must not bury.
    function _listable(Registry r, Entry[] memory e, uint256 i) internal view {
        if (e[i].category != VERSION) return;
        bytes32 prior = _priorOn(e, i);
        bytes32 newest = r.newest(e[i].line);
        require(
            newest == prior || (newest == bytes32(0) && r.entry(prior).retiredAt != 0),
            string.concat("its line's newest is not the release pinned before it: ", e[i].label)
        );
    }

    /// The release pinned on entry `e[i]`'s line just before it, nothing for the line's first.
    function _priorOn(Entry[] memory e, uint256 i) internal pure returns (bytes32) {
        for (uint256 j = i; j > 0; --j) {
            if (e[j - 1].category == VERSION && e[j - 1].line == e[i].line) return e[j - 1].id;
        }
        return bytes32(0);
    }

    /// The release pinned last on `line`: its newest once listed.
    function _lastOn(Entry[] memory e, bytes32 line) internal pure returns (bytes32 id) {
        for (uint256 j; j < e.length; ++j) {
            if (e[j].category == VERSION && e[j].line == line) id = e[j].id;
        }
    }

    /// The batch files of `calls`, on this chain, from its admin.
    function write(Call[] memory calls) public {
        string memory chain = chainName(block.chainid);
        if (calls.length == 0) {
            console.log("nothing to list: no batch file written");
            return;
        }
        uint256 cap = vm.envOr("BATCH_GAS", block.chainid == HYPEREVM ? uint256(2_000_000) : uint256(10_000_000));
        address to = vm.parseJsonAddress(_pins(), ".REGISTRY");
        address safe = Registry(to).admin();
        // the batches: consecutive calls, each batch's cost under the cap (a call alone over it is a batch)
        uint256[] memory starts = new uint256[](calls.length + 1);
        uint256 batches;
        uint256 used;
        for (uint256 i; i < calls.length; ++i) {
            if (i == 0 || used + calls[i].gas > cap) {
                starts[batches++] = i;
                used = 0;
            }
            used += calls[i].gas;
        }
        starts[batches] = calls.length;
        string memory dir = string.concat(vm.projectRoot(), "/listing");
        vm.createDir(dir, true);
        for (uint256 k; k < batches; ++k) {
            string memory name = string.concat(
                "DLTX registry listing, ", chain, ", batch ", vm.toString(k + 1), " of ", vm.toString(batches)
            );
            string memory path = string.concat(dir, "/", _stem(chain), "-", vm.toString(k + 1), ".json");
            vm.writeFile(path, batchFile(calls, starts[k], starts[k + 1], to, safe, name));
            uint256 gas;
            for (uint256 i = starts[k]; i < starts[k + 1]; ++i) {
                gas += calls[i].gas;
                console.log(string.concat("  ", vm.toString(k + 1), ": ", calls[i].label));
            }
            console.log(string.concat(path, ": ", vm.toString(starts[k + 1] - starts[k]), " calls, about "), gas, "gas");
        }
    }

    /// One Safe Transaction Builder batch file: calls `from` to `to_` (exclusive) of `calls`, each a call
    /// of `target` with no value, with the builder's checksum of the file.
    function batchFile(Call[] memory calls, uint256 from, uint256 to_, address target, address safe, string memory name)
        public
        returns (string memory)
    {
        string memory chainId = vm.toString(block.chainid);
        string memory createdAt = vm.toString(vm.unixTime());
        string memory description = _description();
        string memory txs = "";
        string memory txsSerial = "";
        for (uint256 i = from; i < to_; ++i) {
            string memory data = vm.toString(calls[i].data);
            string memory t = _q(vm.toString(target));
            txs = string.concat(txs, i == from ? "" : ",", '{"to":', t, ',"value":"0","data":', _q(data), "}");
            txsSerial =
                string.concat(txsSerial, i == from ? "" : ",", '{["data","to","value"]', _q(data), ",", t, ',"0",}');
        }
        string memory s = _q(vm.toString(safe));
        // the Transaction Builder's checksum: the file serialized with its keys sorted, each object as its
        // keys then each value followed by a comma, with the name null, hashed
        string memory serial = string.concat(
            '{["chainId","createdAt","meta","transactions","version"]',
            _q(chainId),
            ",",
            createdAt,
            ',{["createdFromOwnerAddress","createdFromSafeAddress","description","name","txBuilderVersion"]"",',
            s,
            ",",
            _q(description),
            ",null,",
            _q(TX_BUILDER_VERSION),
            ",},[",
            txsSerial,
            '],"1.0",}'
        );
        string memory meta = string.concat(
            '{"name":',
            _q(name),
            ',"description":',
            _q(description),
            ',"txBuilderVersion":',
            _q(TX_BUILDER_VERSION),
            ',"createdFromSafeAddress":',
            s,
            ',"createdFromOwnerAddress":"","checksum":',
            _q(vm.toString(keccak256(bytes(serial)))),
            "}"
        );
        return string.concat(
            '{"version":"1.0","chainId":',
            _q(chainId),
            ',"createdAt":',
            createdAt,
            ',"meta":',
            meta,
            ',"transactions":[',
            txs,
            "]}"
        );
    }

    /// What the batch files list, in their Transaction Builder description.
    function _description() internal pure virtual returns (string memory) {
        return "The entries of the DLTX registry on this chain: kernel release 1, kinds, profiles and each release of each member logic.";
    }

    /// The batch files' name stem on `chain`: the chain's name.
    function _stem(string memory chain) internal view virtual returns (string memory) {
        return chain;
    }

    /// The Safe `SAFE` names, else the registry's admin `admin`.
    function _safe(address admin) internal view virtual returns (address) {
        return vm.envOr("SAFE", admin);
    }

    /// The pinned registry, its code the pinned one on this chain.
    function _registry(string memory chain) internal view returns (Registry r) {
        string memory pins = _pins();
        r = Registry(vm.parseJsonAddress(pins, ".REGISTRY"));
        require(address(r).code.length != 0, "no registry at its pin: deploy first");
        require(
            address(r).codehash == vm.parseJsonBytes32(pins, string.concat(".", chain, ".Registry.codeHash")),
            "the registry's code is not its pin"
        );
        address b = vm.parseJsonAddress(pins, ".BUILDER");
        require(
            b.codehash == vm.parseJsonBytes32(pins, string.concat(".", chain, ".Builder.codeHash")),
            "the builder's code is not its pin"
        );
    }

    function _q(string memory s) internal pure returns (string memory) {
        return string.concat('"', s, '"');
    }
}
