// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {Domains} from "./Helpers.sol";
import {Chains} from "../script/Chains.sol";
import {ForkWorld, PerpInfoFork} from "./fixtures/ForkWorld.sol";
import {HyperliquidLeg} from "../src/HyperliquidLeg.sol";
import {HyperliquidLegMargin} from "../src/HyperliquidLegMargin.sol";
import {HyperliquidLegRoute} from "../src/HyperliquidLegRoute.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IHyperliquidLegUnwind} from "../src/interfaces/IHyperliquidLeg.sol";
import {Kernel} from "../src/kernel/Kernel.sol";
import {HyperCore} from "../src/lib/HyperCore.sol";
import {KeylessReferral} from "../src/lib/KeylessReferral.sol";
import {CoreState} from "./mocks/Mocks.sol";
import {LegStatus, StrategyMessages} from "../src/lib/StrategyMessages.sol";
import {Registry} from "../src/registry/Registry.sol";
import {Assets, MemberTypes, Profiles, StrategyConfig} from "../src/Types.sol";

interface ICoreDepositWalletFork {
    function token() external view returns (address);
}

interface ITokenFactsFork {
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
}

interface ITransmitterHyper {
    function sendMessage(uint32, bytes32, bytes32, uint32, bytes calldata) external;
}

/*
 * The Hyperliquid leg on a HyperEVM fork: the contracts deployed through the real deterministic deployer, the
 * leg made by anyone's `createRemote`; the REAL CoreWriter (0x3333…3333: its `RawAction` log is what
 * HyperCore executes), Circle's real CoreDepositWallet, USDC and CCTP V2. HyperCore's read precompiles
 * cannot run in an EVM fork: they are etched with `PrecompileStub` over `CoreState`, seeded with the
 * node's own answers when the fork opens (`ForkWorld`), so the leg's creation checks its profile's perp
 * against HyperCore's real coin and size decimals, and the leg's orders are priced at HyperCore's real
 * oracle and mark. Nothing an action does on HyperCore is played back: a test sets the state HyperCore
 * would then show. Version 1's
 * contract-route fork cases, ported: margin in through the CoreDepositWallet, a reduce-only order logged
 * by CoreWriter; and a STOP from the hub on Ethereum through the real transmitter, after which anyone's
 * unwind step closes the short. Skipped when HyperEVM's node does not answer (the public endpoint
 * sometimes refuses an old block: rerun before calling a failure real).
 */
/// forge-config: default.evm_version = "cancun"
contract ForkHyperEvmTest is ForkWorld {
    address internal constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    bytes32 internal constant RAW_ACTION = keccak256("RawAction(address,bytes)");
    // two of the Hyperliquidity Provider's child vaults: live accounts with positions open (HyperCore's reads
    // answer its state now, not the pinned block's)
    address internal constant LIVE_LONG = 0x010461C14e146ac35Fe42271BDC1134EE31C703a;
    address internal constant LIVE_SHORT = 0x31cA8395cF837DE08B24dA3F660E77761DFb974b;

    bool internal live;
    StrategyConfig internal config;
    address internal hub;
    address internal aave;
    address internal hc;
    uint256[] internal readies;

    function setUp() public {
        live = _open(Domains.HYPEREVM);
        if (!live) return;
        config = _config(1);
        (hub, aave, hc) = _membersOf(config);
        _capture();
        address[] memory made = _createRemote(config);
        require(made.length == 1 && made[0] == hc, "the Hyperliquid leg made");
        readies = _pending(Domains.HYPEREVM, type(uint32).max);
        _runFromHub(hub, hc, 1);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    // ── the deployment and HyperEVM's facts ──────────────────────────────────────────────────────────

    /// The leg's logic listed on the strategy's line, and what the fork can prove of the leg's HyperEVM
    /// constants: Circle's USDC, the CoreDepositWallet depositing it, CoreWriter and HYPE's system contract
    /// deployed, USDC's system address a plain address, Circle's domain 19, and the node's perps as the
    /// launch profiles' sections state them.
    function test_hyperevm_theContractsDeployAndTheChainAnswersItsFacts() public onFork {
        address impl = logicOf[MemberTypes.HYPERCORE];
        bytes32 release = Registry(registry).newest(Builder(builder).lineOf(config.kind, 2));
        (, address listed,) = abi.decode(Registry(registry).entry(release).data, (uint32, address, bytes32));
        assertEq(listed, impl, "the leg's line names the logic");
        assertEq(Kernel(payable(hc)).logic(), impl);
        assertEq(ITokenFactsFork(USDC_H).decimals(), 6);
        assertEq(ITokenFactsFork(USDC_H).symbol(), "USDC");
        assertEq(ICoreDepositWalletFork(CORE_DEPOSIT_WALLET).token(), USDC_H, "the deposit wallet's token");
        assertGt(CORE_WRITER.code.length, 0, "CoreWriter is a contract on HyperEVM");
        assertGt(HYPE_SYSTEM.code.length, 0, "HYPE's system contract");
        assertEq(USDC_SYSTEM.code.length, 0, "USDC's system address: an address HyperCore watches");
        assertEq(block.chainid, 999);
        (bool ok, bytes memory d) = TRANSMITTER.staticcall(abi.encodeWithSignature("localDomain()"));
        assertTrue(ok);
        assertEq(abi.decode(d, (uint32)), Domains.HYPEREVM, "Circle's domain 19");
        // the node's perps, as the launch profiles' sections state them (and the stubs play them)
        PerpInfoFork memory btc = _perpInfo(BTC_PERP);
        PerpInfoFork memory eth = _perpInfo(ETH_PERP);
        assertEq(btc.coin, "BTC");
        assertEq(btc.szDecimals, Chains.btcPerp().szDecimals);
        assertEq(eth.coin, "ETH");
        assertEq(eth.szDecimals, Chains.ethPerp().szDecimals);
        (bytes32 coin,) = Profiles.word(eth.coin);
        assertEq(coin, Chains.ethPerp().perpCoin);
        (coin,) = Profiles.word(btc.coin);
        assertEq(coin, Chains.btcPerp().perpCoin);
        assertEq(Chains.ethPerp().perp, ETH_PERP);
        assertEq(Chains.btcPerp().perp, BTC_PERP);
    }

    /// The etched reads answer exactly as HyperCore does: for live accounts, the node's own answers of the
    /// position, margin-summary and spot-balance precompiles, decoded by the leg's own structs and played
    /// into the stub field by field, come back from the stub byte for byte; the perp facts the leg reads
    /// (coin, size decimals, max leverage) are the node's; the prices the world seeded are one word each,
    /// near HyperCore's now.
    function test_hyperevm_theEtchedReadsAnswerAsHyperCoreDoes() public onFork {
        address[2] memory users = [LIVE_LONG, LIVE_SHORT];
        uint32[2] memory perps = [ETH_PERP, BTC_PERP];
        for (uint256 i; i < 2; ++i) {
            for (uint256 j; j < 2; ++j) {
                bytes memory input = abi.encode(users[i], uint16(perps[j]));
                bytes memory real = _nodeCall(0x800, input);
                assertEq(real.length, 160, "five words");
                HyperCore.Position memory p = abi.decode(real, (HyperCore.Position));
                core.setPositionFull(
                    users[i],
                    uint16(perps[j]),
                    CoreState.Position(p.szi, p.entryNtl, p.isolatedRawUsd, p.leverage, p.isIsolated)
                );
                _sameAnswer(0x800, input, real);
            }
            bytes memory mInput = abi.encode(uint32(0), users[i]);
            bytes memory mReal = _nodeCall(0x80f, mInput);
            assertEq(mReal.length, 128, "four words");
            HyperCore.MarginSummary memory m = abi.decode(mReal, (HyperCore.MarginSummary));
            core.setMarginRaw(0, users[i], m.accountValue, m.marginUsed, m.ntlPos, m.rawUsd);
            _sameAnswer(0x80f, mInput, mReal);
            assertGt(m.accountValue, 0);
            assertGt(m.ntlPos, 0, "positions open");
        }
        uint256 open;
        for (uint256 i; i < 2; ++i) {
            for (uint256 j; j < 2; ++j) {
                (int64 szi,,,,) = core.positions(users[i], uint16(perps[j]));
                if (szi != 0) ++open;
            }
        }
        assertGt(open, 0, "at least one live position compared");

        // spot: the deposit wallet's USDC on HyperCore
        bytes memory sInput = abi.encode(CORE_DEPOSIT_WALLET, uint64(0));
        bytes memory sReal = _nodeCall(0x801, sInput);
        assertEq(sReal.length, 96, "three words");
        HyperCore.SpotBalance memory b = abi.decode(sReal, (HyperCore.SpotBalance));
        core.setSpot(CORE_DEPOSIT_WALLET, 0, b.total);
        core.setHold(CORE_DEPOSIT_WALLET, 0, b.hold);
        // the stub answers no entry notional (the leg never reads it): HyperCore's is 0 for this balance
        assertEq(b.entryNtl, 0);
        _sameAnswer(0x801, sInput, sReal);
        assertGt(b.total, 0);

        // the prices and the L1 block the world seeded: HyperCore's reads answer its state NOW, whatever
        // block the call names, so they moved since; one word each, and the seeds near the node's answer
        _nearAnswer(0x807, abi.encode(ETH_PERP), 50);
        _nearAnswer(0x806, abi.encode(ETH_PERP), 50);
        _nearAnswer(0x807, abi.encode(BTC_PERP), 50);
        bytes memory l1 = _nodeCall(0x809, "");
        assertEq(l1.length, 32);
        (, bytes memory seeded) = address(0x809).staticcall("");
        assertGe(abi.decode(l1, (uint64)), abi.decode(seeded, (uint64)), "HyperCore's block only grows");
        for (uint256 j; j < 2; ++j) {
            (bool ok, bytes memory out) = address(0x80a).staticcall(abi.encode(perps[j]));
            assertTrue(ok);
            HyperCore.PerpAssetInfo memory stub = abi.decode(out, (HyperCore.PerpAssetInfo));
            HyperCore.PerpAssetInfo memory real =
                abi.decode(_nodeCall(0x80a, abi.encode(perps[j])), (HyperCore.PerpAssetInfo));
            assertEq(stub.coin, real.coin);
            assertEq(stub.szDecimals, real.szDecimals);
            assertEq(stub.maxLeverage, real.maxLeverage);
        }
    }

    /// One word from both, the stub's within `bp` of the node's.
    function _nearAnswer(uint160 px, bytes memory input, uint256 bp) internal {
        bytes memory real = _nodeCall(px, input);
        (bool ok, bytes memory stub) = address(px).staticcall(input);
        assertTrue(ok);
        assertEq(real.length, 32);
        assertEq(stub.length, 32);
        uint256 r = abi.decode(real, (uint64));
        uint256 x = abi.decode(stub, (uint64));
        assertApproxEqRel(x, r, bp * 1e14, "the seed near HyperCore's price now");
    }

    function _sameAnswer(uint160 px, bytes memory input, bytes memory real) internal view {
        (bool ok, bytes memory stub) = address(px).staticcall(input);
        assertTrue(ok, "the stub answers");
        assertEq(stub, real, "byte for byte as HyperCore answers");
    }

    /// Made by anyone for its owner on its line's release 1, on the ETH perp; its READY to the hub and to
    /// the AAVE leg through Circle's real transmitter, finalized; the hub's RUN recorded.
    function test_hyperevm_aLegIsMadeAndAnnouncesItself() public onFork {
        (address owner,, uint32 number,, address[] memory links, uint32[] memory domains) =
            HyperliquidLeg(payable(hc)).memberInfo();
        assertEq(owner, OWNER());
        assertEq(number, 1);
        assertEq(links.length, 2);
        assertEq(links[0], hub);
        assertEq(links[1], aave);
        assertEq(domains[0], Domains.ETHEREUM);
        assertEq(domains[1], Domains.ARBITRUM);
        (uint32 perp, bytes32 asset, uint8 szd, bytes32 profile) = HyperliquidLeg(payable(hc)).shortPart();
        assertEq(perp, ETH_PERP);
        assertEq(asset, Assets.ETH);
        assertEq(szd, Chains.ethPerp().szDecimals);
        assertEq(profile, PE());
        assertEq(readies.length, 2);
        assertEq(_recipientOf(outbox[readies[0]].message), hub);
        assertEq(_recipientOf(outbox[readies[1]].message), aave);
        for (uint256 i; i < 2; ++i) {
            assertEq(_bodyOf(outbox[readies[i]].message), StrategyMessages.ready(1));
            assertEq(_minFinality(outbox[readies[i]].message), 2000);
        }
        (uint64 epoch,,,,,,) = HyperliquidLeg(payable(hc)).control();
        assertEq(epoch, 1);
    }

    /// The hub's USDC minted here, counted; the run's key puts it into the perp margin through Circle's
    /// real CoreDepositWallet (`deposit(amount, 0)`): the wallet takes it and asks HyperCore, through the
    /// real CoreWriter in its own name, to send the same amount (8 decimals) from its spot to the leg's
    /// DEX 0 (the perp margin), USDC's token 0.
    function test_hyperevm_marginInThroughTheRealCoreDepositWallet() public onFork {
        _mintFromEthereum(hub, hc, 1_000e6);
        assertEq(_usdc(USDC_H, hc), 1_000e6);
        (, uint256[4] memory received,) = HyperliquidLeg(payable(hc)).counters();
        assertEq(received[0], 1_000e6);
        uint256 wallet = _usdc(USDC_H, CORE_DEPOSIT_WALLET);
        _capture();
        vm.prank(key());
        HyperliquidLegMargin(payable(hc)).toMargin(1_000e6);
        Vm.Log[] memory logs = _capture();
        assertEq(_usdc(USDC_H, hc), 0, "into HyperCore");
        assertEq(_usdc(USDC_H, CORE_DEPOSIT_WALLET), wallet + 1_000e6, "held by the deposit wallet");
        uint256 n;
        bool mode;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 2 || logs[i].topics[0] != RAW_ACTION) continue;
            assertEq(logs[i].emitter, CORE_WRITER);
            bytes memory data = abi.decode(logs[i].data, (bytes));
            if (address(uint160(uint256(logs[i].topics[1]))) == hc) {
                // the leg's own action, after the wallet's deposit: its account set to the standard mode
                assertEq(n, 1, "after the deposit");
                assertEq(data, abi.encodePacked(uint8(1), uint24(16), abi.encode(hc, uint8(1))));
                mode = true;
                continue;
            }
            ++n;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), CORE_DEPOSIT_WALLET, "in the wallet's name");
            assertEq(uint8(data[0]), 1);
            assertEq(
                uint24(uint8(data[1])) << 16 | uint24(uint8(data[2])) << 8 | uint24(uint8(data[3])), 13, "sendAsset"
            );
            (address to,, uint32 sourceDex, uint32 destinationDex, uint64 token, uint64 amount) =
                abi.decode(_tail(data), (address, address, uint32, uint32, uint64, uint64));
            assertEq(to, hc);
            assertEq(sourceDex, type(uint32).max, "from the wallet's spot");
            assertEq(destinationDex, 0, "to the leg's perp margin");
            assertEq(token, 0, "USDC");
            assertEq(amount, 1_000e8);
        }
        assertEq(n, 1, "one CoreWriter action of the wallet's");
        assertTrue(mode, "and the leg's standard mode");
    }

    function _tail(bytes memory data) internal pure returns (bytes memory body) {
        body = new bytes(data.length - 4);
        for (uint256 j; j < body.length; ++j) {
            body[j] = data[j + 4];
        }
    }

    /// A reduce-only order on the strategy's perp: the leg calls the REAL CoreWriter, whose `RawAction`
    /// log carries action 1 (a limit order) for the leg: the perp, a buy, the whole short, reduce-only,
    /// IOC, inside the owner's reduce band of HyperCore's real oracle and mark.
    function test_hyperevm_anOrderIsACoreWriterAction() public onFork {
        core.setPosition(hc, uint16(ETH_PERP), -10_000); // 1 ETH short
        core.setMargin(0, hc, 1_000e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        _capture();
        vm.prank(key());
        HyperliquidLegRoute(hc).order(true, 1e8, true, 7);
        (uint32 asset, bool isBuy, uint64 limit, uint64 sz, bool reduceOnly, uint8 tif, uint128 cloid) =
            _onlyOrder(_capture());
        assertEq(asset, ETH_PERP);
        assertTrue(isBuy && reduceOnly);
        assertEq(sz, 1e8);
        assertEq(tif, 3, "IOC");
        assertEq(cloid, 7);
        _withinBand(limit, 15, true);
    }

    /// The keyless referral through the REAL CoreWriter (the owner opted in): one `RawAction` for the leg,
    /// action 9 with the attempt's agent under the reserved name.
    function test_hyperevm_theReferralIsACoreWriterApproval() public onFork {
        core.setExists(hc, true);
        _capture();
        vm.prank(key());
        (uint256 attempt, address agent) = HyperliquidLegMargin(payable(hc)).prepareAndApproveReferral(bytes32(0));
        Vm.Log[] memory logs = _capture();
        assertEq(attempt, 0);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 2 || logs[i].topics[0] != RAW_ACTION) continue;
            ++n;
            assertEq(logs[i].emitter, CORE_WRITER);
            assertEq(address(uint160(uint256(logs[i].topics[1]))), hc, "in the leg's name");
            assertEq(
                abi.decode(logs[i].data, (bytes)),
                abi.encodePacked(uint8(1), uint24(9), abi.encode(agent, "dltx-referral"))
            );
        }
        assertEq(n, 1, "one CoreWriter action");
        (address a, uint64 nonce, uint64 exp, bytes32 s, bytes32 code) =
            HyperliquidLegMargin(payable(hc)).referralAttempt(0);
        assertEq(a, agent);
        assertEq(s, KeylessReferral.sOf(999, hc, 0, bytes32(0)));
        // the code read from the forked registry, and the agent recovered from the action it builds
        assertEq(code, REFERRAL_CODE);
        assertEq(ecrecover(KeylessReferral.digest(code, nonce, exp), 27, KeylessReferral.R, s), agent);
    }

    /// The hub's STOP from Ethereum, fast, through the real transmitter: the leg stops (the key's orders
    /// refused) and anyone's unwind step closes the whole short with one reduce-only IOC through the
    /// real CoreWriter, at the close's band.
    function test_hyperevm_aStopMessageFromEthereumStopsTheLeg() public onFork {
        core.setPosition(hc, uint16(ETH_PERP), -10_000);
        core.setMargin(0, hc, 1_000e6, 150e6, uint64(core.mark(ETH_PERP)) * 10_000);
        _stopFromHub(hub, hc, 1);
        (, bool revoked, bool unwinding) = _control(hc);
        assertTrue(revoked && unwinding, "stopped by its hub's message");
        vm.prank(key());
        vm.expectRevert(bytes4(keccak256("Unwinding()")));
        HyperliquidLegRoute(hc).order(true, 1e8, true, 0);

        _capture();
        vm.prank(STRANGER);
        IHyperliquidLegUnwind(hc).unwindStep();
        (uint32 asset, bool isBuy, uint64 limit, uint64 sz, bool reduceOnly, uint8 tif,) = _onlyOrder(_capture());
        assertEq(asset, ETH_PERP);
        assertTrue(isBuy && reduceOnly, "a reduce-only buy");
        assertEq(sz, 1e8, "the whole short");
        assertEq(tif, 3);
        uint16 band = IHyperliquidLegUnwind(hc).unwindBandBp();
        assertGt(band, 0);
        _withinBand(limit, band, true);
        LegStatus memory s = IHyperliquidLegUnwind(hc).status();
        assertFalse(s.settled, "the short is still there until HyperCore fills it");
        assertTrue(s.unwinding);
    }

    // ── helpers ──────────────────────────────────────────────────────────────────────────────────────

    /// The one CoreWriter action in `logs`: its emitter the real CoreWriter, its user the leg, a version 1
    /// limit order, decoded.
    function _onlyOrder(Vm.Log[] memory logs)
        internal
        view
        returns (uint32, bool, uint64, uint64, bool, uint8, uint128)
    {
        bytes memory data;
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 2 && logs[i].topics[0] == RAW_ACTION) {
                assertEq(logs[i].emitter, CORE_WRITER, "logged by the real CoreWriter");
                assertEq(address(uint160(uint256(logs[i].topics[1]))), hc);
                data = abi.decode(logs[i].data, (bytes));
                ++n;
            }
        }
        assertEq(n, 1, "one action");
        assertEq(uint8(data[0]), 1, "action version 1");
        assertEq(
            uint24(uint8(data[1])) << 16 | uint24(uint8(data[2])) << 8 | uint24(uint8(data[3])), 1, "a limit order"
        );
        bytes memory body = new bytes(data.length - 4);
        for (uint256 j; j < body.length; ++j) {
            body[j] = data[j + 4];
        }
        return abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
    }

    /// `limit` (1e8 USD) a buy within `bandBp` above the stricter of HyperCore's oracle and mark, and
    /// above both.
    function _withinBand(uint64 limit, uint256 bandBp, bool isBuy) internal view {
        uint256 scale = 10 ** (8 - (6 - Chains.ethPerp().szDecimals)); // the perp's price unit to 1e8
        uint256 o = uint256(core.oracle(ETH_PERP)) * scale;
        uint256 m = uint256(core.mark(ETH_PERP)) * scale;
        uint256 lo = o < m ? o : m;
        uint256 hi = o < m ? m : o;
        if (isBuy) {
            assertGe(limit, hi * 9_999 / 10_000, "at or above both prices");
            assertLe(limit, lo * (10_000 + bandBp) / 10_000 + scale, "within the band of the stricter");
        }
    }

    function _supply() internal view returns (uint256) {
        (bool ok, bytes memory out) = USDC_H.staticcall(abi.encodeWithSignature("totalSupply()"));
        require(ok);
        return abi.decode(out, (uint256));
    }
}

/// Circle's real `sendMessage` on HyperEVM against NOTIFY_GAS, cold (the leg's READY at
/// its creation and its tell of a stop are tried with it).
/// forge-config: default.evm_version = "cancun"
contract ForkHyperEvmGasTest is ForkWorld {
    uint256 internal constant NOTIFY_GAS = 100_000;

    bool internal live;

    function setUp() public {
        live = _open(Domains.HYPEREVM);
    }

    modifier onFork() {
        if (!live) vm.skip(true);
        _;
    }

    function test_hyperevm_circlesSendMessageFitsNotifyGasTwice() public onFork {
        _assertColdCalls();
        ITransmitterHyper(TRANSMITTER).sendMessage{gas: NOTIFY_GAS}(
            Domains.ETHEREUM, bytes32(uint256(0xAB)), bytes32(0), 1000, StrategyMessages.stop(1, 1, 3)
        );
        uint256 used = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("HyperEVM sendMessage (STOP body), cold: gas", used);
        assertLe(used * 2, NOTIFY_GAS);
    }
}
