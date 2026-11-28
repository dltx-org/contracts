// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {GasBar} from "./GasBar.sol";
import {HyperCoreWorld} from "./HyperCoreWorld.sol";
import {MockERC20, MockTransmitter} from "../mocks/Mocks.sol";
import {Builder} from "../../src/builder/Builder.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {MemberState} from "../../src/MemberState.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {StrategyMessages, LegReport} from "../../src/lib/StrategyMessages.sol";
import {
    Assets,
    Holding,
    MAX_MEMBERS,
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

/*
 * The gas bar's layouts: strategies of five members, the hub on Ethereum, Arbitrum or HyperEVM with 0 to
 * 4 legs beside it and the rest remote, each leg of the type its chain hosts (an AAVE V3 leg on Ethereum
 * and Arbitrum, the Hyperliquid leg on HyperEVM). A hub on HyperEVM has its remote legs on Arbitrum and
 * Ethereum in turn; a hub elsewhere has its remote legs on HyperEVM, so HyperEVM's creation and legs
 * carry the most. Every capped read spends its whole allowance (`GasBar`'s hogs over the registry and
 * every leg logic) and CoreWriter runs the real one's code. Circle, AAVE, Uniswap, the price feeds and
 * HyperCore's precompiles are this world's mocks: every figure is a MOCK's, named `mock_`.
 */
abstract contract GasLayoutWorld is HyperCoreWorld, GasBar {
    uint256 internal constant CAPITAL = 10_000e6;

    Hub internal hubArbitrum;
    Hub internal hubHyperEvm;

    /// One layout made: its configuration, its members, its creation's run and signature.
    struct Layout {
        uint32 hubDomain;
        uint8 beside;
        StrategyConfig c;
        address[] members;
        uint32[] domains;
        OwnerMessages.Run run;
        bytes sig;
        string tag;
    }

    function setUp() public virtual override {
        super.setUp();
        on(Domains.ARBITRUM);
        hubArbitrum = _hubLogic(USDC_ARBITRUM, address(seqFeed));
        on(Domains.HYPEREVM);
        hubHyperEvm = _hubLogic(USDC_HYPEREVM, address(0));
        on(Domains.ETHEREUM);
        _realCoreWriter();
        MockTransmitter(TRANSMITTER).setMetered(true);
        _hogRegistry(address(reg));
        _hogLeg(address(hcImpl));
        _hogLeg(address(eth.impl));
        _hogLeg(address(arbm.impl));
    }

    function _hubLogic(address usdc, address sequencer) internal returns (Hub) {
        HubFee f = new HubFee(usdc);
        HubUnwind u = new HubUnwind(usdc);
        HubOwner o = new HubOwner(usdc);
        HubValue v = new HubValue(usdc, sequencer);
        return new Hub(
            usdc,
            address(f),
            address(f).codehash,
            address(u),
            address(u).codehash,
            address(o),
            address(o).codehash,
            address(v),
            address(v).codehash
        );
    }

    // ── describing ───────────────────────────────────────────────────────────────────────────────────

    function _usdcOf(uint32 d) internal pure returns (address) {
        if (d == Domains.ETHEREUM) return USDC_ETHEREUM;
        if (d == Domains.ARBITRUM) return USDC_ARBITRUM;
        return USDC_HYPEREVM;
    }

    function _chainName(uint32 d) internal pure returns (string memory) {
        if (d == Domains.ETHEREUM) return "ethereum";
        if (d == Domains.ARBITRUM) return "arbitrum";
        return "hyperevm";
    }

    /// The domain of leg `i` (1 to 4) of a layout with its hub on `hubD` and `beside` legs beside it.
    function _legDomain(uint32 hubD, uint8 beside, uint256 i) internal pure returns (uint32) {
        if (i <= beside) return hubD;
        if (hubD != Domains.HYPEREVM) return Domains.HYPEREVM;
        return i % 2 == 1 ? Domains.ARBITRUM : Domains.ETHEREUM;
    }

    function _legPart(uint32 d) internal view returns (Part memory) {
        if (d == Domains.ETHEREUM) {
            return part(eth.d.memberType, d, address(eth.impl), legParams(eth));
        }
        if (d == Domains.ARBITRUM) {
            return part(arbm.d.memberType, d, address(arbm.impl), legParams(arbm));
        }
        return part(MemberTypes.HYPERCORE, d, address(hcImpl), hcParamsBytes(hcParams()));
    }

    function _hubPart(uint32 d) internal view returns (Part memory) {
        address logic = d == Domains.ETHEREUM
            ? address(hubImpl)
            : d == Domains.ARBITRUM ? address(hubArbitrum) : address(hubHyperEvm);
        return part(MemberTypes.HUB, d, logic, _hubParams());
    }

    /// The layout's members, the hub first.
    function _parts(uint32 hubD, uint8 beside) internal view returns (Part[] memory p) {
        p = new Part[](MAX_MEMBERS);
        p[0] = _hubPart(hubD);
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            p[i] = _legPart(_legDomain(hubD, beside, i));
        }
    }

    /// An ETH profile with one section per member type the layout holds.
    function _profileOf(Part[] memory p) internal view returns (Profile memory pr) {
        bool[3] memory has;
        for (uint256 i = 1; i < p.length; ++i) {
            if (p[i].domain == Domains.ETHEREUM) has[0] = true;
            else if (p[i].domain == Domains.ARBITRUM) has[1] = true;
            else has[2] = true;
        }
        uint256 n = (has[0] ? 1 : 0) + (has[1] ? 1 : 0) + (has[2] ? 1 : 0);
        pr.underlying = bytes32("ETH");
        pr.pins[0] = PricePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd), address(0), ETH_MAX_AGE);
        pr.sections = new Section[](n);
        uint256 j;
        if (has[0]) pr.sections[j++] = Section(eth.d.memberType, Assets.ETH, abi.encode(sectionOf(eth, 30)));
        if (has[1]) pr.sections[j++] = Section(arbm.d.memberType, Assets.ETH, abi.encode(sectionOf(arbm, 30)));
        if (has[2]) {
            pr.sections[j++] = Section(MemberTypes.HYPERCORE, Profiles.assetOf(hcSection().perpCoin), abi.encode(hcSection()));
        }
    }

    /// The layout's tag in the snapshot's names: its hub's chain and how many legs are beside it.
    function _tag(uint32 hubD, uint8 beside) internal pure returns (string memory) {
        return string.concat("hub_", _chainName(hubD), "_", vm.toString(uint256(beside)), "_beside");
    }

    /// A figure named for the chain the world is on, the call and the layout.
    function _name(Layout memory l, string memory call) internal view returns (string memory) {
        return string.concat("mock_", _chainName(domain), "_", call, "_", l.tag);
    }

    // ── creating, measured ───────────────────────────────────────────────────────────────────────────

    /// The layout listed and made as an owner makes it, each creation measured: anyone's `createRemote`
    /// of each remote member, then the owner's `create` on the hub's chain funded with `CAPITAL`, then the
    /// creation's run relayed to each remote leg (the first on each chain measured), and the READYs.
    function _make(uint32 hubD, uint8 beside) internal returns (Layout memory l) {
        Part[] memory p = _parts(hubD, beside);
        l.hubDomain = hubD;
        l.beside = beside;
        l.tag = _tag(hubD, beside);
        l.c = _list(p, _profileOf(p), bytes32(++made), RELEASE);
        l.members = _addresses(l.c, MAX_MEMBERS);
        l.domains = new uint32[](MAX_MEMBERS);
        for (uint256 i; i < MAX_MEMBERS; ++i) {
            l.domains[i] = p[i].domain;
        }
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] == hubD) continue;
            on(l.domains[i]);
            _need(
                "bar",
                _name(l, string.concat("create_remote_", vm.toString(i))),
                STRANGER,
                address(builder),
                abi.encodeCall(Builder.createRemote, (OWNER, l.c, i)),
                0
            );
            // a Hyperliquid leg whose perp can't be read is not created
            _readsRefusedFailClosed("create_remote", MemberState.BadProfile.selector);
        }
        on(hubD);
        MockERC20 token = MockERC20(_usdcOf(hubD));
        token.mint(OWNER, CAPITAL);
        vm.prank(OWNER);
        token.approve(address(builder), CAPITAL);
        l.run = _createRun(l.c, OWNER, GROUP);
        l.sig = _createSig(l.c, l.run, OWNER_PK);
        _need(
            "bar",
            _name(l, "create"),
            OWNER,
            address(builder),
            abi.encodeCall(Builder.create, (l.c, CAPITAL, l.run, Permit(0, 0, 0, 0), l.sig)),
            0
        );
        bytes32 h = keccak256(abi.encode(l.c));
        bool[3] memory measured;
        for (uint256 i = 1; i < MAX_MEMBERS; ++i) {
            if (l.domains[i] == hubD) continue;
            on(l.domains[i]);
            bytes memory data = abi.encodeCall(LegOwner.recordRun, (l.run, h, l.sig));
            uint256 slot = l.domains[i] == Domains.ETHEREUM ? 0 : l.domains[i] == Domains.ARBITRUM ? 1 : 2;
            if (measured[slot]) {
                vm.prank(STRANGER);
                LegOwner(l.members[i]).recordRun(l.run, h, l.sig);
            } else {
                _need("bar", _name(l, "record_run"), STRANGER, l.members[i], data, 0);
                _readsRefusedFailClosed("record_run", MemberState.RunNotAdmitted.selector);
                measured[slot] = true;
            }
        }
        on(hubD);
        relayAll();
    }

    // ── reports at MAX_HOLDINGS ──────────────────────────────────────────────────────────────────────

    /// What a forged report says of its leg's standing.
    struct Standing {
        bool stopped; // revoked and unwinding
        bool settled;
        uint256 owed;
    }

    /// A report from remote leg `i` of `l` at `MAX_HOLDINGS` holdings, its sequence number `seq`, observed
    /// at `observedAt`, as the leg would send it: queued on Circle from the leg's chain to the hub,
    /// finalized. It counts as received what the hub sent it (nothing in flight), holds ETH and USD, and
    /// states `st`. Returns its outbox item.
    function _sendReport(Layout memory l, uint256 i, uint64 seq, uint64 observedAt, Standing memory st)
        internal
        returns (uint256 item)
    {
        LegReport memory r;
        r.seq = seq;
        r.observedAt = observedAt;
        r.observationBlock = uint64(vm.getBlockNumber());
        r.lastMoveBlock = 1;
        r.holdings = new Holding[](16);
        for (uint256 j; j < 16; ++j) {
            r.holdings[j] = Holding(j % 2 == 0 ? Assets.ETH : Assets.USD, int256(1e6 + j));
        }
        (uint256[MAX_MEMBERS - 1] memory sentTo,,) = Hub(l.members[0]).counters();
        r.receivedFrom[0] = sentTo[i - 1];
        r.status.runEpoch = 1;
        (r.status.revoked, r.status.unwinding) = (st.stopped, st.stopped && !st.settled);
        (r.status.settled, r.status.owed) = (st.settled, st.owed);
        uint32 back = domain;
        on(l.domains[i]);
        vm.prank(l.members[i]);
        MockTransmitter(TRANSMITTER).sendMessage(
            l.hubDomain, bytes32(uint256(uint160(l.members[0]))), bytes32(0), 2000, StrategyMessages.report(RELEASE, r)
        );
        item = MockTransmitter(TRANSMITTER).itemCount() - 1;
        on(back);
    }

    /// Circle's delivery of outbox item `item` on its destination chain by a stranger, measured as `call`.
    function _deliver(Layout memory l, uint256 item, string memory call) internal {
        uint32 back = domain;
        on(MockTransmitter(TRANSMITTER).item(item).destinationDomain);
        _need("bar", _name(l, call), STRANGER, TRANSMITTER, abi.encodeCall(MockTransmitter.relay, (item)), 0);
        _readsRefusedGoOn(call);
        on(back);
    }
}
