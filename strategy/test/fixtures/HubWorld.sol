// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {ContractsWorld} from "./ContractsWorld.sol";
import {TestTypedLeg} from "./TestLeg.sol";
import {MockERC20, MockTokenMessenger, MockTransmitter} from "../mocks/Mocks.sol";
import {MockAggregator} from "../mocks/MockAggregator.sol";
import {Hub} from "../../src/Hub.sol";
import {HubFee} from "../../src/HubFee.sol";
import {HubOwner} from "../../src/HubOwner.sol";
import {HubUnwind} from "../../src/HubUnwind.sol";
import {HubValue} from "../../src/HubValue.sol";
import {HubFeeStore, HubState} from "../../src/HubState.sol";
import {ControlStore, MemberState, MemberStore, TransferStore} from "../../src/MemberState.sol";
import {IHubOwner as IHubOwnerModule, IHubUnwind, IHubValue} from "../../src/interfaces/IHub.sol";
import {ILeg} from "../../src/interfaces/IMember.sol";
import {PriceSource} from "../../src/lib/PriceSource.sol";
import {LegStatus, StrategyMessages} from "../../src/lib/StrategyMessages.sol";
import {
    Assets, Holding, HubParams, MemberTypes, PricePin, Profile, Profiles, Section, StopBy, StrategyConfig
} from "../../src/Types.sol";

/// What the owner calls at its hub, beside the hub's own functions: the owner and unwind modules' too.
interface IHubOwner is IHubOwnerModule {
    function settled() external view returns (bool);
    function members() external view returns (address[] memory);
}

/*
 * The hub's test world: the real hub on Ethereum, created by the builder behind the kernel, with its real
 * fee module, legs on Arbitrum (link 0) and HyperEVM (link 1) and a leg on the hub's chain (link 2), each
 * a test leg with a settable status and positions. The profile prices ETH by a Chainlink double. The hub
 * runs its real fee and unwind modules.
 */

/// A leg with a readable status, a status that can fail, reports of a chosen number of holdings, and an
/// ETH and a USD position of its own: `trade` its counted market call, `liquidate` a third party's move.
contract WorldLeg is TestTypedLeg {
    /// How `status()` answers: 0 its status, 1 a revert, 2 it burns all the gas it is given, 3 four
    /// words only.
    uint8 public statusMode;
    uint8 public extraHoldings;
    int256 public ethPosition; // 18 decimals
    int256 public usdPosition; // 18 decimals, beside its USDC

    constructor(address usdc, uint8 memberType) TestTypedLeg(usdc, memberType) {}

    function setStatusMode(uint8 mode) external {
        statusMode = mode;
    }

    /// `owed()` reverts while set: a debt reading the hub cannot take.
    bool public owedUnreadable;

    function setOwedUnreadable(bool on) external {
        owedUnreadable = on;
    }

    function owed() external view override returns (uint256) {
        if (owedUnreadable) revert BadMessage();
        return _owedNet();
    }

    function setExtraHoldings(uint8 n) external {
        extraHoldings = n;
    }

    /// A market call: counted.
    function trade(int256 eth18, int256 usd18) external counted {
        ethPosition += eth18;
        usdPosition += usd18;
    }

    /// What no call of the leg does (a liquidation by a third party): not counted.
    function liquidate(int256 eth18) external {
        ethPosition += eth18;
    }

    /// The block of its latest move between its chain and its venue.
    function setLastMove(uint64 b) external {
        TransferStore.get().lastMoveBlock = b;
    }

    /// How `holdings()` answers: 0 its reading, 1 one word only, 2 its count of operations beyond
    /// `uint64`, 3 its ETH quantity (its second holding) at `type(int256).min`, 4 it burns all the gas
    /// it is given, 5 200 kB of zeros.
    uint8 public holdingsMode;

    function setHoldingsMode(uint8 mode) external {
        holdingsMode = mode;
    }

    function holdings()
        external
        view
        returns (Holding[] memory h, uint256[4] memory sent, uint256[4] memory received, uint64, uint64, uint64)
    {
        TransferStore.TransferLayout storage y = TransferStore.get();
        uint64 observed;
        uint64 lastMove;
        (h, observed, lastMove) = _holdings();
        bytes memory b = abi.encode(h, y.sentTo, y.receivedFrom, observed, lastMove, y.opCount);
        uint8 mode = holdingsMode;
        if (mode == 1) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 0x20)
            }
        }
        if (mode == 4) {
            uint256 x;
            while (true) {
                x = uint256(keccak256(abi.encode(x)));
            }
        }
        if (mode == 5) {
            assembly ("memory-safe") {
                return(0, 200000)
            }
        }
        if (mode == 2) _setWord(b, 11, uint256(type(uint64).max) + 1);
        if (mode == 3) _setWord(b, 16, uint256(type(int256).min));
        assembly ("memory-safe") {
            return(add(b, 0x20), mload(b))
        }
    }

    function _setWord(bytes memory b, uint256 i, uint256 x) internal pure {
        assembly ("memory-safe") {
            mstore(add(b, add(0x20, mul(i, 0x20))), x)
        }
    }

    function status() external view override returns (LegStatus memory) {
        uint8 mode = statusMode;
        if (mode == 1) revert BadMessage();
        if (mode == 2) {
            uint256 x;
            while (true) {
                x = uint256(keccak256(abi.encode(x)));
            }
        }
        if (mode == 3) {
            // four of its six words, the fourth saying settled
            assembly ("memory-safe") {
                let p := mload(0x40)
                mstore(p, 1)
                mstore(add(p, 0x20), 0)
                mstore(add(p, 0x40), 0)
                mstore(add(p, 0x60), 1)
                return(p, 0x80)
            }
        }
        return _status();
    }

    function _holdings() internal view override returns (Holding[] memory h, uint64 observationBlock, uint64 lastMove) {
        uint256 eth = ethPosition != 0 ? 1 : 0;
        h = new Holding[](1 + eth + uint256(extraHoldings));
        h[0] = Holding(Assets.USD, int256(_usdcHeld()) * 1e12 + usdPosition);
        if (eth != 0) h[1] = Holding(Assets.ETH, ethPosition);
        for (uint256 i = 1 + eth; i < h.length; ++i) {
            h[i] = Holding(keccak256(abi.encode(i)), int256(i));
        }
        return (h, uint64(block.number), TransferStore.get().lastMoveBlock);
    }
}

abstract contract HubWorld is ContractsWorld {
    /// The ETH / USD feed's freshness in the profile.
    uint32 internal constant ETH_MAX_AGE = 1 hours;

    MockAggregator internal ethUsd; // 8 decimals, phase 1
    uint64 internal ethRounds;
    HubFee internal feeModule;
    HubUnwind internal unwindModule;
    HubOwner internal ownerModule;
    HubValue internal valueModule;
    Hub internal hubImpl;
    /// The strategy's configuration, and its profile's registry entry id.
    StrategyConfig internal config;
    bytes32 internal PROFILE;
    WorldLeg internal impl0;
    WorldLeg internal impl3;
    WorldLeg internal impl19;

    Hub internal hub; // on 0: links leg3 (3), leg19 (19), leg0 (0)
    WorldLeg internal leg3; // on 3: links hub, leg19, leg0
    WorldLeg internal leg19; // on 19: links hub, leg3, leg0
    WorldLeg internal leg0; // on 0: links hub, leg3, leg19

    /// Burns already minted at their destination, by the messenger's burn index.
    mapping(uint256 => bool) internal minted;

    function setUp() public virtual override {
        super.setUp();
        ethUsd = new MockAggregator(8);
        _ethPrice(2_500e8);
        on(Domains.ETHEREUM);
        feeModule = new HubFee(USDC_ETHEREUM);
        unwindModule = new HubUnwind(USDC_ETHEREUM);
        ownerModule = new HubOwner(USDC_ETHEREUM);
        valueModule = new HubValue(USDC_ETHEREUM, address(0));
        hubImpl = _hubImpl();
        impl0 = new WorldLeg(USDC_ETHEREUM, MemberTypes.AAVE_V3_ETHEREUM);
        on(Domains.ARBITRUM);
        impl3 = new WorldLeg(USDC_ARBITRUM, MemberTypes.AAVE_V3_ARBITRUM);
        on(Domains.HYPEREVM);
        impl19 = new WorldLeg(USDC_HYPEREVM, MemberTypes.HYPERCORE);
        on(Domains.ETHEREUM);

        _rebuild("strategy");
    }

    /// The world's strategy, created anew with salt `salt` on the world's logics (the hub's `hubImpl`):
    /// every READY delivered, every leg empty and settled.
    function _rebuild(bytes32 salt) internal {
        Part[] memory parts = _parts();
        Profile memory p = profile(ETH_MAX_AGE);
        PROFILE = Profiles.entryId(abi.encode(p));
        config = _list(parts, p, salt, RELEASE);
        address[] memory m = _create(parts, config);
        (hub, leg3, leg19, leg0) = (Hub(m[0]), WorldLeg(m[1]), WorldLeg(m[2]), WorldLeg(m[3]));
        // every READY delivered: each member may send to each
        relayAll();
        // an empty leg is settled
        leg3.setStatus(true, false, 0);
        leg19.setStatus(true, false, 0);
        leg0.setStatus(true, false, 0);
        // the creation's run, its seed paid back, closed now that every leg is settled
        hub.endRun();
    }

    function _emptyAfterCreate(address h) internal override {
        _payBackSeed(h);
    }

    function _hubImpl() internal returns (Hub) {
        bytes32 fh = address(feeModule).codehash;
        bytes32 uh = address(unwindModule).codehash;
        bytes32 oh = address(ownerModule).codehash;
        bytes32 vh = address(valueModule).codehash;
        return new Hub(
            USDC_ETHEREUM, address(feeModule), fh, address(unwindModule), uh, address(ownerModule), oh, address(valueModule), vh
        );
    }

    function hubParams() internal view virtual returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 2_000, false));
    }

    /// The kind: the hub, then legs on Arbitrum, HyperEVM and Ethereum.
    function _parts() internal view returns (Part[] memory p) {
        p = new Part[](4);
        p[0] = part(MemberTypes.HUB, Domains.ETHEREUM, address(hubImpl), hubParams());
        p[1] = part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, address(impl3), "");
        p[2] = part(MemberTypes.HYPERCORE, Domains.HYPEREVM, address(impl19), "");
        p[3] = part(MemberTypes.AAVE_V3_ETHEREUM, Domains.ETHEREUM, address(impl0), "");
    }

    /// An ETH profile: one pin, ETH by the ETH / USD feed within `maxAge`; each leg's section holds ETH.
    function profile(uint32 maxAge) internal view returns (Profile memory p) {
        p.underlying = bytes32("ETH");
        p.pins[0] = PricePin(Assets.ETH, PriceSource.KIND_FEED, address(ethUsd), address(0), maxAge);
        p.sections = new Section[](3);
        p.sections[0] = Section(MemberTypes.AAVE_V3_ARBITRUM, Assets.ETH, "");
        p.sections[1] = Section(MemberTypes.HYPERCORE, Assets.ETH, "");
        p.sections[2] = Section(MemberTypes.AAVE_V3_ETHEREUM, Assets.ETH, "");
    }

    /// A new ETH / USD round now; returns its id.
    function _ethPrice(int256 answer) internal returns (uint80 id) {
        id = ethUsd.id(1, ++ethRounds);
        ethUsd.push(id, answer, block.timestamp);
    }

    // ── driving ──────────────────────────────────────────────────────────────────────────────────────

    function usdc() internal pure returns (MockERC20) {
        return MockERC20(USDC_ETHEREUM);
    }

    /// The owner adds capital to the hub with fresh USDC; a run it starts reaches every leg by the
    /// owner's signed run.
    function _fund(uint256 amount, uint64 group) internal {
        _approveFund(amount);
        vm.prank(OWNER);
        IHubOwner(address(hub)).addCapital(amount, group);
        _relayRun(address(hub));
    }

    /// The owner holds `amount` of fresh USDC and allows the hub to pull it; the world on Ethereum.
    function _approveFund(uint256 amount) internal {
        on(Domains.ETHEREUM);
        usdc().mint(OWNER, amount);
        vm.prank(OWNER);
        usdc().approve(address(hub), amount);
    }

    /// The run's key sends `amount` to link `k`, standard finality.
    function _send(uint8 k, uint256 amount) internal {
        on(Domains.ETHEREUM);
        (, uint64 g,) = hub.runState();
        vm.prank(GROUP_KEY(g));
        hub.send(k, amount, false, 0);
    }

    /// Delivers every queued message (never a burn), including those sent while delivering.
    function _relayMessages() internal {
        MockTransmitter t = MockTransmitter(TRANSMITTER);
        for (uint256 i; i < t.itemCount(); ++i) {
            MockTransmitter.Item memory it = t.item(i);
            if (!it.isBurn && !it.delivered) relayAt(i);
        }
    }

    /// Completes, at `member`'s chain and by `member`, every burn to it not yet minted.
    function _mintAt(address member) internal {
        MockTokenMessenger mm = MockTokenMessenger(MESSENGER);
        uint32 back = domain;
        for (uint256 i; i < mm.burnCount(); ++i) {
            MockTokenMessenger.Burn memory b = mm.burn(i);
            if (minted[i] || address(uint160(uint256(b.mintRecipient))) != member) continue;
            minted[i] = true;
            on(b.destinationDomain);
            bytes memory message = _mintMessage(b, i);
            if (member == address(hub)) IHubUnwind(address(hub)).receiveMint(message, "");
            else WorldLeg(member).receiveMint(message, "");
        }
        on(back);
    }

    /// A CCTP V2 burn message for burn `i`: a 148-byte header, then BurnMessageV2.
    function _mintMessage(MockTokenMessenger.Burn memory b, uint256 i) internal pure returns (bytes memory) {
        return abi.encodePacked(
            abi.encodePacked(
                uint32(1),
                b.sourceDomain,
                b.destinationDomain,
                bytes32(1_000_000 + i),
                _b(MESSENGER),
                _b(MESSENGER),
                b.destinationCaller,
                uint32(1000),
                uint32(1000)
            ),
            abi.encodePacked(
                uint32(1), _b(USDC_ARBITRUM), b.mintRecipient, b.amount, _b(b.from), b.feeExecuted, b.feeExecuted, uint256(0)
            )
        );
    }

    function _b(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// `leg` reports, on its chain; a report from another chain is relayed to the hub.
    function _report(WorldLeg leg) internal {
        uint32 back = domain;
        on(_domainOf(leg));
        leg.report();
        on(back);
        _relayMessages();
    }

    function _domainOf(WorldLeg leg) internal view returns (uint32) {
        if (leg == leg3) return Domains.ARBITRUM;
        if (leg == leg19) return Domains.HYPEREVM;
        return Domains.ETHEREUM;
    }

    // ── reading ──────────────────────────────────────────────────────────────────────────────────────

    function _mark() internal view returns (int256 m) {
        (m,,) = hub.books();
    }

    function _booked() internal view returns (uint256 b) {
        (, b,) = hub.books();
    }

    function _feeOwed() internal view returns (uint256 f) {
        (,, f) = hub.books();
    }

    function _control(address m)
        internal
        view
        returns (uint64 epoch, uint64 group, bool runActive, bool revoked, bool unwinding)
    {
        (epoch, group, runActive, revoked, unwinding,,) = WorldLeg(m).control();
    }

    function _epoch(address m) internal view returns (uint64 e) {
        (e,,,,) = _control(m);
    }

    function _group(address m) internal view returns (uint64 g) {
        (, g,,,) = _control(m);
    }

    function _revoked(address m) internal view returns (bool r) {
        (,,, r,) = _control(m);
    }

    function _unwinding(address m) internal view returns (bool u) {
        (,,,, u) = _control(m);
    }

    /// The hub's fee namespace, word `i`.
    /// The strategy's value as a charge takes it, its reason widened.
    function _valueAt(uint80[] memory r) internal view returns (bool ok, int256 v, bytes32 why) {
        bytes4 w;
        (ok, v, w,) = IHubValue(address(hub)).valuation(r);
        why = bytes32(w);
    }

    function _feeWord(uint256 i) internal view returns (bytes32) {
        return vm.load(address(hub), bytes32(uint256(HubFeeStore.SLOT) + i));
    }

    /// Sets the fees set aside (the fee module's to do; written here directly).
    function _setFeeOwed(uint256 amount) internal {
        vm.store(address(hub), bytes32(uint256(HubFeeStore.SLOT) + 2), bytes32(amount));
    }
}
