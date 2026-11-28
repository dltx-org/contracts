// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {HyperCoreWorld} from "./HyperCoreWorld.sol";
import {Market} from "./AaveWorld.sol";
import {MockPermitERC20, MockTokenMessenger, MockTransmitter} from "../mocks/Mocks.sol";
import {Hub} from "../../src/Hub.sol";
import {Kernel} from "../../src/kernel/Kernel.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {KernelStore} from "../../src/kernel/KernelStore.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {ControlStore} from "../../src/MemberState.sol";
import {HyperliquidLeg} from "../../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../../src/HyperliquidLegMargin.sol";
import {IHubUnwind} from "../../src/interfaces/IHub.sol";
import {IAaveLegUnwind} from "../../src/interfaces/IAaveLeg.sol";
import {IHyperliquidLegUnwind} from "../../src/interfaces/IHyperliquidLeg.sol";
import {
    Assets,
    MemberTypes,
    Permit,
    PricePin,
    Profile,
    Profiles,
    Sides,
    Section,
    StrategyConfig
} from "../../src/Types.sol";
import {PriceSource} from "../../src/lib/PriceSource.sol";

/// Any member's Circle mint and report.
interface IDrillMember {
    function receiveMint(bytes calldata message, bytes calldata attestation) external;
    function report() external;
    function control()
        external
        view
        returns (uint64 runEpoch, uint64 group, bool runActive, bool revoked, bool unwinding, uint64, uint64);
}

/*
 * A logic version that takes the member: every ordinary call, and its Stop, write the kernel's owner.
 * Its upgrade hook does nothing and it reports the member's run and count of stops as the member does,
 * so it can be listed and applied like any release.
 */
contract HostileLogic {
    address internal constant THIEF = address(0x7417EF);

    function kernelUpgraded(uint32) external {}

    function kernelStopState() external view returns (uint64, uint64) {
        ControlStore.ControlLayout storage c = ControlStore.get();
        return (c.runEpoch, c.stopCount);
    }

    function kernelStop() external {
        KernelStore.get().owner = THIEF;
    }

    fallback() external payable {
        KernelStore.get().owner = THIEF;
    }
}

/*
 * The drills' world: the contracts as they are built (one kernel, one builder, a registry per chain) with the
 * real hub, AAVE V3 legs and Hyperliquid leg on mocked venues, Ethereum's USDC with its permit. Three
 * kinds, each listed afresh per strategy on its own salt:
 *   0 `K_ARBITRUM`: the hub, an AAVE long on Arbitrum, a Hyperliquid short on HyperEVM (three chains);
 *   1 `K_ETHEREUM`: the hub, an AAVE long beside it on Ethereum, a Hyperliquid short on HyperEVM;
 *   2 `K_HOME`:     the hub and an AAVE long beside it, Ethereum only.
 * Circle's messages and burns are delivered in send order by `_relay`, each burn's mint completed by
 * its recipient's own `receiveMint`, so every member counts what arrives.
 */
abstract contract DrillWorld is HyperCoreWorld {
    uint8 internal constant K_ARBITRUM = 0;
    uint8 internal constant K_ETHEREUM = 1;
    uint8 internal constant K_HOME = 2;
    uint64 internal constant HYPE = 150;
    uint32 internal constant HYPE_PERP = 159;
    uint64 internal constant HYPE_RESERVE = 20_000;
    uint256 internal constant SIG_LIFE = 3 days;

    /// Each hub's configuration and kind.
    mapping(address => bytes) internal configOf;
    mapping(address => uint8) internal kindOfHub;
    /// Every hub made, in order.
    address[] internal hubs;
    /// Circle burns whose mint was completed.
    mapping(uint256 => bool) internal completed;

    function setUp() public virtual override {
        super.setUp();
        vm.etch(USDC_ETHEREUM, type(MockPermitERC20).runtimeCode);
        core.setOracle(HYPE_PERP, 400_000, 2); // HYPE priced, for the short's spot readings
        reg.setFeeAddress(FEES);
        on(Domains.ETHEREUM);
    }

    // ── the kinds ────────────────────────────────────────────────────────────────────────────────────

    function _parts(uint8 k) internal view returns (Part[] memory parts) {
        parts = new Part[](k == K_HOME ? 2 : 3);
        parts[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), _hubParams());
        Market storage m = k == K_ARBITRUM ? arbm : eth;
        parts[1] = part(m.d.memberType, m.domain, address(m.impl), legParams(m));
        if (k != K_HOME) {
            parts[2] =
                part(MemberTypes.HYPERCORE, Domains.HYPEREVM, address(hcImpl), hcParamsBytes(hcParams()));
        }
    }

    /// ETH, priced by the ETH / USD pin: the long's WETH section, and the short's ETH perp section.
    function _profileOf(uint8 k) internal view returns (Profile memory p) {
        Market storage m = k == K_ARBITRUM ? arbm : eth;
        p.underlying = bytes32("ETH");
        p.pins[0] = PricePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd), address(0), ETH_MAX_AGE);
        p.sections = new Section[](k == K_HOME ? 1 : 2);
        p.sections[0] = Section(m.d.memberType, Assets.ETH, abi.encode(sectionOf(m, 30)));
        if (k != K_HOME) {
            p.sections[1] =
                Section(MemberTypes.HYPERCORE, Profiles.assetOf(hcSection().perpCoin), abi.encode(hcSection()));
        }
    }

    /// A configuration of kind `k` on a salt of its own, its kind, profile and releases listed.
    function _listed(uint8 k) internal returns (StrategyConfig memory) {
        return _list(_parts(k), _profileOf(k), bytes32(++made), RELEASE);
    }

    // ── creating ─────────────────────────────────────────────────────────────────────────────────────

    /// The owner creates a strategy of kind `k` funded with `amount` in `group`, from an approval: the
    /// hub and its Ethereum leg, run 1 started and the owner's run recorded at the Ethereum leg. The legs
    /// on other chains wait for `_createRemote`, which relays them the run too.
    function _create(uint8 k, uint256 amount, uint64 group) internal returns (Hub) {
        StrategyConfig memory c = _listed(k);
        on(Domains.ETHEREUM);
        _usdc().mint(OWNER, amount);
        vm.prank(OWNER);
        _usdc().approve(address(builder), amount);
        return _createFrom(k, c, amount, group, Permit(0, 0, 0, 0));
    }

    /// The owner's one `create` transaction for `c`, with `p` (no permit: deadline 0), its run 1 in
    /// `group` signed: the builder relays that run to every leg beside the hub.
    function _createFrom(uint8 k, StrategyConfig memory c, uint256 amount, uint64 group, Permit memory p)
        internal
        returns (Hub h)
    {
        on(Domains.ETHEREUM);
        OwnerMessages.Run memory r = _createRun(c, OWNER, group);
        bytes memory sig = _createSig(c, r, OWNER_PK);
        vm.prank(OWNER);
        h = Hub(builder.create(c, amount, r, p, sig));
        _remember(address(h), k, c);
    }

    function _remember(address hub, uint8 k, StrategyConfig memory c) internal {
        configOf[hub] = abi.encode(c);
        kindOfHub[hub] = k;
        hubs.push(hub);
    }

    function _configOf(address hub) internal view returns (StrategyConfig memory) {
        return abi.decode(configOf[hub], (StrategyConfig));
    }

    /// The owner's USDC permit to the builder for `value`.
    function _permit(uint256 value) internal view returns (Permit memory p) {
        MockPermitERC20 u = MockPermitERC20(USDC_ETHEREUM);
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        bytes32 h = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                OWNER,
                address(builder),
                value,
                u.nonces(OWNER),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(OWNER_PK, keccak256(abi.encodePacked("\x19\x01", u.DOMAIN_SEPARATOR(), h)));
        p = Permit(deadline, v, r, s);
    }

    /// A stranger creates the strategy's members on every other chain of its kind; the owner's run is
    /// then relayed to them by anyone.
    function _createRemote(address hub) internal {
        StrategyConfig memory c = _configOf(hub);
        uint32 back = domain;
        uint32[2] memory ds = [Domains.ARBITRUM, Domains.HYPEREVM];
        for (uint256 i; i < 2; ++i) {
            if (ds[i] == Domains.ARBITRUM && kindOfHub[hub] != K_ARBITRUM) continue;
            if (ds[i] == Domains.HYPEREVM && kindOfHub[hub] == K_HOME) continue;
            _createOn(ds[i], c);
        }
        on(back);
        _relayRun(hub);
    }

    // ── Circle ───────────────────────────────────────────────────────────────────────────────────────

    /// Delivers every queued message, and completes every burn's mint at its recipient, in send order,
    /// those sent meanwhile included; nothing while Circle is blocked. The world ends on Ethereum.
    function _relay() internal {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        if (!t.paused()) {
            for (uint256 i; i < t.itemCount(); ++i) {
                MockTransmitter.Item memory it = t.item(i);
                if (!it.isBurn) {
                    if (!it.delivered) relayAt(i);
                } else if (!completed[it.index]) {
                    completed[it.index] = true;
                    _complete(it.index);
                }
            }
        }
        on(Domains.ETHEREUM);
    }

    function _complete(uint256 i) internal {
        MockTokenMessenger.Burn memory b = MockTokenMessenger(MESSENGER).burn(i);
        on(b.destinationDomain);
        bytes32 m = bytes32(uint256(uint160(MESSENGER)));
        bytes memory message = abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                b.sourceDomain,
                b.destinationDomain,
                bytes32(3_000_000 + i),
                m,
                m,
                b.destinationCaller,
                uint32(2000),
                uint32(2000)
            ),
            abi.encodePacked(
                uint32(1),
                bytes32(uint256(uint160(b.burnToken))),
                b.mintRecipient,
                b.amount,
                bytes32(uint256(uint160(b.from))),
                b.feeExecuted,
                b.feeExecuted,
                uint256(0)
            )
        );
        vm.prank(STRANGER);
        IDrillMember(address(uint160(uint256(b.mintRecipient)))).receiveMint(message, "");
    }

    // ── the members ──────────────────────────────────────────────────────────────────────────────────

    /// The hub's legs: the long (link 0) and the short (link 1, none for `K_HOME`).
    function _legs(address hub) internal view returns (address long, address short) {
        address[] memory m = Hub(hub).members();
        long = m[1];
        if (m.length > 2) short = m[2];
    }

    /// The chain of the hub's link `k`.
    function _domainOf(address hub, uint8 k) internal view returns (uint32) {
        if (k == 1) return Domains.HYPEREVM;
        return kindOfHub[hub] == K_ARBITRUM ? Domains.ARBITRUM : Domains.ETHEREUM;
    }

    function _control(address m, uint32 d) internal returns (uint64 run, uint64 group, bool revoked, bool unwinding) {
        uint32 back = domain;
        on(d);
        (run, group,, revoked, unwinding,,) = IDrillMember(m).control();
        on(back);
    }

    function _k(address m) internal pure returns (Kernel) {
        return Kernel(payable(m));
    }

    function _usdc() internal pure returns (MockPermitERC20) {
        return MockPermitERC20(USDC_ETHEREUM);
    }

    // ── a run ────────────────────────────────────────────────────────────────────────────────────────

    /// The run's key sends `toLong` to the long and `toShort` to the short, which puts it all into its
    /// HyperCore margin.
    function _open(address hub, uint256 toLong, uint256 toShort) internal {
        on(Domains.ETHEREUM);
        (, uint64 g,) = Hub(hub).runState();
        vm.startPrank(GROUP_KEY(g));
        if (toLong > 0) Hub(hub).send(0, toLong, false, 0);
        if (toShort > 0) Hub(hub).send(1, toShort, false, 0);
        vm.stopPrank();
        _relay();
        if (toShort == 0) return;
        (, address short) = _legs(hub);
        on(Domains.HYPEREVM);
        vm.prank(GROUP_KEY(g));
        HyperliquidLegMargin(payable(short)).toMargin(toShort);
        _usdcH().burn(CDW, toShort); // HyperCore credits it: the account's value, withdrawable
        core.setMargin(0, short, int64(uint64(toShort)), 0, 0);
        core.setWithdrawable(short, uint64(toShort));
        core.setSpot(short, HYPE, HYPE_RESERVE);
        on(Domains.ETHEREUM);
    }

    // ── the owner's Stop ─────────────────────────────────────────────────────────────────────────────

    /// The owner's one signed Stop naming `members` on chains `chainIds`, each at its recorded run, its
    /// count of stops and its owner generation now.
    function _signStop(address[] memory members, uint256[] memory chainIds)
        internal
        view
        returns (KernelMessages.Stop memory st, bytes memory sig)
    {
        st.items = new KernelMessages.StopItem[](members.length);
        for (uint256 i; i < members.length; ++i) {
            (uint64 run,,,,,, uint64 stops) = MemberBase(members[i]).control();
            st.items[i] = KernelMessages.StopItem(chainIds[i], members[i], run, stops, _k(members[i]).generation());
        }
        st.deadline = vm.getBlockTimestamp() + SIG_LIFE;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(KernelMessages.hash(st)));
        sig = abi.encodePacked(r, s, v);
    }

    /// The owner's one signed Stop for `hubs_`, relayed by a stranger at each hub.
    function _ownerStops(address[] memory hubs_) internal returns (KernelMessages.Stop memory st, bytes memory sig) {
        uint256[] memory chainIds = new uint256[](hubs_.length);
        for (uint256 i; i < hubs_.length; ++i) {
            chainIds[i] = 1;
        }
        (st, sig) = _signStop(hubs_, chainIds);
        on(Domains.ETHEREUM);
        for (uint256 i; i < hubs_.length; ++i) {
            vm.prank(STRANGER);
            _k(hubs_[i]).ownerStopSigned(st, sig);
        }
    }

    function _one(address a) internal pure returns (address[] memory x) {
        x = new address[](1);
        x[0] = a;
    }

    // ── upgrades ─────────────────────────────────────────────────────────────────────────────────────

    uint8 internal constant HUB_FIRST = 0;
    uint8 internal constant REMOTE_FIRST = 1;
    uint8 internal constant INTERLEAVED = 2;

    /// Release `number` listed on every line of every strategy made (each line's own logic again), one
    /// signed `Upgrade` envelope naming every member, relayed by a stranger to each member on its chain in
    /// `order`: the hubs first, the remote legs first, or one remote leg, a hub, the other remote legs, the
    /// other hubs. Each member moves when the envelope reaches it, and no other with it. After each move
    /// every strategy's legs report and the hub stores each report.
    function _upgradeAll(uint32 number, uint8 order) internal {
        (address[] memory ms, uint32[] memory ds) = _allMembers();
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](ms.length);
        for (uint256 i; i < ms.length; ++i) {
            on(ds[i]);
            bytes32 id = _registryNewest(ms[i], ds[i], number);
            u.items[i] = KernelMessages.UpgradeItem(chainIdOf(ds[i]), ms[i], 1, id, _k(ms[i]).generation(), _k(ms[i]).nonce());
        }
        u.deadline = vm.getBlockTimestamp() + SIG_LIFE;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(KernelMessages.hash(u)));
        uint256[] memory seq = _applyOrder(ms, ds, order);
        for (uint256 i; i < seq.length; ++i) {
            on(ds[seq[i]]);
            vm.prank(STRANGER);
            _k(ms[seq[i]]).upgradeSigned(u, abi.encodePacked(r, s, v));
            assertEq(_k(ms[seq[i]]).number(), number, "the member moved");
            _reportsLand();
        }
        on(Domains.ETHEREUM);
    }

    /// The release numbered `number` on member `m`'s line, listed now with the member's own logic.
    function _registryNewest(address m, uint32 d, uint32 number) internal returns (bytes32 id) {
        bytes32 line = _k(m).line();
        address logic = _k(m).logic();
        id = _list(registryOf[d], 2, line, abi.encode(number, logic, logic.codehash));
        on(d);
    }

    /// Every member of every hub made, hubs first then legs, and each one's chain.
    function _allMembers() internal view returns (address[] memory ms, uint32[] memory ds) {
        uint256 n;
        for (uint256 h; h < hubs.length; ++h) {
            n += Hub(hubs[h]).members().length;
        }
        ms = new address[](n);
        ds = new uint32[](n);
        uint256 j;
        for (uint256 h; h < hubs.length; ++h) {
            address[] memory m = Hub(hubs[h]).members();
            for (uint256 i; i < m.length; ++i) {
                (ms[j], ds[j]) = (m[i], i == 0 ? Domains.ETHEREUM : _domainOf(hubs[h], uint8(i - 1)));
                ++j;
            }
        }
    }

    /// The apply order's member indices.
    function _applyOrder(address[] memory, uint32[] memory ds, uint8 order)
        internal
        pure
        returns (uint256[] memory seq)
    {
        seq = new uint256[](ds.length);
        uint256 j;
        if (order == HUB_FIRST || order == REMOTE_FIRST) {
            bool home = order == HUB_FIRST;
            for (uint256 pass; pass < 2; ++pass) {
                for (uint256 i; i < ds.length; ++i) {
                    if ((ds[i] == Domains.ETHEREUM) == home) seq[j++] = i;
                }
                home = !home;
            }
            return seq;
        }
        // interleaved: a remote leg, then a member on Ethereum, alternately (the other side once one runs out)
        bool[] memory used = new bool[](ds.length);
        for (bool remote = true; j < ds.length; remote = !remote) {
            uint256 pick = _nextUnused(ds, used, remote);
            if (pick == type(uint256).max) pick = _nextUnused(ds, used, !remote);
            (used[pick], seq[j++]) = (true, pick);
        }
    }

    function _nextUnused(uint32[] memory ds, bool[] memory used, bool remote) internal pure returns (uint256) {
        for (uint256 i; i < ds.length; ++i) {
            if (!used[i] && (ds[i] != Domains.ETHEREUM) == remote) return i;
        }
        return type(uint256).max;
    }

    /// Every strategy's legs report (the run's key, while it runs) and each hub stores the report.
    function _reportsLand() internal {
        uint32 back = domain;
        for (uint256 h; h < hubs.length; ++h) {
            Hub hub = Hub(hubs[h]);
            address[] memory m = hub.members();
            (, uint64 g,) = hub.runState();
            for (uint8 k; k + 1 < m.length; ++k) {
                uint64 before = hub.reportOf(k).seq;
                on(_domainOf(address(hub), k));
                vm.prank(GROUP_KEY(g));
                IDrillMember(m[k + 1]).report();
                _relay();
                assertEq(hub.reportOf(k).seq, before + 1, "the hub stores the leg's report");
            }
        }
        on(back);
    }

    // ── the unwind ───────────────────────────────────────────────────────────────────────────────────

    /// Anyone drives the long's unwind one step, on its chain.
    function _longStep(address hub) internal {
        (address long,) = _legs(hub);
        on(_domainOf(hub, 0));
        vm.prank(STRANGER);
        IAaveLegUnwind(long).unwindStep(0, 0);
        on(Domains.ETHEREUM);
    }

    function _hcStep(address leg) internal {
        on(Domains.HYPEREVM);
        vm.roll(vm.getBlockNumber() + 20);
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(leg).unwindStep();
    }

    /// The short's account flat: its margin to spot, spot to HyperEVM, HyperEVM's USDC home, HyperCore
    /// applying each move.
    function _shortHome(address hub) internal {
        (, address leg) = _legs(hub);
        if (leg == address(0)) return;
        on(Domains.HYPEREVM);
        uint64 wd = core.withdrawableOf(leg);
        _hcStep(leg); // CoreWriter 7
        core.setMargin(0, leg, 0, 0, 0);
        core.setWithdrawable(leg, 0);
        core.setSpot(leg, 0, core.spot(leg, 0) + wd * 100);
        uint64 spot = core.spot(leg, 0);
        _hcStep(leg); // CoreWriter 13
        core.setSpot(leg, 0, 0);
        _usdcH().mint(leg, uint256(spot) / 100);
        core.setL1Block(core.l1Block() + 50);
        _hcStep(leg); // home
        on(Domains.ETHEREUM);
    }

    /// Every leg's unwind driven home by anyone, the money relayed, each leg's report relayed, then the
    /// hub's step: its settlement to the owner.
    function _unwindAndSettle(address hub) internal {
        _relay();
        _longStep(hub);
        _shortHome(hub);
        _relay();
        address[] memory m = Hub(hub).members();
        for (uint8 k; k + 1 < m.length; ++k) {
            on(_domainOf(hub, k));
            vm.prank(STRANGER);
            IDrillMember(m[k + 1]).report();
        }
        _relay();
        vm.prank(STRANGER);
        IHubUnwind(hub).unwindStep();
    }

    function _unwinding(address hub) internal view returns (bool u) {
        (,,,, u,,) = Hub(hub).control();
    }

    function _revoked(address hub) internal view returns (bool r) {
        (,,, r,,,) = Hub(hub).control();
    }
}
