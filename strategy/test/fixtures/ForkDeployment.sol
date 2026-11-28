// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {ForkCircle} from "./ForkCircle.sol";
import {Chains} from "../../script/Chains.sol";
import {AaveModules, AaveV3Leg} from "../../src/AaveV3Leg.sol";
import {AaveV3LegMarket} from "../../src/AaveV3LegMarket.sol";
import {AaveV3LegReadings} from "../../src/AaveV3LegReadings.sol";
import {AaveDeployment} from "../../src/AaveV3LegState.sol";
import {AaveV3LegRewards} from "../../src/AaveV3LegRewards.sol";
import {AaveV3LegLever} from "../../src/AaveV3LegLever.sol";
import {AaveV3LegUnwindDebt} from "../../src/AaveV3LegUnwindDebt.sol";
import {AaveV3LegUnwindResidue} from "../../src/AaveV3LegUnwindResidue.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {HyperliquidLeg} from "../../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../../src/HyperliquidLegRoute.sol";
import {HyperliquidModules} from "../../src/HyperliquidLegState.sol";
import {HyperliquidLegUnwind} from "../../src/HyperliquidLegUnwind.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {Builder} from "../../src/builder/Builder.sol";
import {IERC20} from "../../src/interfaces/Protocols.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {KernelLine} from "../../src/lib/KernelLine.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {KindMember, MemberTypes, Permit, Profile, StrategyConfig} from "../../src/Types.sol";

/// Any member's run, stop and unwind flags.
interface IForkControl {
    function control()
        external
        view
        returns (uint64 runEpoch, uint64 group, bool runActive, bool revoked, bool unwinding, uint64, uint64);
}

interface IAddCapital {
    function addCapital(uint256 amount, uint64 group) external;
}

/*
 * The contracts on each fork, as they are deployed: the kernel, a registry (its admin `ADMIN`) and the builder
 * through the chain's real deterministic deployer, so each has one address on every chain and the members'
 * addresses agree across forks; the chain's logics and modules built against its real venues (Ethereum:
 * the hub, Ethereum's AAVE V3 leg and Spark's; Arbitrum: the AAVE V3 leg; HyperEVM: the Hyperliquid leg),
 * the repay-with-collateral receivers placed where the AAVE deployments name them, from their pinned code.
 * The registry's admin sets group `GROUP`'s execution key and the fee address `FEES`.
 *
 * `_list` proposes a kind, its profile and each member's release 1 on every open fork the kind reaches,
 * warps 48 h, accepts them and warps back (the entries stay listed). `_create` is the owner's one `create`
 * on Ethereum, funded at once from the owner's wallet `OWNER` (key `KEY_A`); `_createRemote` is anyone's
 * `createRemote` on the selected fork.
 */
abstract contract ForkDeployment is ForkCircle {
    address internal constant ADMIN = 0x1e4293d88a54c3c36338e0d0f688F89f330EDd9D;
    /// The referral code the admin sets on every fork's registry.
    bytes32 internal constant REFERRAL_CODE = bytes32("DLTX");
    uint256 internal constant KEY_A = 0xA11CE;
    address internal constant STRANGER = address(0xBEEF03);
    address internal constant FEES = address(0xFEE5);
    uint64 internal constant GROUP = 3;
    uint32 internal constant RELEASE = 1;

    /// The owner's Stop at `member`, by its own call through the kernel (the caller pranks the owner).
    function _ownerStop(address member) internal {
        Kernel(payable(member)).ownerStop();
    }

    /// One member of a kind as a test describes it: its logic is the one on its own chain.
    struct Part {
        uint8 memberType;
        uint32 domain;
        bytes params;
    }

    address internal registry;
    address internal kernel;
    address internal builder;
    /// Each member type's logic, on the chain it lives on.
    mapping(uint8 => address) internal logicOf;

    bytes internal receiverCode;

    function OWNER() internal pure returns (address) {
        return vm.addr(KEY_A);
    }

    /// The group's execution key.
    function key() internal pure returns (address) {
        return vm.addr(uint256(keccak256("dltx.fork.group-key")));
    }

    // ── the deployment ───────────────────────────────────────────────────────────────────────────────

    /// The contracts on the selected fork (Circle domain `d`): the receivers its AAVE deployments name, the
    /// kernel, the registry and the builder, the chain's logics, then the group's key and the fee address.
    function _deployContracts(uint32 d) internal {
        if (receiverCode.length == 0) {
            receiverCode = vm.parseBytes(
                vm.trim(vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/RepayWithCollateral.hex")))
            );
        }
        if (d == Domains.ARBITRUM) _placeReceiver(Chains.AAVE_ARBITRUM, address(0));
        if (d == Domains.ETHEREUM) {
            _placeReceiver(Chains.AAVE_ETHEREUM, Chains.USDS_PSM);
            _placeReceiver(Chains.SPARK_ETHEREUM, Chains.USDS_PSM);
        }
        kernel = _place(keccak256("dltx.fork.kernel"), type(Kernel).creationCode);
        registry =
            _place(keccak256("dltx.fork.registry"), abi.encodePacked(type(Registry).creationCode, abi.encode(ADMIN)));
        builder = _place(
            keccak256("dltx.fork.builder"), abi.encodePacked(type(Builder).creationCode, abi.encode(registry))
        );
        if (d == Domains.ETHEREUM) {
            HubFee fee = new HubFee(Chains.USDC_ETHEREUM);
            HubUnwind unwind = new HubUnwind(Chains.USDC_ETHEREUM);
            HubOwner owner = new HubOwner(Chains.USDC_ETHEREUM);
            HubValue value = new HubValue(Chains.USDC_ETHEREUM, address(0));
            logicOf[MemberTypes.HUB] = address(
                new Hub(
                    Chains.USDC_ETHEREUM,
                    address(fee),
                    address(fee).codehash,
                    address(unwind),
                    address(unwind).codehash,
                    address(owner),
                    address(owner).codehash,
                    address(value),
                    address(value).codehash
                )
            );
            logicOf[MemberTypes.AAVE_V3_ETHEREUM] =
                _family(Chains.aaveEthereum(_receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM)));
            logicOf[MemberTypes.SPARK_ETHEREUM] =
                _family(Chains.sparkEthereum(_receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM)));
        } else if (d == Domains.ARBITRUM) {
            logicOf[MemberTypes.AAVE_V3_ARBITRUM] = _family(Chains.aaveArbitrum());
        } else {
            HyperliquidLegRoute route = new HyperliquidLegRoute(Chains.USDC_HYPEREVM);
            HyperliquidLegUnwind u = new HyperliquidLegUnwind(Chains.USDC_HYPEREVM);
            HyperliquidLegMargin mg = new HyperliquidLegMargin(Chains.USDC_HYPEREVM);
            address o = address(new LegOwner());
            logicOf[MemberTypes.HYPERCORE] = address(
                new HyperliquidLeg(
                    Chains.USDC_HYPEREVM,
                    HyperliquidModules(
                        address(route),
                        address(route).codehash,
                        address(u),
                        address(u).codehash,
                        address(mg),
                        address(mg).codehash,
                        o,
                        o.codehash
                    )
                )
            );
        }
        vm.startPrank(ADMIN);
        Registry(registry).setExecutionKey(GROUP, key());
        Registry(registry).proposeFeeAddress(FEES);
        Registry(registry).setReferralCode(REFERRAL_CODE);
        vm.stopPrank();
        vm.prank(FEES);
        Registry(registry).acceptFeeAddress();
    }

    /// An AAVE V3 family leg's logic for `d`: its six modules and the legs' owner module, then the leg.
    function _family(AaveDeployment memory d) internal returns (address) {
        address market = address(new AaveV3LegMarket(d));
        address ud = address(new AaveV3LegUnwindDebt(d));
        address ur = address(new AaveV3LegUnwindResidue(d));
        address readings = address(new AaveV3LegReadings(d));
        address rewards = address(new AaveV3LegRewards(d));
        address lever = address(new AaveV3LegLever(d));
        address o = address(new LegOwner());
        return address(
            new AaveV3Leg(
                d,
                AaveModules(
                    market,
                    market.codehash,
                    ud,
                    ud.codehash,
                    ur,
                    ur.codehash,
                    readings,
                    readings.codehash,
                    rewards,
                    rewards.codehash,
                    o,
                    o.codehash,
                    lever,
                    lever.codehash
                )
            )
        );
    }

    /// Where the receiver for `pool` and the PSM wrapper `psm` lands through the deterministic deployer.
    function _receiverOf(address pool, address psm) internal view returns (address) {
        return _at(Chains.RECEIVER_SALT, _receiverInit(pool, psm));
    }

    function _receiverInit(address pool, address psm) internal view returns (bytes memory) {
        return abi.encodePacked(receiverCode, abi.encode(pool, Chains.SWAP_ROUTER_02, psm));
    }

    function _placeReceiver(address pool, address psm) internal {
        _place(Chains.RECEIVER_SALT, _receiverInit(pool, psm));
    }

    /// `init` through the real deterministic deployer at `salt`, unless already there.
    function _place(bytes32 salt, bytes memory init) internal returns (address where) {
        where = _at(salt, init);
        if (where.code.length != 0) return where;
        (bool ok, bytes memory ret) = Chains.DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok && ret.length == 20 && address(bytes20(ret)) == where, "the deterministic deployer failed");
    }

    function _at(bytes32 salt, bytes memory init) internal pure returns (address) {
        return
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), Chains.DEPLOYER, salt, keccak256(init))))));
    }

    // ── listing ──────────────────────────────────────────────────────────────────────────────────────

    function chainIdOf(uint32 d) internal pure returns (uint64) {
        if (d == Domains.ETHEREUM) return 1;
        if (d == Domains.ARBITRUM) return 42161;
        if (d == Domains.HYPEREVM) return 999;
        revert("unknown domain");
    }

    function kindOf(Part[] memory parts) internal pure returns (KindMember[] memory km) {
        km = new KindMember[](parts.length);
        for (uint256 i; i < parts.length; ++i) {
            km[i] = KindMember(parts[i].memberType, chainIdOf(parts[i].domain), parts[i].domain);
        }
    }

    /// `parts`' kind, `p` and each member's release 1 listed on every open fork the kind reaches; the
    /// configuration naming them on `salt`. The fork selected before is selected again after.
    function _list(Part[] memory parts, Profile memory p, bytes32 salt) internal returns (StrategyConfig memory c) {
        bytes memory kindData = abi.encode(kindOf(parts));
        bytes memory profileData = abi.encode(p);
        c.builder = builder;
        c.salt = salt;
        c.kind = keccak256(abi.encode(uint8(1), bytes32(0), kindData));
        c.profile = keccak256(abi.encode(uint8(3), bytes32(0), profileData));
        c.params = new bytes[](parts.length);
        c.releases = new bytes32[](parts.length);
        c.kernels = new bytes32[](parts.length);
        for (uint256 i; i < parts.length; ++i) {
            c.params[i] = parts[i].params;
        }
        uint256 back = vm.activeFork();
        uint32[3] memory ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 k; k < 3; ++k) {
            bool reached;
            for (uint256 i; i < parts.length; ++i) {
                if (parts[i].domain == ds[k]) reached = true;
            }
            if (!reached || !hasFork[ds[k]]) continue;
            vm.selectFork(forkOf[ds[k]]);
            bytes32 kernelId = _list(2, KernelLine.LINE, abi.encode(uint32(1), kernel, kernel.codehash));
            for (uint256 i; i < parts.length; ++i) {
                if (parts[i].domain == ds[k]) c.kernels[i] = kernelId;
            }
            _list(1, bytes32(0), kindData);
            _list(3, bytes32(0), profileData);
            _listReleases(parts, c, ds[k]);
        }
        vm.selectFork(back);
    }

    /// Release 1 of each member on chain `d` listed on the selected fork, its id named in `c`.
    function _listReleases(Part[] memory parts, StrategyConfig memory c, uint32 d) internal {
        for (uint256 i; i < parts.length; ++i) {
            if (parts[i].domain != d) continue;
            address logic = logicOf[parts[i].memberType];
            c.releases[i] = _list(2, Builder(builder).lineOf(c.kind, i), abi.encode(RELEASE, logic, logic.codehash));
        }
    }

    /// Lists an entry on the selected fork's registry unless it exists already; its id either way.
    function _list(uint8 category, bytes32 line, bytes memory data) internal returns (bytes32 id) {
        id = keccak256(abi.encode(category, line, data));
        if (Registry(registry).entry(id).listedAt != 0) return id;
        vm.prank(ADMIN);
        Registry(registry).list(category, line, data);
    }

    // ── creating ─────────────────────────────────────────────────────────────────────────────────────

    /// `who`'s creation run of `c`: run 1 in `GROUP`, naming every leg of its kind (as the selected fork's
    /// registry lists it) in order on its chain at generation 0, with an hour's deadline.
    function _createRun(StrategyConfig memory c, address who) internal view returns (OwnerMessages.Run memory r) {
        KindMember[] memory km = abi.decode(Registry(registry).entry(c.kind).data, (KindMember[]));
        bytes32 h = keccak256(abi.encode(c));
        r.members = new OwnerMessages.RunMember[](km.length - 1);
        for (uint256 i = 1; i < km.length; ++i) {
            r.members[i - 1] = OwnerMessages.RunMember(km[i].chainId, Builder(builder).memberAddress(who, h, i), 0);
        }
        r.runEpoch = 1;
        r.group = GROUP;
        r.deadline = vm.getBlockTimestamp() + 1 hours;
    }

    /// Key `pk`'s signature of `c`'s creation with its run `r`.
    function _createSig(StrategyConfig memory c, OwnerMessages.Run memory r, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 q, bytes32 s) = vm.sign(pk, this.createDigest(keccak256(abi.encode(c)), r));
        return abi.encodePacked(q, s, v);
    }

    /// A creation's digest, hashed in a frame of its own.
    function createDigest(bytes32 configHash, OwnerMessages.Run calldata r) external pure returns (bytes32) {
        return OwnerSig.digest(OwnerMessages.hashCreate(configHash, r));
    }

    /// The owner's one `create` of `c` on the selected (Ethereum) fork, funded with `amount` of the real
    /// USDC given to its wallet, its run 1 in group `GROUP` signed, from an approval.
    function _create(StrategyConfig memory c, uint256 amount) internal returns (address hub) {
        address o = OWNER();
        deal(Chains.USDC_ETHEREUM, o, IERC20(Chains.USDC_ETHEREUM).balanceOf(o) + amount, true);
        vm.prank(o);
        IERC20(Chains.USDC_ETHEREUM).approve(builder, amount);
        OwnerMessages.Run memory r = _createRun(c, o);
        bytes memory sig = _createSig(c, r, KEY_A);
        vm.prank(o);
        hub = Builder(builder).create(c, amount, r, Permit(0, 0, 0, 0), sig);
    }

    /// Anyone's `createRemote` of each of the owner's `c`'s members on the selected fork, one call a
    /// member, in the kind's order; the members made.
    function _createRemote(StrategyConfig memory c) internal returns (address[] memory made) {
        KindMember[] memory km = abi.decode(Registry(registry).entry(c.kind).data, (KindMember[]));
        uint256 n;
        for (uint256 i = 1; i < km.length; ++i) {
            if (km[i].chainId == block.chainid) ++n;
        }
        made = new address[](n);
        n = 0;
        for (uint256 i = 1; i < km.length; ++i) {
            if (km[i].chainId != block.chainid) continue;
            vm.prank(STRANGER);
            made[n++] = Builder(builder).createRemote(OWNER(), c, i);
        }
    }

    /// The owner's creation run of `c`, signed as its Create, relayed by a stranger to `leg` on the
    /// selected fork, as the owner's own relay would after the leg's creation.
    function _recordCreateRun(StrategyConfig memory c, address leg) internal {
        OwnerMessages.Run memory r = _createRun(c, OWNER());
        bytes memory sig = _createSig(c, r, KEY_A);
        vm.prank(STRANGER);
        LegOwner(leg).recordRun(r, keccak256(abi.encode(c)), sig);
    }

    /// The owner's wallet, given `amount` of the real USDC, adds it to `hub` in group `GROUP`.
    function _fund(address hub, uint256 amount) internal {
        address o = OWNER();
        deal(Chains.USDC_ETHEREUM, o, IERC20(Chains.USDC_ETHEREUM).balanceOf(o) + amount, true);
        vm.prank(o);
        IERC20(Chains.USDC_ETHEREUM).approve(hub, amount);
        vm.prank(o);
        IAddCapital(hub).addCapital(amount, GROUP);
    }

    /// Member `i`'s address of the owner's `c`, the same on every chain.
    function _memberOf(StrategyConfig memory c, uint256 i) internal view returns (address) {
        return Builder(builder).memberAddress(OWNER(), keccak256(abi.encode(c)), i);
    }

    // ── reads ────────────────────────────────────────────────────────────────────────────────────────

    function _usdc(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function _control(address m) internal view returns (uint64 runEpoch, bool revoked, bool unwinding) {
        (runEpoch,,, revoked, unwinding,,) = IForkControl(m).control();
    }
}
