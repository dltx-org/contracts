// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {console} from "forge-std/Script.sol";
import {Deploy} from "./Deploy.s.sol";

/*
 * Deploys the portfolio-margin leg's pieces on HyperEVM (chain id 999), through the deterministic deployer,
 * after the first release's pieces:
 *
 *   forge script script/DeployPortfolioMargin.s.sol --rpc-url <chain> --broadcast --verify --account <keystore name>
 *
 * In order: the leg's route, unwind and margin modules, then the leg after them (the legs' owner module is
 * the first release's, already there); each skipped when already there, each checked for its address and
 * code hash. Every address and code hash must equal `pins/pins.json` (`.HYPEREVM.HyperliquidPortfolioMarginLegRoute`, ...,
 * `.HYPEREVM.HyperliquidPortfolioMarginLeg`), written from a `REHEARSAL=1` run's output once the build is final. `REHEARSAL=1`
 * runs without comparing the pins, as `Deploy.s.sol` does, under the same refusals. Nothing is listed:
 * `ListPortfolioMargin.s.sol` lists the kind, the profile and release 1 afterwards, from the registry's admin.
 */
contract DeployPortfolioMargin is Deploy {
    function runPortfolioMargin() external {
        uint256 chainId = block.chainid;
        require(chainId == HYPEREVM, "the portfolio-margin leg is deployed on HyperEVM only");
        bool rehearsal = _rehearsal();
        require(!rehearsal || !_broadcasting() || _onAnvil(), "REHEARSAL=1 broadcasts only to a local anvil node");
        require(DEPLOYER.codehash == DEPLOYER_CODEHASH, "no canonical deterministic deployer on this chain");

        // the legs' owner module is the first release's: it must already be there, as built
        address owner = _at(saltOf("LegOwner"), vm.getCode("LegOwner.sol:LegOwner"));
        require(owner.code.length != 0, "deploy the first release's legs' owner module first");

        Piece[] memory p = portfolioMarginPieces(chainId);
        if (!rehearsal) _checkPortfolioMarginPins(p);

        vm.startBroadcast();
        for (uint256 i; i < p.length; ++i) {
            _ensure(p[i]);
        }
        vm.stopBroadcast();

        console.log("chain", chainId);
        for (uint256 i; i < p.length; ++i) {
            console.log(p[i].name, p[i].deployed);
            console.log(vm.toString(p[i].codeHash));
        }
    }

    /// Every piece at its pinned address with its pinned code hash, and the pinned admin key.
    function _checkPortfolioMarginPins(Piece[] memory p) internal view {
        string memory pins = _pinsJson();
        require(vm.parseJsonAddress(pins, ".ADMIN") == ADMIN, "ADMIN is not the pinned one");
        for (uint256 i; i < p.length; ++i) {
            string memory key = string.concat(".HYPEREVM.", p[i].name);
            require(
                vm.parseJsonAddress(pins, string.concat(key, ".address")) == p[i].deployed,
                string.concat(p[i].name, " is not at its pin")
            );
            require(
                vm.parseJsonBytes32(pins, string.concat(key, ".codeHash")) == p[i].codeHash,
                string.concat(p[i].name, "'s code is not its pin")
            );
        }
    }
}
