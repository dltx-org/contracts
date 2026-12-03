// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Pinning} from "./Pinning.sol";

/*
 * Deploys this chain's pieces of the DLTX contracts, through the deterministic deployer, from the pinned build:
 *
 *   forge script script/Deploy.s.sol --rpc-url <chain> --broadcast --verify --account <keystore name>
 *
 * (or `--ledger`): the key stays in an encrypted keystore or on the device, never on the command line.
 *
 * On Ethereum (chain id 1), Arbitrum (42161) and HyperEVM (999) only, every release of `releases/` in
 * order, each in order: the kernel, the registry and the builder (one address on every chain), then each
 * of the chain's logics after its modules (the hub on Ethereum and Arbitrum, built with that chain's USDC
 * and sequencer feed, then the chain's legs); each skipped when already there (a piece a release reuses
 * is an earlier release's, already there), each checked for its address and its code hash. Every address
 * and code hash must equal `pins/pins.json`. A new release is deployed by running this again: only its
 * changed pieces are sent. The AAVE pools (Arbitrum's, with its rewards path; Ethereum's AAVE and
 * Spark, with Sky's PSM wrapper) and the repay-with-collateral receivers are read by the AAVE legs'
 * constructors: each receiver must already be deployed (by its own project) and every answer must be as
 * pinned, or the deployment stops. Refused: a deterministic deployer that is not the canonical one.
 * `REHEARSAL=1` runs without comparing `pins/pins.json` (the addresses and code hashes are still the ones
 * this build computes), in a test, a dry run, or a broadcast to a local anvil node; a broadcast to any
 * other node is refused. The sender keeps no power and may be any key holding gas.
 *
 * The Hyperliquid leg's deployment is over a small HyperEVM block's 3,000,000 gas: the sender must be a
 * big-block sender there (`--disable-block-gas-limit`, and `--with-gas-price` above the big blocks'
 * price if forge's own would be lower).
 *
 * Nothing is listed: the registry starts empty. Afterwards, from the admin on each chain's registry (a
 * Safe): the entries (`List.s.sol`, every release's), each group's execution key and the fee address;
 * each group's key then checks in.
 */
contract Deploy is Pinning {
    function run() external virtual {
        uint256 chainId = block.chainid;
        chainName(chainId);
        bool rehearsal = _rehearsal();
        require(!rehearsal || !_broadcasting() || _onAnvil(), "REHEARSAL=1 broadcasts only to a local anvil node");
        require(DEPLOYER.codehash == DEPLOYER_CODEHASH, "no canonical deterministic deployer on this chain");
        address[] memory r = receivers(chainId);
        for (uint256 i; i < r.length; ++i) {
            require(r[i].code.length != 0, "deploy the repay-with-collateral receiver first");
        }

        uint256 releases = releaseCount();
        Piece[][] memory all = new Piece[][](releases);
        for (uint256 n = 1; n <= releases; ++n) {
            all[n - 1] = pieces(n, chainId);
            if (!rehearsal) _checkPins(chainId, n, all[n - 1]);
        }

        vm.startBroadcast();
        for (uint256 n; n < releases; ++n) {
            for (uint256 i; i < all[n].length; ++i) {
                _ensure(all[n][i]);
            }
        }
        vm.stopBroadcast();

        console.log("chain", chainId);
        for (uint256 n; n < releases; ++n) {
            console.log("release", n + 1);
            for (uint256 i; i < all[n].length; ++i) {
                console.log(all[n][i].name, all[n][i].deployed);
                console.log(vm.toString(all[n][i].codeHash));
            }
        }
        console.log("now, from ADMIN on this chain's registry: the listings, the groups' keys and the fee address");
    }

    /// Release `n`'s pieces each at its pinned address with its pinned code hash (the shared three at the
    /// chain's, the members at `.<CHAIN>.releases.<n>`), the pinned admin key, and the three pieces every
    /// chain shares at their pinned addresses.
    function _checkPins(uint256 chainId, uint256 n, Piece[] memory p) internal view {
        string memory pins = _pinsJson();
        require(vm.parseJsonAddress(pins, ".ADMIN") == ADMIN, "ADMIN is not the pinned one");
        require(vm.parseJsonAddress(pins, ".KERNEL") == p[0].deployed, "the kernel is not at its pin");
        require(vm.parseJsonAddress(pins, ".REGISTRY") == p[1].deployed, "the registry is not at its pin");
        require(vm.parseJsonAddress(pins, ".BUILDER") == p[2].deployed, "the builder is not at its pin");
        string memory chain = chainName(chainId);
        string memory release = string.concat(".", chain, ".releases.", vm.toString(n), ".");
        for (uint256 i; i < p.length; ++i) {
            string memory path = i < SHARED ? string.concat(".", chain, ".", p[i].name) : string.concat(release, p[i].name);
            require(
                vm.parseJsonAddress(pins, string.concat(path, ".address")) == p[i].deployed,
                string.concat(p[i].name, " is not at its pin")
            );
            require(
                vm.parseJsonBytes32(pins, string.concat(path, ".codeHash")) == p[i].codeHash,
                string.concat(p[i].name, "'s code is not its pin")
            );
        }
    }

    /// The contracts' pins, `pins/pins.json`.
    function _pinsJson() internal view virtual returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
    }

    /// Whether this is a rehearsal (`REHEARSAL=1`), which does not compare `pins/pins.json`.
    function _rehearsal() internal view virtual returns (bool) {
        return vm.envOr("REHEARSAL", false);
    }

    /// Whether this run sends transactions (`forge script --broadcast` or `--resume`).
    function _broadcasting() internal view virtual returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
    }

    /// Whether the node answers anvil's own `anvil_nodeInfo`, which no public chain's node does.
    function _onAnvil() internal virtual returns (bool) {
        try vm.rpc("anvil_nodeInfo", "[]") returns (bytes memory info) {
            return info.length != 0;
        } catch {
            return false;
        }
    }

    function _ensure(Piece memory p) internal {
        if (p.deployed.code.length != 0) {
            console.log(p.name, "already deployed at", p.deployed);
        } else {
            _create(saltOf(p.name), p.init, p.deployed);
            console.log(p.name, "deployed at", p.deployed);
        }
        require(p.deployed.codehash == p.codeHash, string.concat(p.name, "'s code is not the one computed"));
    }
}
