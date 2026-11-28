// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains, lossInWindow} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ForkAaveEthereumWorld} from "./fixtures/ForkAaveEthereumWorld.sol";
import {AaveV3Leg} from "../src/AaveV3Leg.sol";
import {AaveDeployment, AaveV3LegState} from "../src/AaveV3LegState.sol";
import {AaveV3LegMarket} from "../src/AaveV3LegMarket.sol";
import {Hub} from "../src/Hub.sol";
import {MemberState} from "../src/MemberState.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IAaveLegUnwind} from "../src/interfaces/IAaveLeg.sol";
import {IHubUnwind} from "../src/interfaces/IHub.sol";
import {IAaveOracle, IAavePool, IERC20} from "../src/interfaces/Protocols.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {OwnerMessages} from "../src/lib/OwnerMessages.sol";
import {PriceSource, PriceSourcePin} from "../src/lib/PriceSource.sol";
import {AaveSection, Assets, MemberTypes, Permit, Profile, StrategyConfig} from "../src/Types.sol";

interface IPeggedRead {
    function ASSET_TO_PEG() external view returns (address);
    function PEG_TO_BASE() external view returns (address);
    function latestAnswer() external view returns (int256);
}

interface IRoundsRead {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function getRoundData(uint80 id) external view returns (uint80, int256, uint256, uint256, uint80);
    function description() external view returns (string memory);
}

interface IOracleSource {
    function getSourceOfAsset(address asset) external view returns (address);
}

/// The library's reads, called from outside so that a test sees each reason.
contract RoundReader {
    function roundAt(address feed, uint256 t, uint80 hint, uint256 maxAge)
        external
        view
        returns (bool, uint256, bytes4)
    {
        return PriceSource.roundAt(feed, t, hint, maxAge);
    }

    function priceAt(PriceSourcePin memory pin, uint256 t, uint80[] memory hints)
        external
        view
        returns (bool, uint256, bytes4)
    {
        return PriceSource.priceAt(pin, t, hints);
    }
}

/*
 * WBTC ON ETHEREUM (runs with MAINNET_RPC_URL), at block 26,401,734, where AAVE V3 Ethereum and Spark each
 * price WBTC through a pegged adapter (WBTC / BTC × BTC / USD) that answers no round: the leg dates that
 * source by its two Chainlink components, the rate within 25 h and the market's own BTC / USD within the
 * deployment's 70 minutes, and their product must be the oracle's price within 1 bp; the profile names
 * the two feeds in order. Each market's WBTC section is accepted by its leg at the creation; the hub beside the
 * leg on that profile, its pool set the Uniswap V3 WBTC / USDC 0.30 % pool alone; USDC sent, WBTC bought
 * and supplied, USDC borrowed, a sale of WBTC within the bound and one beyond it refused, a repay with
 * collateral; each component stale (refused, at its own age), the adapter's answer off its components
 * (refused), an adapter naming the feeds reversed or another BTC / USD (refused); a stale component or an
 * answer off its components stalling the repay with collateral and the unwind's priced parts, never
 * selling collateral; the components' rounds dated by `getRoundData`, as the hub values a holding at an
 * instant.
 */
abstract contract ForkWbtcWorld is ForkAaveEthereumWorld {
    uint256 internal constant WBTC_BLOCK = 26_401_734;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant WBTC_BTC = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
    address internal constant AAVE_BTC_USD = 0xb41E773f507F7a7EA890b1afB7d2b660c30C8B0A;
    address internal constant SPARK_BTC_USD = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
    /// Uniswap V3 WBTC / USDC 0.30 % on Ethereum (the 0.05 % pool held 3.3 BTC: out of every set).
    address internal constant POOL_WBTC = 0x99ac8cA7087fA4A2A1FB6357269965A2014ABc35;
    uint256 internal constant RATE_AGE = 25 hours;
    uint256 internal constant BASE_AGE = 70 minutes;

    bool internal live;
    address internal hub;
    address internal leg;
    RoundReader internal reader;

    /// The market's own BTC / USD, the adapter's base.
    function _btcUsd() internal pure virtual returns (address);

    /// The market's pool.
    function _market() internal pure virtual returns (address);

    function _ethereumBlock() internal view override returns (uint256) {
        return vm.envOr("ETHEREUM_FORK_BLOCK", WBTC_BLOCK);
    }

    function _longAsset() internal pure override returns (address) {
        return WBTC;
    }

    function _longPool() internal pure override returns (address) {
        return POOL_WBTC;
    }

    function _longSection() internal pure override returns (AaveSection memory) {
        return Chains.wbtcEthereum(_longAToken(), _btcUsd());
    }

    function setUp() public {
        live = _open(Domains.ETHEREUM);
        if (!live) return;
        (hub, leg) = _besideStrategy(7);
        reader = new RoundReader();
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_wbtc_theSourceIsItsTwoComponents() public onFork {
        address source = _source();
        assertEq(IPeggedRead(source).ASSET_TO_PEG(), WBTC_BTC, "the rate, shared by both markets");
        assertEq(IPeggedRead(source).PEG_TO_BASE(), _btcUsd(), "the market's own BTC / USD");
        (bool rounds,) = source.staticcall(abi.encodeCall(IRoundsRead.latestRoundData, ()));
        assertFalse(rounds, "the adapter answers no round");
        assertEq(IRoundsRead(WBTC_BTC).description(), "WBTC / BTC");
        assertEq(IRoundsRead(_btcUsd()).description(), "BTC / USD");
        (, int256 rate,,,) = IRoundsRead(WBTC_BTC).latestRoundData();
        (, int256 base,,,) = IRoundsRead(_btcUsd()).latestRoundData();
        assertEq(uint256(rate) * uint256(base) / 1e8, _oracle().getAssetPrice(WBTC), "exactly the oracle's price");
    }

    /// The market's WBTC section against it: the aToken its pool lists, WBTC's order against USDC
    /// (token0), its decimals, no rate feed (the price carries the discount), the floor at the
    /// deployment's cap; the profile's holdings (WBTC long, BTC short) and the hub's BTC pins, those of the
    /// Arbitrum BTC profile; its leg accepted it at the creation, live.
    function test_wbtc_theProfileMatchesItsMarket() public onFork {
        AaveSection memory s = _longSection();
        assertEq(IAavePool(_market()).getReserveData(WBTC).aTokenAddress, s.aAsset, "the pool's aToken");
        assertTrue(s.assetIsToken0 && WBTC < USDC_E, "WBTC is token0");
        assertEq(s.assetDecimals, 8);
        assertEq(s.rateFeed, address(0));
        assertEq(s.assetToPeg, IPeggedRead(_source()).ASSET_TO_PEG(), "the source's rate, named by the profile");
        assertEq(s.pegToBase, IPeggedRead(_source()).PEG_TO_BASE(), "the source's BTC / USD, named by the profile");
        assertEq(s.minBoundBp, Chains.MAX_BOUND_ETHEREUM_BP);
        Profile memory p = _longProfile();
        assertEq(p.sections[0].holding, Assets.WBTC);
        assertEq(p.sections[1].holding, Assets.BTC);
        assertEq(keccak256(abi.encode(p.pins)), keccak256(abi.encode(Chains.btcPins())), "the hub's pins");
        assertEq(Kernel(payable(leg)).logic(), legImpl(), "the leg made on the section at the creation");
    }

    function test_wbtc_buySupplyBorrowAndSellWithinTheBound() public onFork {
        vm.prank(key());
        Hub(hub).send(0, 5_000e6, false, 0);

        address vDebt = IAavePool(_market()).getReserveData(USDC_E).variableDebtTokenAddress;
        vm.startPrank(key());
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        uint256 bought = IERC20(WBTC).balanceOf(leg);
        assertGt(bought, 0);
        AaveV3Leg(payable(leg)).supply(bought);
        IAaveLegUnwind(leg).borrow(2_000e6);
        AaveV3LegMarket(leg).swap(0, false, 2_000e6, 0);
        uint256 more = IERC20(WBTC).balanceOf(leg);
        // a sale of WBTC within the bound
        uint256 out = AaveV3LegMarket(leg).swap(0, true, more / 2, 0);
        assertGt(out, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WBTC).balanceOf(leg));
        vm.stopPrank();
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), 2_000e6, 2);
        assertLt(lossInWindow(leg), 7_000e8 / 100, "within the 1 % budget");

        IAaveOracle o = _oracle();
        uint256 maxColl = 1_000e6 * o.getAssetPrice(USDC_E) * 1e8 * 10_100 / (o.getAssetPrice(WBTC) * 1e6 * 10_000);
        (,,,,, uint256 hf) = IAavePool(_market()).getUserAccountData(leg);
        vm.prank(key());
        AaveV3LegMarket(leg).repayWithCollateral(0, 1_000e6, maxColl);
        assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), 1_000e6, 2);
        (,,,,, uint256 hfAfter) = IAavePool(_market()).getUserAccountData(leg);
        assertGt(hfAfter, hf);

        // 50 BTC would move the pool about 10 %: beyond the bound
        deal(WBTC, leg, 50e8);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.SwapShort.selector);
        AaveV3LegMarket(leg).swap(0, true, 50e8, 0);
    }

    /// The rate's own age: accepted at exactly 25 h, refused a second past it, whatever BTC / USD says.
    function test_wbtc_aStaleRateIsRefused() public onFork {
        _fund();
        _aged(WBTC_BTC, RATE_AGE);
        vm.prank(key());
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
        _aged(WBTC_BTC, RATE_AGE + 1);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
    }

    /// BTC / USD's own age: accepted at exactly 70 minutes, refused a second past it, though the rate's
    /// 25 h would still pass it.
    function test_wbtc_aStaleBaseIsRefused() public onFork {
        _fund();
        _aged(_btcUsd(), BASE_AGE);
        vm.prank(key());
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
        _aged(_btcUsd(), BASE_AGE + 1);
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
    }

    /// An adapter whose answer is not its components' (here 2 bp above, though within the owner's 1 %
    /// bound) is no source the leg can date: refused; 0.5 bp off is within the fixed 1 bp.
    function test_wbtc_anAnswerOffItsComponentsIsRefused() public onFork {
        _fund();
        address source = _source();
        int256 answer = IPeggedRead(source).latestAnswer();
        vm.mockCall(source, abi.encodeCall(IPeggedRead.latestAnswer, ()), abi.encode(answer * 20_001 / 20_000));
        vm.prank(key());
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
        vm.mockCall(source, abi.encodeCall(IPeggedRead.latestAnswer, ()), abi.encode(answer * 10_002 / 10_000));
        vm.prank(key());
        vm.expectRevert(AaveV3LegState.StalePrice.selector);
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
    }

    /// The profile names the market's two feeds in order: an adapter naming them reversed, or naming
    /// another BTC / USD (the other market's, fresh and nearly the same price), is refused, by the key's
    /// sale and by a new strategy's creation on the profile alike.
    function test_wbtc_anAdapterNamingOtherFeedsIsRefused() public onFork {
        _fund();
        address source = _source();
        address otherBtcUsd = _btcUsd() == AAVE_BTC_USD ? SPARK_BTC_USD : AAVE_BTC_USD;
        address[2][2] memory named = [[_btcUsd(), WBTC_BTC], [WBTC_BTC, otherBtcUsd]];
        for (uint256 i; i < 2; ++i) {
            vm.mockCall(source, abi.encodeCall(IPeggedRead.ASSET_TO_PEG, ()), abi.encode(named[i][0]));
            vm.mockCall(source, abi.encodeCall(IPeggedRead.PEG_TO_BASE, ()), abi.encode(named[i][1]));
            vm.prank(key());
            vm.expectRevert(AaveV3LegState.StalePrice.selector);
            AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
            _createRefused(_besideConfig(70 + i), MemberState.BadProfile.selector);
        }
        vm.clearMockedCalls();
        vm.prank(key());
        AaveV3LegMarket(leg).swap(0, false, 100e6, 0);
    }

    /// A stale USD component, or an answer 2 bp off its components' product, stalls the key's repay with
    /// collateral (`StalePrice`, no collateral sold) and, once the owner stops, the priced parts of the
    /// unwind anyone drives (3 and 4, logged `StalePrice`, no collateral sold), while its repay from the
    /// leg's own USDC still runs.
    function test_wbtc_aStaleOrMismatchedSourceStallsTheRepayAndTheUnwind() public onFork {
        _lever();
        address vDebt = IAavePool(_market()).getReserveData(USDC_E).variableDebtTokenAddress;
        address aWbtc = _longAToken();
        for (uint256 fault; fault < 2; ++fault) {
            uint256 snap = vm.snapshotState();
            if (fault == 0) {
                _aged(_btcUsd(), BASE_AGE + 1);
            } else {
                address source = _source();
                int256 answer = IPeggedRead(source).latestAnswer();
                vm.mockCall(source, abi.encodeCall(IPeggedRead.latestAnswer, ()), abi.encode(answer * 10_002 / 10_000));
            }
            uint256 collateral = IERC20(aWbtc).balanceOf(leg);
            uint256 debt = IERC20(vDebt).balanceOf(leg);
            vm.prank(key());
            vm.expectRevert(AaveV3LegState.StalePrice.selector);
            AaveV3LegMarket(leg).repayWithCollateral(0, 1_000e6, collateral);
            assertEq(IERC20(aWbtc).balanceOf(leg), collateral, "no collateral sold");

            vm.prank(OWNER());
            _ownerStop(hub);
            vm.recordLogs();
            vm.prank(STRANGER);
            IAaveLegUnwind(leg).unwindStep(0, 0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes memory stale = abi.encodeWithSelector(AaveV3LegState.StalePrice.selector);
            assertEq(_reason(logs, 3), stale, "the repay with collateral waits");
            assertEq(_reason(logs, 4), stale, "its fallback sale waits");
            assertEq(_reason(logs, 1).length, 0, "the repay from the leg's own USDC ran");
            assertApproxEqAbs(IERC20(vDebt).balanceOf(leg), debt - 500e6, 2, "500 USDC repaid");
            assertEq(IERC20(aWbtc).balanceOf(leg), collateral, "no collateral sold");
            vm.revertToState(snap);
        }
    }

    /// The hub's 5,000 USDC, its creation's, to the leg, bought into WBTC and supplied; 2,000 USDC
    /// borrowed, 1,500 of it bought into WBTC and supplied, 500 left at the leg.
    function _lever() internal {
        vm.startPrank(key());
        Hub(hub).send(0, 5_000e6, false, 0);
        AaveV3LegMarket(leg).swap(0, false, 5_000e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WBTC).balanceOf(leg));
        IAaveLegUnwind(leg).borrow(2_000e6);
        AaveV3LegMarket(leg).swap(0, false, 1_500e6, 0);
        AaveV3Leg(payable(leg)).supply(IERC20(WBTC).balanceOf(leg));
        vm.stopPrank();
    }

    /// Part `p`'s logged failure reason in `logs`; empty when it did not fail.
    function _reason(Vm.Log[] memory logs, uint8 p) internal view returns (bytes memory) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != leg || logs[i].topics[0] != AaveV3LegState.UnwindPartFailed.selector) continue;
            (uint8 part, bytes memory r) = abi.decode(logs[i].data, (uint8, bytes));
            if (part == p) return r;
        }
        return "";
    }

    /// Each component's rounds by `getRoundData`: the latest round is the one in effect now, the one
    /// before it in effect only before the latest's `updatedAt`; the hub's WBTC pin values the holding at
    /// an instant from one hint per component.
    function test_wbtc_theComponentsRoundsDateAnInstant() public onFork {
        uint256 t = block.timestamp;
        address[2] memory feeds = [WBTC_BTC, _btcUsd()];
        for (uint256 i; i < 2; ++i) {
            (uint80 id, int256 answer,, uint256 updatedAt,) = IRoundsRead(feeds[i]).latestRoundData();
            (uint80 again, int256 answerAgain,, uint256 updatedAgain,) = IRoundsRead(feeds[i]).getRoundData(id);
            assertEq(again, id);
            assertEq(answerAgain, answer);
            assertEq(updatedAgain, updatedAt);
            (bool ok, uint256 price,) = reader.roundAt(feeds[i], t, id, RATE_AGE);
            assertTrue(ok, "the latest round now");
            assertEq(price, uint256(answer) * 1e10);
            (ok,,) = reader.roundAt(feeds[i], t, id - 1, RATE_AGE);
            assertFalse(ok, "the round before is no longer in effect");
            (,,, uint256 before,) = IRoundsRead(feeds[i]).getRoundData(id - 1);
            assertLt(before, updatedAt);
            (ok,,) = reader.roundAt(feeds[i], updatedAt - 1, id - 1, RATE_AGE);
            assertTrue(ok, "the round before, just before the latest");
        }
        Profile memory p = _longProfile();
        PriceSourcePin memory pin = PriceSourcePin(
            p.pins[1].asset, p.pins[1].kind, p.pins[1].feed, p.pins[1].baseFeed, p.pins[1].maxAge
        );
        uint80[] memory hints = new uint80[](2);
        (hints[0],,,,) = IRoundsRead(pin.feed).latestRoundData();
        (hints[1],,,,) = IRoundsRead(pin.baseFeed).latestRoundData();
        (bool valued, uint256 wbtc,) = reader.priceAt(pin, t, hints);
        assertTrue(valued);
        (, int256 rate,,,) = IRoundsRead(pin.feed).latestRoundData();
        (, int256 base,,,) = IRoundsRead(pin.baseFeed).latestRoundData();
        assertEq(wbtc, uint256(rate) * 1e10 * uint256(base) * 1e10 / 1e18);
    }

    /// 1,000 USDC on the leg, sent by the hub from its creation's capital.
    function _fund() internal {
        vm.prank(key());
        Hub(hub).send(0, 1_000e6, false, 0);
    }

    /// The owner's `create` of `c`, funded and signed as any, refused with `reason`.
    function _createRefused(StrategyConfig memory c, bytes4 reason) internal {
        deal(USDC_E, OWNER(), CAPITAL, true);
        vm.prank(OWNER());
        IERC20(USDC_E).approve(builder, CAPITAL);
        OwnerMessages.Run memory r = _createRun(c, OWNER());
        bytes memory sig = _createSig(c, r, KEY_A);
        vm.prank(OWNER());
        vm.expectRevert(reason);
        Builder(builder).create(c, CAPITAL, r, Permit(0, 0, 0, 0), sig);
    }

    /// `feed`'s latest round as it is, but updated `age` seconds ago (the adapter reads only its answer).
    function _aged(address feed, uint256 age) internal {
        (uint80 id, int256 answer,,, uint80 answeredIn) = IRoundsRead(feed).latestRoundData();
        uint256 updatedAt = block.timestamp - age;
        vm.mockCall(feed, abi.encodeCall(IRoundsRead.latestRoundData, ()), abi.encode(id, answer, updatedAt, updatedAt, answeredIn));
    }

    function _source() internal view returns (address) {
        return IOracleSource(address(_oracle())).getSourceOfAsset(WBTC);
    }

    function _oracle() internal view returns (IAaveOracle) {
        (bool ok, bytes memory p) = _market().staticcall(abi.encodeWithSignature("ADDRESSES_PROVIDER()"));
        require(ok);
        (bool ok2, bytes memory o) = abi.decode(p, (address)).staticcall(abi.encodeWithSignature("getPriceOracle()"));
        require(ok2);
        return IAaveOracle(abi.decode(o, (address)));
    }
}

/// On AAVE V3 Ethereum (member type 4): aEthWBTC, BTC / USD `0xb41E…8B0A`.
/// forge-config: default.evm_version = "cancun"
contract ForkWbtcAaveEthereumTest is ForkWbtcWorld {
    function _btcUsd() internal pure override returns (address) {
        return 0xb41E773f507F7a7EA890b1afB7d2b660c30C8B0A;
    }

    function _market() internal pure override returns (address) {
        return Chains.AAVE_ETHEREUM;
    }

    function _longAToken() internal pure override returns (address) {
        return 0x5Ee5bf7ae06D1Be5997A1A72006FE6C607eC6DE8;
    }
}

/// On Spark (member type 5): spWBTC, BTC / USD `0xF403…E88c`; Spark lends no WBTC, which the long never
/// borrows.
/// forge-config: default.evm_version = "cancun"
contract ForkWbtcSparkTest is ForkWbtcWorld {
    function legType() internal pure override returns (uint8) {
        return MemberTypes.SPARK_ETHEREUM;
    }

    function _legDeployment() internal view override returns (AaveDeployment memory) {
        return Chains.sparkEthereum(_receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM));
    }

    function _btcUsd() internal pure override returns (address) {
        return 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;
    }

    function _market() internal pure override returns (address) {
        return Chains.SPARK_ETHEREUM;
    }

    function _longAToken() internal pure override returns (address) {
        return 0x4197ba364AE6698015AE5c1468f54087602715b2;
    }
}
