// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console} from "forge-std/Script.sol";
import {Pinning} from "./Pinning.sol";
import {ProxyInitCode} from "../src/ProxyInitCode.sol";

/*
 * Prints the contracts' pins, one `PIN <name> <value>` line each (a dotted name is a nested key of
 * `pins/pins.json`), from the pieces `Pinning` computes and the launch profiles' files: on each chain the
 * kernel, the registry and the builder, then every release of `releases/` complete under
 * `<CHAIN>.releases.<n>` (a piece a release reuses at the address an earlier one placed it). `node test.mjs --pin` writes them,
 * `node test.mjs` compares them. Nothing is sent to any chain: the code hashes are read from deployments
 * in this script's own throwaway state.
 *
 *   forge script script/Pins.s.sol
 */
contract Pins is Pinning {
    function run() external {
        require(
            keccak256(ProxyInitCode.INIT_CODE) == ProxyInitCode.HASH, "ProxyInitCode.HASH is not its init code's hash"
        );
        _pin("ADMIN", vm.toString(ADMIN));
        _pin("PROXY_INIT_CODE_HASH", vm.toString(ProxyInitCode.HASH));
        (, bytes32[] memory ids) = profileFiles();
        string memory list = "";
        for (uint256 i; i < ids.length; ++i) {
            list = string.concat(list, i == 0 ? "" : ",", vm.toString(ids[i]));
        }
        _pin("PROFILES", string.concat("[", list, "]"));
        uint256[3] memory chains = [ETHEREUM, ARBITRUM, HYPEREVM];
        uint256 releases = releaseCount();
        for (uint256 c; c < chains.length; ++c) {
            string memory chain = chainName(chains[c]);
            for (uint256 n = 1; n <= releases; ++n) {
                Piece[] memory p = pieces(n, chains[c]);
                if (n == 1) {
                    if (c == 0) {
                        _pin("KERNEL", vm.toString(p[0].deployed));
                        _pin("REGISTRY", vm.toString(p[1].deployed));
                        _pin("BUILDER", vm.toString(p[2].deployed));
                    }
                    _pinAll(chain, p, 0, SHARED);
                }
                _pinAll(string.concat(chain, ".releases.", vm.toString(n)), p, SHARED, p.length);
            }
        }
    }

    function _pinAll(string memory prefix, Piece[] memory p, uint256 from, uint256 to) internal pure {
        for (uint256 i = from; i < to; ++i) {
            string memory path = string.concat(prefix, ".", p[i].name);
            _pin(string.concat(path, ".address"), vm.toString(p[i].deployed));
            _pin(string.concat(path, ".codeHash"), vm.toString(p[i].codeHash));
        }
    }

    function _pin(string memory name, string memory value) internal pure {
        console.log(string.concat("PIN ", name, " ", value));
    }
}
