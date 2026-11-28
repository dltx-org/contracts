// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Domains} from "../Helpers.sol";
import {Chains} from "../../script/Chains.sol";
import {ForkDeployment} from "./ForkDeployment.sol";
import {CoreState, PrecompileStub} from "../mocks/Mocks.sol";
import {Registry} from "../../src/registry/Registry.sol";
import {LegOwner} from "../../src/LegOwner.sol";
import {OwnerSig} from "../../src/kernel/OwnerSig.sol";
import {OwnerMessages} from "../../src/lib/OwnerMessages.sol";
import {LegReport, LegStatus, StrategyMessages} from "../../src/lib/StrategyMessages.sol";
import {
    AaveLegParams,
    Assets,
    HubParams,
    HyperliquidLegParams,
    MemberTypes,
    Profile,
    Profiles,
    Sides,
    Section,
    StrategyConfig
} from "../../src/Types.sol";

/// HyperCore's `perpAssetInfo` answer, as the node gives it.
struct PerpInfoFork {
    string coin;
    uint32 marginTableId;
    uint8 szDecimals;
    uint8 maxLeverage;
    bool onlyIsolated;
}

/*
 * The fork world: Ethereum, Arbitrum and HyperEVM, each a fork of the real chain at a pinned block
 * (`ETHEREUM_FORK_BLOCK`, `ARBITRUM_FORK_BLOCK`, `HYPEREVM_FORK_BLOCK` override them), its url from
 * `MAINNET_RPC_URL`, `ARBITRUM_RPC_URL` and `HYPEREVM_RPC_URL`. A chain whose url is not set is not
 * opened and the tests that need it skip; a url set whose fork fails FAILS the tests (a missing archive
 * state or a dead node is never read as a pass). HyperEVM without its url tries the public endpoint,
 * and only that soft fallback skips when the endpoint refuses.
 *
 * On each fork the contracts are deployed as `ForkDeployment` deploys it. Circle is real everywhere (`ForkCircle`:
 * only the attester is the test's). The owner is a wallet (`OWNER`, key `KEY_A`) that creates and funds its
 * strategy in one `create` on Ethereum.
 *
 * HyperEVM: CoreWriter (0x3333…3333), Circle's CoreDepositWallet, USDC and CCTP are the real contracts.
 * HyperCore's read precompiles (0x800–0x810) have no code an EVM fork can run: they are ETCHED with
 * `PrecompileStub`, answering from `CoreState`, seeded with what the real node answers when the fork
 * opens (`eth_call` to each precompile, which answers HyperCore's state now whatever block it names: the
 * perps' coin, size decimals, max leverage, oracle and mark prices, HYPE's oracle, the L1 block). Nothing
 * an action does on HyperCore is played back: a test sets the state HyperCore would show after it.
 *
 * Every fork runs on the `cancun` EVM (the AAVE pools and CoreWriter use PUSH0); the strategy block's
 * `paris` build runs there unchanged.
 */
abstract contract ForkWorld is ForkDeployment {
    uint256 internal constant ETHEREUM_BLOCK = 26_370_000;
    uint256 internal constant ARBITRUM_BLOCK = 522_300_000;
    uint256 internal constant HYPEREVM_BLOCK = 50_700_000;

    address internal constant USDC_E = Chains.USDC_ETHEREUM;
    address internal constant USDC_A = Chains.USDC_ARBITRUM;
    address internal constant USDC_H = Chains.USDC_HYPEREVM;
    /// Uniswap V3's WETH / USDC 0.05 % pool: the deepest WETH / USDC pool on Arbitrum, the ETH strategies' pool set.
    address internal constant WETH_USDC_ARBITRUM = 0xC6962004f452bE9203591991D15f6b388e09E8D0;
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;
    address internal constant CORE_DEPOSIT_WALLET = 0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24;
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    string internal constant HYPEREVM_PUBLIC = "https://rpc.hyperliquid.xyz/evm";

    uint32 internal constant ETH_PERP = 1;
    uint32 internal constant BTC_PERP = 0;
    uint32 internal constant HYPE_PERP = 159;

    CoreState internal core;

    // ── the forks ────────────────────────────────────────────────────────────────────────────────────

    /// Opens Circle domain `d`'s fork with the contracts deployed; false when it cannot be.
    function _open(uint32 d) internal returns (bool) {
        string memory url;
        uint256 forkBlock;
        if (d == Domains.ETHEREUM) {
            url = vm.envOr("MAINNET_RPC_URL", string(""));
            forkBlock = _ethereumBlock();
        } else if (d == Domains.ARBITRUM) {
            url = vm.envOr("ARBITRUM_RPC_URL", string(""));
            forkBlock = vm.envOr("ARBITRUM_FORK_BLOCK", ARBITRUM_BLOCK);
        } else {
            url = vm.envOr("HYPEREVM_RPC_URL", string(""));
            forkBlock = vm.envOr("HYPEREVM_FORK_BLOCK", HYPEREVM_BLOCK);
        }
        if (bytes(url).length != 0) {
            // a url set: its fork must open, or the test fails
            vm.createSelectFork(url, forkBlock);
        } else if (d == Domains.HYPEREVM) {
            // the soft fallback: the public endpoint, skipped when it refuses
            try vm.createSelectFork(HYPEREVM_PUBLIC, forkBlock) returns (uint256) {}
            catch {
                return false;
            }
        } else {
            return false;
        }
        (bool ok,) = address(vm).call(abi.encodeWithSignature("setEvmVersion(string)", "cancun"));
        require(ok, "setEvmVersion");
        if (d == Domains.HYPEREVM) _stubHyperCore();
        _circleOn(d);
        _deployContracts(d);
        return true;
    }

    /// The Ethereum fork's block: `ETHEREUM_FORK_BLOCK`, else the pinned one; a world measured at
    /// another block pins its own.
    function _ethereumBlock() internal view virtual returns (uint256) {
        return vm.envOr("ETHEREUM_FORK_BLOCK", ETHEREUM_BLOCK);
    }

    /// Selects domain `d`'s fork.
    function on(uint32 d) internal {
        require(hasFork[d], "no fork for this domain");
        vm.selectFork(forkOf[d]);
    }

    // ── HyperCore, as the node answers it ────────────────────────────────────────────────────────────

    /// The read precompiles etched with `PrecompileStub` over `CoreState`, seeded from the node: perps 0
    /// (BTC), 1 (ETH) and 159 (HYPE), the L1 block. HyperCore's reads answer its state when the call is
    /// made, whatever block it names: the seeds are the fork's opening moment's, not the pinned block's.
    function _stubHyperCore() internal {
        PerpInfoFork memory btc = _perpInfo(BTC_PERP);
        PerpInfoFork memory eth = _perpInfo(ETH_PERP);
        uint64 ethOracle = _u64Call(0x807, abi.encode(ETH_PERP));
        uint64 ethMark = _u64Call(0x806, abi.encode(ETH_PERP));
        uint64 btcOracle = _u64Call(0x807, abi.encode(BTC_PERP));
        uint64 hypeOracle = _u64Call(0x807, abi.encode(HYPE_PERP));
        uint64 l1 = _u64Call(0x809, "");
        vm.etch(STATE, type(CoreState).runtimeCode);
        for (uint160 a = 0x800; a <= 0x810; ++a) {
            vm.etch(address(a), type(PrecompileStub).runtimeCode);
        }
        core = CoreState(STATE);
        core.setCoin(BTC_PERP, btc.coin);
        core.setOracle(BTC_PERP, btcOracle, btc.szDecimals);
        core.setMaxLeverage(BTC_PERP, btc.maxLeverage);
        core.setCoin(ETH_PERP, eth.coin);
        core.setOracle(ETH_PERP, ethOracle, eth.szDecimals);
        core.setMark(ETH_PERP, ethMark);
        core.setMaxLeverage(ETH_PERP, eth.maxLeverage);
        core.setOracle(HYPE_PERP, hypeOracle, 2);
        core.setL1Block(l1);
    }

    /// The node's own answer of precompile `px` to `input`, at the fork's block.
    function _nodeCall(uint160 px, bytes memory input) internal returns (bytes memory) {
        string memory params = string.concat(
            '[{"to":"',
            vm.toString(address(px)),
            '","data":"',
            vm.toString(input),
            '"},"',
            _quantity(block.number),
            '"]'
        );
        return vm.rpc("eth_call", params);
    }

    function _perpInfo(uint32 perp) internal returns (PerpInfoFork memory) {
        return abi.decode(_nodeCall(0x80a, abi.encode(perp)), (PerpInfoFork));
    }

    function _u64Call(uint160 px, bytes memory input) internal returns (uint64) {
        return abi.decode(_nodeCall(px, input), (uint64));
    }

    /// `n` as a JSON-RPC quantity: 0x-prefixed hex, no leading zeros.
    function _quantity(uint256 n) internal pure returns (string memory) {
        if (n == 0) return "0x0";
        bytes memory digits = "0123456789abcdef";
        uint256 len;
        for (uint256 x = n; x != 0; x >>= 4) {
            ++len;
        }
        bytes memory s = new bytes(len + 2);
        s[0] = "0";
        s[1] = "x";
        for (uint256 i; i < len; ++i) {
            s[len + 1 - i] = digits[(n >> (4 * i)) & 0xf];
        }
        return string(s);
    }

    // ── configurations ───────────────────────────────────────────────────────────────────────────────

    /// The AAVE leg's parameters with the pool set `pools`, on debt route `route` (`DebtRoutes`), its
    /// conversions' bound `capBp`.
    function _aaveParams(address[4] memory pools, uint8 route, uint16 capBp) internal pure returns (bytes memory) {
        return abi.encode(AaveLegParams(1.2e18, 100, 100, 10, pools, route, capBp));
    }

    /// A pool set of one pool.
    function _onePool(address pool) internal pure returns (address[4] memory s) {
        s[0] = pool;
    }

    function _hcParams() internal pure returns (bytes memory) {
        return abi.encode(HyperliquidLegParams(50, 10, 100, Sides.SHORT, 1_000, 20, 15, true));
    }

    function _hubParams() internal pure returns (bytes memory) {
        return abi.encode(HubParams(10, 50, 2_000, false));
    }

    /// The ETH profile of the Arbitrum strategy: the ETH / USD pin, WETH on Arbitrum's AAVE, the ETH perp.
    function _profileE() internal pure returns (Profile memory p) {
        p.underlying = bytes32("ETH");
        p.pins[0] = Chains.ethPin();
        p.sections = new Section[](2);
        p.sections[0] = Section(MemberTypes.AAVE_V3_ARBITRUM, Assets.ETH, abi.encode(Chains.wethArbitrum()));
        p.sections[1] =
            Section(MemberTypes.HYPERCORE, Profiles.assetOf(Chains.ethPerp().perpCoin), abi.encode(Chains.ethPerp()));
    }

    /// The ETH profile's registry id.
    function PE() internal pure returns (bytes32) {
        return Profiles.entryId(abi.encode(_profileE()));
    }

    /// The strategy on the ETH profile: the hub on Ethereum, the long on Arbitrum's AAVE V3 with the WETH /
    /// USDC 0.05 % pool as its pool set, the short on HyperCore; listed on every open fork.
    function _config(uint256 salt) internal returns (StrategyConfig memory) {
        return _config(salt, _onePool(WETH_USDC_ARBITRUM));
    }

    /// The same strategy with the AAVE leg's pool set `pools`.
    function _config(uint256 salt, address[4] memory pools) internal returns (StrategyConfig memory) {
        Part[] memory parts = new Part[](3);
        parts[0] = Part(MemberTypes.HUB, Domains.ETHEREUM, _hubParams());
        parts[1] = Part(MemberTypes.AAVE_V3_ARBITRUM, Domains.ARBITRUM, _aaveParams(pools, 0, 0));
        parts[2] = Part(MemberTypes.HYPERCORE, Domains.HYPEREVM, _hcParams());
        return _list(parts, _profileE(), bytes32(salt));
    }

    /// The strategy's members (hub, AAVE leg, Hyperliquid leg), on every chain.
    function _membersOf(StrategyConfig memory c) internal view returns (address hub, address aave, address hc) {
        return (_memberOf(c, 0), _memberOf(c, 1), _memberOf(c, 2));
    }

    // ── messages from members on no fork here ────────────────────────────────────────────────────────

    /// `sender` on domain `source` sends `body` to `recipient` on the selected fork, attested at
    /// `finality`, delivered through the real transmitter.
    function _deliverFrom(uint32 source, address sender, address recipient, uint32 finality, bytes memory body)
        internal
    {
        bytes memory m = _messageFrom(source, sender, recipient, finality, body);
        _receive(m, _attest(m));
    }

    /// The owner's signed Run `epoch` of `hub`'s strategy in group GROUP, naming `leg` on the selected
    /// fork at generation 0, relayed to `leg` by a stranger.
    function _runFromHub(address hub, address leg, uint64 epoch) internal {
        OwnerMessages.Run memory r;
        r.members = new OwnerMessages.RunMember[](1);
        r.members[0] = OwnerMessages.RunMember(block.chainid, leg, 0);
        r.runEpoch = epoch;
        r.group = GROUP;
        r.deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 q, bytes32 s) = vm.sign(KEY_A, OwnerSig.digest(OwnerMessages.hash(r)));
        vm.prank(STRANGER);
        LegOwner(leg).recordRun(r, bytes32(0), abi.encodePacked(q, s, v));
    }

    /// The hub's STOP of `epoch` by its owner, fast, from Ethereum to `leg`.
    function _stopFromHub(address hub, address leg, uint64 epoch) internal {
        _deliverFrom(Domains.ETHEREUM, hub, leg, 1000, StrategyMessages.stop(RELEASE, epoch, 1));
    }

    /// Leg `leg` on domain `source` announces itself to `to`, finalized.
    function _readyFrom(uint32 source, address leg, address to) internal {
        _deliverFrom(source, leg, to, 2000, StrategyMessages.ready(RELEASE));
    }

    /// `amount` of Ethereum's USDC burned by `from` on Ethereum, minted on the selected fork to `member`
    /// through its own `receiveMint` (anyone relays it), finalized, no fee.
    function _mintFromEthereum(address from, address member, uint256 amount) internal returns (bytes memory m) {
        m = _burnFrom(Domains.ETHEREUM, USDC_E, from, member, amount, 0, 2000);
        bytes memory attestation = _attest(m);
        vm.prank(STRANGER);
        _receive(m, attestation);
    }

    /// A settled report from a leg: nothing held, nothing owed, the counters given, observed now.
    function _settledReport(uint64 seq, uint64 runEpoch, uint256[4] memory sent, uint256[4] memory received)
        internal
        view
        returns (bytes memory)
    {
        LegReport memory r;
        r.seq = seq;
        r.observedAt = uint64(block.timestamp);
        r.sentTo = sent;
        r.receivedFrom = received;
        r.status = LegStatus(runEpoch, true, false, true, false, 0);
        return StrategyMessages.report(RELEASE, r);
    }

    // ── gas, measured cold ───────────────────────────────────────────────────────────────────────────

    /// The gas tests measure a call's own frame (`vm.lastCallGas`), which is its cold cost only if each
    /// call the test makes starts with every account and slot cold (forge runs each top-level call of a
    /// test as its own transaction). Checked, not assumed: the same one-slot read twice costs the same,
    /// a cold SLOAD's worth at least. The call's target itself is the transaction's, and so warm: the
    /// caller pays its access (2,600 cold) outside the gas it hands over.
    function _assertColdCalls() internal {
        Registry(registry).executionKey(GROUP);
        uint256 first = vm.lastCallGas().gasTotalUsed;
        Registry(registry).executionKey(GROUP);
        uint256 second = vm.lastCallGas().gasTotalUsed;
        assertEq(first, second, "each measured call starts cold");
        assertGt(first, 2_100, "a cold SLOAD's worth");
    }
}
