// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveModules} from "../../src/AaveV3Leg.sol";
import {Domains} from "../Helpers.sol";
import {DrillWorld, IDrillMember} from "../fixtures/DrillWorld.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {Hub} from "../../src/Hub.sol";
import {MemberBase} from "../../src/MemberBase.sol";
import {TransferStore} from "../../src/MemberState.sol";
import {IHubOwner, IHubUnwind} from "../../src/interfaces/IHub.sol";
import {KernelMessages} from "../../src/kernel/KernelMessages.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {LegReport} from "../../src/lib/StrategyMessages.sol";
import {AaveDeployment} from "../../src/AaveV3LegState.sol";
import {Permit, StrategyConfig} from "../../src/Types.sol";

/*
 * The compatibility harness's world: release 1 replayed from `releases/1/`, beside the current build.
 *
 * Release 1 is pinned as each logic's and module's creation code. Its constructor arguments are baked
 * into its runtime code as immutables (the chain's USDC, the venue's addresses, each module's address
 * and code hash), so the world deploys that creation code with its own arguments, encoded here in
 * release 1's constructor shapes, field by field: the result is release 1's code as it would be deployed
 * on the world's chains. The current build's logics (the world's own) are release 2.
 *
 * One strategy of the Arbitrum kind (the hub on Ethereum, an AAVE long on Arbitrum, a Hyperliquid short on
 * HyperEVM, so no member moves with another) is made on release 1 through the builder. Release 2 is listed
 * on each member's line, one signed `Upgrade` names all three, and each member applies it in the order a
 * test chooses. A test may list a mutated release 2 in place of a member's (`r2Hub`, `r2Long`, `r2Short`).
 *
 * Every check's message starts with `compat:`, so a mutation test can tell the harness's own refusal from
 * any other revert.
 */
abstract contract Release1World is DrillWorld {
    uint32 internal constant R1 = 1;
    uint32 internal constant R2 = 2;
    uint64 internal constant G = 3;
    uint256 internal constant FUNDED = 10_000e6;

    /// Release 1's logics, from `releases/1/`.
    address internal r1Hub;
    address internal r1Long;
    address internal r1Short;
    /// Release 2's logic on each line: the current build's, unless a test lists a mutant.
    address internal r2Hub;
    address internal r2Long;
    address internal r2Short;

    /// The strategy, made on release 1.
    Hub internal hub;
    address internal long;
    address internal short;

    function setUp() public virtual override {
        super.setUp();
        _deployRelease1();
        (r2Hub, r2Long, r2Short) = (address(hubImpl), address(arbm.impl), address(hcImpl));
    }

    // ── release 1 ────────────────────────────────────────────────────────────────────────────────────

    /// Release 1's creation code for `name`, with `args` appended, deployed.
    function _deploy(string memory name, bytes memory args) internal returns (address a) {
        string memory path = string.concat(vm.projectRoot(), "/releases/1/", name, ".hex");
        bytes memory code = bytes.concat(vm.parseBytes(vm.trim(vm.readFile(path))), args);
        assembly ("memory-safe") {
            a := create(0, add(code, 0x20), mload(code))
        }
        assertTrue(a != address(0), string.concat("compat: release 1's ", name, " deploys"));
    }

    function _deployRelease1() internal {
        on(Domains.ETHEREUM);
        bytes memory usdc = abi.encode(USDC_ETHEREUM);
        address fee = _deploy("HubFee", usdc);
        address unwind = _deploy("HubUnwind", usdc);
        address owner = _deploy("HubOwner", usdc);
        address value = _deploy("HubValue", abi.encode(USDC_ETHEREUM, address(0)));
        r1Hub = _deploy(
            "Hub",
            abi.encode(
                USDC_ETHEREUM, fee, fee.codehash, unwind, unwind.codehash, owner, owner.codehash, value, value.codehash
            )
        );
        address legOwner_ = _deploy("LegOwner", "");

        on(Domains.ARBITRUM);
        _prices();
        bytes memory d = _deploymentArgs(arbm.d);
        address market = _deploy("AaveV3LegMarket", d);
        address debt = _deploy("AaveV3LegUnwindDebt", d);
        address residue = _deploy("AaveV3LegUnwindResidue", d);
        address readings = _deploy("AaveV3LegReadings", d);
        address rewards_ = _deploy("AaveV3LegRewards", d);
        address lever_ = _deploy("AaveV3LegLever", d);
        bytes memory modules = abi.encode(
            AaveModules(
            market,
            market.codehash,
            debt,
            debt.codehash,
            residue,
            residue.codehash,
            readings,
            readings.codehash,
            rewards_,
            rewards_.codehash,
            legOwner_,
            legOwner_.codehash,
            lever_,
            lever_.codehash
            )
        );
        r1Long = _deploy("AaveV3Leg", bytes.concat(d, modules));

        on(Domains.HYPEREVM);
        bytes memory usdcH = abi.encode(USDC_HYPEREVM);
        address route_ = _deploy("HyperliquidLegRoute", usdcH);
        address hlUnwind = _deploy("HyperliquidLegUnwind", usdcH);
        address margin = _deploy("HyperliquidLegMargin", usdcH);
        r1Short = _deploy(
            "HyperliquidLeg",
            abi.encode(
                USDC_HYPEREVM,
                route_,
                route_.codehash,
                hlUnwind,
                hlUnwind.codehash,
                margin,
                margin.codehash,
                legOwner_,
                legOwner_.codehash
            )
        );
        on(Domains.ETHEREUM);
    }

    /// The AAVE deployment in release 1's constructor shape: its sixteen fields, in order.
    function _deploymentArgs(AaveDeployment memory x) internal pure returns (bytes memory) {
        return bytes.concat(
            abi.encode(x.memberType, x.usdc, x.pool, x.receiver, x.sequencer, x.maxOracleBoundBp),
            abi.encode(x.rewardsController, x.merklDistributor, x.rewardToken, x.aRewardToken, x.rewardPool),
            abi.encode(x.rewardFeed, x.virtualLiquidity, x.usds, x.psm, x.pegToBaseMaxAge)
        );
    }

    // ── the strategy ─────────────────────────────────────────────────────────────────────────────────

    /// The strategy made on release 1 by the owner's one transaction, its remote legs by a stranger; run
    /// 1 in group `G`, the run's key sending 4,000 USDC to each leg, every report landed.
    function _makeOnRelease1() internal {
        Part[] memory parts = _parts(K_ARBITRUM);
        (parts[0].logic, parts[1].logic, parts[2].logic) = (r1Hub, r1Long, r1Short);
        StrategyConfig memory c = _list(parts, _profileOf(K_ARBITRUM), bytes32(++made), R1);
        (uint32 named,,) = abi.decode(registryOf[Domains.ETHEREUM].entry(c.releases[0]).data, (uint32, address, bytes32));
        assertEq(named, R1, "compat: named release 1");
        on(Domains.ETHEREUM);
        _usdc().mint(OWNER, FUNDED);
        vm.prank(OWNER);
        _usdc().approve(address(builder), FUNDED);
        hub = _createFrom(K_ARBITRUM, c, FUNDED, G, Permit(0, 0, 0, 0));
        _createRemote(address(hub));
        _relay();
        (long, short) = _legs(address(hub));
        _assertRelease(R1);
        _open(address(hub), 4_000e6, 4_000e6);
        _land();
        _assertQuiet();
    }

    function _members() internal view returns (address[3] memory ms, uint32[3] memory ds) {
        ms = [address(hub), long, short];
        ds = [Domains.ETHEREUM, Domains.ARBITRUM, Domains.HYPEREVM];
    }

    function _assertRelease(uint32 n) internal {
        (address[3] memory ms, uint32[3] memory ds) = _members();
        for (uint256 i; i < 3; ++i) {
            on(ds[i]);
            assertEq(_k(ms[i]).number(), n, "compat: the member's release");
            (,, uint32 number,,,) = MemberBase(ms[i]).memberInfo();
            assertEq(number, n, "compat: the logic reads the kernel's number");
        }
        on(Domains.ETHEREUM);
    }

    // ── release 2 ────────────────────────────────────────────────────────────────────────────────────

    /// The owner's signed `Upgrade` naming the three members, kept for each to be relayed in turn.
    bytes internal release2Envelope;
    bytes internal release2Sig;

    /// Release 2 listed on each member's line (`r2Hub`, `r2Long`, `r2Short`), and one signed `Upgrade`
    /// naming the three, each at its next nonce.
    function _signRelease2() internal {
        (address[3] memory ms, uint32[3] memory ds) = _members();
        address[3] memory logics = [r2Hub, r2Long, r2Short];
        KernelMessages.Upgrade memory u;
        u.items = new KernelMessages.UpgradeItem[](3);
        for (uint256 i; i < 3; ++i) {
            on(ds[i]);
            bytes memory data = abi.encode(R2, logics[i], logics[i].codehash);
            bytes32 id = _list(registryOf[ds[i]], 2, _k(ms[i]).line(), data);
            u.items[i] = KernelMessages.UpgradeItem(chainIdOf(ds[i]), ms[i], 1, id, _k(ms[i]).generation(), _k(ms[i]).nonce());
        }
        u.deadline = vm.getBlockTimestamp() + SIG_LIFE;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, OwnerSig.digest(KernelMessages.hash(u)));
        release2Envelope = abi.encode(u);
        release2Sig = abi.encodePacked(r, s, v);
        on(Domains.ETHEREUM);
    }

    /// Member `i` (0 the hub, 1 the long, 2 the short) moves to release 2: the signed envelope relayed
    /// there by a stranger.
    function _apply(uint256 i) internal {
        (address[3] memory ms, uint32[3] memory ds) = _members();
        on(ds[i]);
        KernelMessages.Upgrade memory u = abi.decode(release2Envelope, (KernelMessages.Upgrade));
        vm.prank(STRANGER);
        _k(ms[i]).upgradeSigned(u, release2Sig);
        assertEq(_k(ms[i]).number(), R2, "compat: the member on release 2");
        on(Domains.ETHEREUM);
    }

    // ── the books ────────────────────────────────────────────────────────────────────────────────────

    /// What must survive an upgrade: the hub's books, the run at every member, every member's counters
    /// with each of its links.
    struct Books {
        bytes hub;
        bytes run;
        bytes counters;
    }

    function _books() internal returns (Books memory b) {
        on(Domains.ETHEREUM);
        (int256 mark, uint256 booked, uint256 feeOwed) = hub.books();
        b.hub = abi.encode(mark, booked, feeOwed, _usdc().balanceOf(address(hub)));
        (uint64 e, uint64 g, bool active) = hub.runState();
        (uint64 le, uint64 lg, bool lr, bool lu) = _control(long, Domains.ARBITRUM);
        (uint64 se, uint64 sg, bool sr, bool su) = _control(short, Domains.HYPEREVM);
        b.run =
            abi.encode(e, g, active, _revoked(address(hub)), _unwinding(address(hub)), le, lg, lr, lu, se, sg, sr, su);
        b.counters =
            abi.encode(_counters(address(hub), 0), _counters(address(hub), 1), _counters(long, 0), _counters(short, 0));
    }

    function _assertBooks(Books memory want) internal {
        Books memory got = _books();
        assertEq(got.hub, want.hub, "compat: the hub's books");
        assertEq(got.run, want.run, "compat: the run");
        assertEq(got.counters, want.counters, "compat: the counters");
    }

    /// Member `m`'s counters with its link `k`: sent, received, Circle's fees, from its namespace.
    function _counters(address m, uint256 k) internal view returns (uint256[3] memory c) {
        uint256 s = uint256(TransferStore.SLOT);
        c[0] = uint256(vm.load(m, bytes32(s + k)));
        c[1] = uint256(vm.load(m, bytes32(s + 4 + k)));
        c[2] = uint256(vm.load(m, bytes32(s + 8 + k)));
    }

    /// Every leg reports (the run's key while it runs, else a stranger) and the hub stores each report.
    function _land() internal {
        address[2] memory legs = [long, short];
        for (uint8 k; k < 2; ++k) {
            on(Domains.ETHEREUM);
            uint64 before = hub.reportOf(k).seq;
            (, uint64 g, bool active) = hub.runState();
            on(_domainOf(address(hub), k));
            vm.prank(active && !_revoked(address(hub)) ? GROUP_KEY(g) : STRANGER);
            IDrillMember(legs[k]).report();
            _relay();
            assertEq(hub.reportOf(k).seq, before + 1, "compat: the hub stores the leg's report");
        }
    }

    /// Nothing in flight: what each side sent the other reached it, and each report the hub stored says
    /// what its leg counts, in the run the leg records.
    function _assertQuiet() internal {
        address[2] memory legs = [long, short];
        on(Domains.ETHEREUM);
        for (uint8 k; k < 2; ++k) {
            uint256[3] memory h = _counters(address(hub), k);
            uint256[3] memory l = _counters(legs[k], 0);
            assertEq(h[0], l[1], "compat: the hub's sends reached the leg");
            assertEq(l[0], h[1], "compat: the leg's sends reached the hub");
            (,, LegReport memory r) = abi.decode(hub.reportOf(k).body, (bytes32, uint256, LegReport));
            assertEq(r.sentTo[0], l[0], "compat: the hub's report of the leg's sends");
            assertEq(r.receivedFrom[0], l[1], "compat: the hub's report of the leg's receipts");
            (uint64 e,,,) = _control(legs[k], _domainOf(address(hub), k));
            assertEq(r.status.runEpoch, e, "compat: the hub's report of the leg's run");
        }
    }

    // ── a run ────────────────────────────────────────────────────────────────────────────────────────

    /// The run's key sends `amount` more to link `k`; nothing relayed.
    function _send(uint8 k, uint256 amount) internal {
        on(Domains.ETHEREUM);
        (, uint64 g,) = hub.runState();
        vm.prank(GROUP_KEY(g));
        hub.send(k, amount, false, 0);
    }

    /// The owner stops the strategy at its hub; each leg unwinds and reports, the hub settles and pays
    /// the owner every dollar it put in.
    function _stopAndSettle(uint256 paid) internal {
        on(Domains.ETHEREUM);
        vm.prank(OWNER);
        _ownerStop(address(hub));
        _relay();
        (,, bool lr, bool lu) = _control(long, Domains.ARBITRUM);
        (,, bool sr, bool su) = _control(short, Domains.HYPEREVM);
        assertTrue(lr && lu && sr && su, "compat: the hub's stop reached both legs");
        uint256 before = _usdc().balanceOf(OWNER);
        _unwindAndSettle(address(hub));
        assertTrue(hub.settled(), "compat: the strategy settled");
        assertEq(_usdc().balanceOf(OWNER) - before, paid, "compat: every dollar to the owner's wallet");
        assertEq(_usdc().balanceOf(address(hub)), 0, "compat: nothing left at the hub");
    }

    /// After a settlement: the owner allows execution at the hub and, by signature, at each remote leg,
    /// then adds `amount` in `group`: the next run, the owner's signed run relayed to each leg.
    function _rerun(uint256 amount, uint64 group) internal {
        on(Domains.ETHEREUM);
        _allowHere(address(hub));
        _ownerAllow(long, Domains.ARBITRUM);
        _ownerAllow(short, Domains.HYPEREVM);
        _usdc().mint(OWNER, amount);
        vm.startPrank(OWNER);
        _usdc().approve(address(hub), amount);
        IHubOwner(address(hub)).addCapital(amount, group);
        vm.stopPrank();
        _relay();
        _relayRun(address(hub));
    }

    function _assertRun(uint64 run, uint64 group) internal {
        on(Domains.ETHEREUM);
        (uint64 e, uint64 g, bool active) = hub.runState();
        assertEq(abi.encode(e, g, active), abi.encode(run, group, true), "compat: the hub's run");
        (uint64 le, uint64 lg, bool lr,) = _control(long, Domains.ARBITRUM);
        assertEq(abi.encode(le, lg, lr), abi.encode(run, group, false), "compat: the long's run");
        (uint64 se, uint64 sg, bool sr,) = _control(short, Domains.HYPEREVM);
        assertEq(abi.encode(se, sg, sr), abi.encode(run, group, false), "compat: the short's run");
    }

    function _usdcArb() internal pure returns (MockERC20) {
        return MockERC20(USDC_ARBITRUM);
    }
}
