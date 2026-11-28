// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity ^0.8.24;

/*
 * The init code of `MemberProxy`, pinned byte for byte: one init code for every strategy member, so one
 * hash in every member's address. The builder CREATE2s exactly these bytes. It is the build of
 * `MemberProxy` for the `paris` target, so it carries no opcode from a later fork and deploys on every
 * chain; HASH is its keccak. Changing either changes every member's address.
 */
library ProxyInitCode {
    bytes internal constant INIT_CODE =
        hex"6080806040523461009557630c870f9160e01b8152602081600481335afa90811561010c5760009161009a575b50803b15610095577f360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc819055604051906001600160a01b03167fbc7cd75a20ee27fd9adebab32041f755214dbc6bffa90cc0225b39da2e5c2d3b600080a2604590816101198239f35b600080fd5b60203d602011610105575b601f8101601f191682016001600160401b038111838210176100f1576020918391604052810103126100ed5751906001600160a01b03821682036100ea57503861002c565b80fd5b5080fd5b634e487b7160e01b84526041600452602484fd5b503d6100a5565b6040513d6000823e3d90fdfe6080604052366000803760008036817f360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc545af43d6000803e156040573d6000f35b3d6000fd";
    bytes32 internal constant HASH = 0x02b641758b9b0f4ecb8766e07a639ed1258c9e0f369f11a36182e4b52ac5d726;
}
