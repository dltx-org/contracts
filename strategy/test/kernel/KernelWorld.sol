// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {MemberProxy, IProxyDeployer} from "../../src/kernel/MemberProxy.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelStore} from "../../src/kernel/KernelStore.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {MockSlotWriter} from "./mocks/MockLogics.sol";

/// Creates members the way the builder will: CREATE2 a `MemberProxy` answering the kernel, then initialise.
contract KernelDeployer is IProxyDeployer {
    address public immutable proxyImplementation;

    constructor(address kernel) {
        proxyImplementation = kernel;
    }

    function deploy(bytes32 salt) external returns (address p) {
        p = address(new MemberProxy{salt: salt}());
    }

    function create(
        bytes32 salt,
        address owner,
        address registry,
        bytes32 line,
        bytes32 release,
        bytes calldata initData
    ) external returns (address p) {
        p = address(new MemberProxy{salt: salt}());
        Kernel(payable(p)).initialize(owner, registry, line, release, initData);
    }
}

abstract contract KernelWorld is Test {
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    Registry internal reg;
    Kernel internal kernel;
    KernelDeployer internal deployer;
    address internal admin = address(0xA11CE);
    uint256 internal ownerPk = 0x0123;
    address internal owner;
    bytes32 internal LINE = keccak256(abi.encode(uint256(7), uint256(0)));

    MockSlotWriter internal v1;
    MockSlotWriter internal v2;
    MockSlotWriter internal v3;
    bytes32 internal r1;
    address internal member;

    function setUp() public virtual {
        vm.chainId(1);
        vm.warp(1_000_000);
        owner = vm.addr(ownerPk);
        reg = new Registry(admin);
        kernel = new Kernel();
        deployer = new KernelDeployer(address(kernel));
        v1 = new MockSlotWriter();
        v2 = new MockSlotWriter();
        v3 = new MockSlotWriter();
        r1 = _version(1, address(v1));
        member = deployer.create(bytes32(uint256(1)), owner, address(reg), LINE, r1, abi.encode(uint256(5)));
    }

    function k() internal view returns (Kernel) {
        return Kernel(payable(member));
    }

    function m() internal view returns (MockSlotWriter) {
        return MockSlotWriter(member);
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _listed(Registry r, uint8 cat, bytes32 line, bytes memory data) internal returns (bytes32 id) {
        vm.prank(admin);
        id = r.list(cat, line, data);
    }

    function _version(uint32 n, address logic) internal returns (bytes32) {
        return _listed(reg, 2, LINE, abi.encode(n, logic, logic.codehash));
    }

    function _successor(Registry r, address next) internal returns (bytes32) {
        return _listed(r, 4, bytes32(0), abi.encode(next, next.codehash));
    }

    // ── messages, hashed here independently of the kernel ──────────────────────────────────────────

    /// The owner's domain: no chain id (each item names its own chain).
    function _domain() internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version)"),
                keccak256("DLTX Owner"),
                keccak256("1")
            )
        );
    }

    function _itemHash(KernelMessages.UpgradeItem memory i) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "UpgradeItem(uint256 chainId,address member,uint8 what,bytes32 target,uint64 generation,uint64 nonce)"
                ),
                i.chainId,
                i.member,
                i.what,
                i.target,
                i.generation,
                i.nonce
            )
        );
    }

    function _upgradeDigest(KernelMessages.Upgrade memory u) internal pure returns (bytes32) {
        bytes memory packed;
        for (uint256 j = 0; j < u.items.length; ++j) {
            packed = abi.encodePacked(packed, _itemHash(u.items[j]));
        }
        bytes32 s = keccak256(
            abi.encode(
                keccak256(
                    "Upgrade(UpgradeItem[] items,uint256 deadline)UpgradeItem(uint256 chainId,address member,uint8 what,bytes32 target,uint64 generation,uint64 nonce)"
                ),
                keccak256(packed),
                u.deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domain(), s));
    }

    function _sign(uint256 pk, bytes32 d) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, d);
        return abi.encodePacked(r, s, v);
    }

    function _one(uint8 what, bytes32 target, uint64 nonce) internal view returns (KernelMessages.Upgrade memory u) {
        u.items = new KernelMessages.UpgradeItem[](1);
        u.items[0] = KernelMessages.UpgradeItem(1, member, what, target, 0, nonce);
        u.deadline = _now() + 1 hours;
    }

    function _slot(uint256 i) internal pure returns (bytes32) {
        return bytes32(uint256(KernelStore.SLOT) + i);
    }
}
