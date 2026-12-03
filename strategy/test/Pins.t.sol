// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {AaveEthereumAnswers, ArbitrumAnswers, SparkAnswers} from "../script/Answers.sol";
import {Chains} from "../script/Chains.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Pinning} from "../script/Pinning.sol";
import {ProxyInitCode} from "../src/ProxyInitCode.sol";
import {Builder} from "../src/builder/Builder.sol";
import {IBuilder} from "../src/builder/IBuilder.sol";
import {Registry} from "../src/registry/Registry.sol";
import {AaveSection, Assets, HyperliquidSection, MemberTypes, Profile, Profiles, Section} from "../src/Types.sol";

/// The deploy script with its rehearsal switch, its broadcast context and its node set by the test.
contract SwitchedDeploy is Deploy {
    bool public rehearsal;
    bool public broadcasting;
    bool public anvil;

    function setRehearsal(bool r) external {
        rehearsal = r;
    }

    function setBroadcast(bool b, bool onAnvil) external {
        broadcasting = b;
        anvil = onAnvil;
    }

    function _rehearsal() internal view override returns (bool) {
        return rehearsal;
    }

    function _broadcasting() internal view override returns (bool) {
        return broadcasting;
    }

    function _onAnvil() internal view override returns (bool) {
        return anvil;
    }
}

/// The deploy script reading an edited copy of the pins, held in memory (empty: the file).
contract EditedPinsDeploy is SwitchedDeploy {
    string public pinsJson;

    function setPins(string calldata pins) external {
        pinsJson = pins;
    }

    function _pinsJson() internal view override returns (string memory) {
        return bytes(pinsJson).length != 0 ? pinsJson : super._pinsJson();
    }
}

/*
 * The contracts' pins: every piece where the deterministic deployer puts its init code, as `pins/pins.json`
 * records it; the kernel, the registry and the builder at one address on every chain; each member type's
 * logic on its own chain; the launch profiles as their files hold them, equal to the fork suite's; and
 * the deploy script's runs and refusals.
 */
contract PinsTest is Test {
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    SwitchedDeploy d;
    string pins;

    function setUp() public {
        vm.warp(1_800_000_000);
        if (DEPLOYER.code.length == 0) vm.etch(DEPLOYER, Chains.DEPLOYER_RUNTIME);
        d = new SwitchedDeploy();
        pins = vm.readFile(string.concat(vm.projectRoot(), "/pins/pins.json"));
    }

    /// Piece `i` of release `n`'s pieces on `chainId`, named `name`: its pin's path, the shared three at
    /// the chain's, the members at `.<CHAIN>.releases.<n>`.
    function _pinned(uint256 chainId, uint256 n, uint256 i, string memory name, string memory field)
        internal
        view
        returns (string memory)
    {
        string memory release = i < d.SHARED() ? "" : string.concat("releases.", vm.toString(n), ".");
        return string.concat(".", d.chainName(chainId), ".", release, name, ".", field);
    }

    function _create(bytes32 salt, bytes memory init) internal returns (address) {
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok && ret.length == 20, "deployer failed");
        return address(bytes20(ret));
    }

    function _chains() internal pure returns (uint256[3] memory) {
        return [uint256(1), 42161, 999];
    }

    function _named(Pinning.Piece[] memory p, string memory name) internal pure returns (Pinning.Piece memory) {
        for (uint256 i; i < p.length; ++i) {
            if (keccak256(bytes(p[i].name)) == keccak256(bytes(name))) return p[i];
        }
        revert(name);
    }

    // ── the pieces ──────────────────────────────────────────────────────────────────────────────────

    function test_piecesLandAtThePinnedAddresses() public {
        uint256[3] memory chains = _chains();
        for (uint256 n = 1; n <= d.releaseCount(); ++n) {
            _landAtThePins(chains, n);
        }
        assertEq(d.saltOf("Hub"), keccak256("dltx.Hub"));
    }

    /// Every release is complete on every chain: a piece it leaves as it was is at the earlier release's
    /// address, and pinned there under each.
    function test_aReleaseReusesWhatItLeavesUnchanged() public {
        uint256[3] memory chains = _chains();
        for (uint256 k; k < 3; ++k) {
            Pinning.Piece[] memory one = d.pieces(1, chains[k]);
            for (uint256 n = 2; n <= d.releaseCount(); ++n) {
                Pinning.Piece[] memory p = d.pieces(n, chains[k]);
                assertEq(p.length, one.length);
                for (uint256 i; i < p.length; ++i) {
                    assertEq(p[i].name, one[i].name);
                    bool same = keccak256(p[i].init) == keccak256(one[i].init);
                    assertEq(p[i].deployed == one[i].deployed, same, p[i].name);
                }
            }
        }
    }

    function _landAtThePins(uint256[3] memory chains, uint256 n) internal {
        for (uint256 k; k < 3; ++k) {
            Pinning.Piece[] memory p = d.pieces(n, chains[k]);
            // the kernel, the registry, the builder, the legs' owner module; each AAVE family leg has six
            // modules and itself, the hub four and itself, the Hyperliquid leg three and itself (Ethereum:
            // the hub, AAVE's, Spark's; Arbitrum: the hub, AAVE's; HyperEVM: Hyperliquid's, no hub)
            assertEq(p.length, chains[k] == 1 ? 23 : chains[k] == 42161 ? 16 : 8);
            for (uint256 i; i < p.length; ++i) {
                address expected = address(
                    uint160(
                        uint256(
                            keccak256(
                                abi.encodePacked(bytes1(0xff), DEPLOYER, d.saltOf(p[i].name), keccak256(p[i].init))
                            )
                        )
                    )
                );
                assertEq(p[i].deployed, expected, p[i].name);
                assertEq(p[i].deployed, vm.parseJsonAddress(pins, _pinned(chains[k], n, i, p[i].name, "address")), p[i].name);
                assertEq(p[i].codeHash, vm.parseJsonBytes32(pins, _pinned(chains[k], n, i, p[i].name, "codeHash")), p[i].name);
                assertTrue(p[i].codeHash != bytes32(0) && p[i].codeHash != keccak256(""), p[i].name);
                // measured in a state that is thrown away
                assertEq(p[i].deployed.code.length, 0, p[i].name);
            }
        }
    }

    /// The kernel, the registry and the builder: the same init code, address and code on every chain, the
    /// first three pieces, and the builder pinning that registry, naming no kernel.
    function test_theSharedPiecesAreOneAddressOnEveryChain() public {
        Pinning.Piece[] memory e = d.pieces(1, 1);
        Pinning.Piece[] memory a = d.pieces(1, 42161);
        Pinning.Piece[] memory h = d.pieces(1, 999);
        string[3] memory names = ["Kernel", "Registry", "Builder"];
        string[3] memory keys = [".KERNEL", ".REGISTRY", ".BUILDER"];
        for (uint256 i; i < 3; ++i) {
            assertEq(e[i].name, names[i]);
            assertEq(keccak256(e[i].init), keccak256(a[i].init), names[i]);
            assertEq(keccak256(e[i].init), keccak256(h[i].init), names[i]);
            assertEq(a[i].deployed, e[i].deployed, names[i]);
            assertEq(h[i].deployed, e[i].deployed, names[i]);
            assertEq(a[i].codeHash, e[i].codeHash, names[i]);
            assertEq(h[i].codeHash, e[i].codeHash, names[i]);
            assertEq(e[i].deployed, vm.parseJsonAddress(pins, keys[i]), names[i]);
            // none reads its chain: deployed here, each has its pinned code
            address made = _create(d.saltOf(e[i].name), e[i].init);
            assertEq(made, e[i].deployed, names[i]);
            assertEq(made.codehash, e[i].codeHash, names[i]);
        }
        Builder b = Builder(e[2].deployed);
        assertEq(b.REGISTRY(), e[1].deployed);
        vm.expectRevert(IBuilder.NoKernel.selector);
        b.proxyImplementation();
        assertEq(Registry(e[1].deployed).admin(), d.ADMIN());
        assertEq(vm.parseJsonAddress(pins, ".ADMIN"), d.ADMIN());
        assertEq(vm.parseJsonBytes32(pins, ".PROXY_INIT_CODE_HASH"), ProxyInitCode.HASH);
        assertEq(keccak256(ProxyInitCode.INIT_CODE), ProxyInitCode.HASH);
    }

    /// The hub's pieces on Ethereum and Arbitrum and the Hyperliquid leg's read nothing from their chain
    /// but its id: deployed here under that id, each has its pinned code (the AAVE legs' read their pools,
    /// and are deployed on a fork or beside their answers).
    function test_theHubAndHyperEvmPiecesDeployWithTheirPinnedCode() public {
        uint256[3] memory chains = _chains();
        for (uint256 k; k < 3; ++k) {
            Pinning.Piece[] memory p = d.pieces(1, chains[k]);
            // a logic records the chain it is built on
            vm.chainId(chains[k]);
            // the legs' owner module first: one address on every chain, deployed once here; then the hub
            // after its four modules, or on HyperEVM the Hyperliquid leg after its three
            uint256 end = d.SHARED() + (chains[k] == 999 ? 5 : 6);
            for (uint256 i = d.SHARED() + (k == 0 ? 0 : 1); i < end; ++i) {
                address made = _create(d.saltOf(p[i].name), p[i].init);
                assertEq(made, p[i].deployed, p[i].name);
                assertEq(made.codehash, p[i].codeHash, p[i].name);
            }
        }
    }

    /// The hub's logic is a piece of Ethereum and Arbitrum, never of HyperEVM; each leg type's logic of its
    /// own chain only.
    function test_eachLogicIsOnItsChains() public {
        uint8[5] memory types = [
            MemberTypes.HUB,
            MemberTypes.AAVE_V3_ARBITRUM,
            MemberTypes.HYPERCORE,
            MemberTypes.AAVE_V3_ETHEREUM,
            MemberTypes.SPARK_ETHEREUM
        ];
        uint256[5] memory homes = [uint256(0), 42161, 999, 1, 1]; // 0: Ethereum and Arbitrum
        uint256[3] memory chains = _chains();
        for (uint256 k; k < 3; ++k) {
            Pinning.Piece[] memory p = d.pieces(1, chains[k]);
            for (uint256 t; t < 5; ++t) {
                bool here = homes[t] == 0 ? chains[k] != 999 : homes[t] == chains[k];
                if (!here) {
                    vm.expectRevert(bytes("this member type has no logic on this chain"));
                    d.logicOf(types[t], chains[k]);
                    continue;
                }
                string memory name = d.logicOf(types[t], chains[k]);
                bool found;
                for (uint256 i; i < p.length; ++i) {
                    if (keccak256(bytes(p[i].name)) == keccak256(bytes(name))) found = true;
                }
                assertTrue(found, name);
            }
        }
        vm.expectRevert(bytes("no such member type"));
        d.logicOf(7, 1);
        // no hub piece on HyperEVM, and no hub facts there to build one with
        Pinning.Piece[] memory h = d.pieces(1, 999);
        for (uint256 i; i < h.length; ++i) {
            bytes memory n = bytes(h[i].name);
            assertFalse(n.length >= 3 && n[0] == "H" && n[1] == "u" && n[2] == "b", h[i].name);
        }
        vm.expectRevert(bytes("the hub is built on Ethereum and Arbitrum only"));
        d.hubFacts(999);
    }

    // ── the profiles ────────────────────────────────────────────────────────────────────────────────

    /// The files are named by their profiles' ids, ascending, and `PROFILES` lists them.
    function test_profileIdsAreFileNames() public view {
        (Profile[] memory g, bytes32[] memory ids) = d.profileFiles();
        bytes32[] memory listed = vm.parseJsonBytes32Array(pins, ".PROFILES");
        assertEq(g.length, Chains.LAUNCH_PROFILES);
        assertEq(listed.length, g.length);
        for (uint256 i; i < g.length; ++i) {
            assertEq(ids[i], Profiles.entryId(abi.encode(g[i])));
            assertEq(ids[i], listed[i]);
            if (i > 0) assertGt(uint256(ids[i]), uint256(ids[i - 1]));
            string memory json =
                vm.readFile(string.concat(vm.projectRoot(), "/profiles/", vm.toString(ids[i]), ".json"));
            assertEq(vm.parseJsonBytes32(json, ".id"), ids[i]);
        }
    }

    /// Every file is one of the launch profiles the fork suite creates on, and each launch profile has a file.
    function test_theFilesAreTheForkSuitesProfiles() public view {
        (Profile[] memory g,) = d.profileFiles();
        uint256 seen;
        for (uint256 i; i < g.length; ++i) {
            bytes32 h = keccak256(abi.encode(g[i]));
            uint256 match_ = type(uint256).max;
            for (uint256 j; j < Chains.LAUNCH_PROFILES; ++j) {
                if (keccak256(abi.encode(Chains.launchProfile(j))) == h) match_ = j;
            }
            assertTrue(match_ != type(uint256).max, "a profile file the fork suite does not create on");
            seen |= 1 << match_;
        }
        assertEq(seen, (1 << Chains.LAUNCH_PROFILES) - 1);
    }

    /// The launch profiles: ETH and BTC on each market, the long's section then the short's, every holding
    /// priced by a pin, the perp's coin the underlying, Ethereum's floors within its markets' cap.
    function test_theLaunchProfilesKeepTheirRules() public pure {
        for (uint256 i; i < Chains.LAUNCH_PROFILES; ++i) {
            Profile memory p = Chains.launchProfile(i);
            bool btc = i % 2 == 1;
            assertEq(p.underlying, btc ? bytes32("BTC") : bytes32("ETH"));
            assertEq(p.sections.length, 2);
            Section memory long = p.sections[0];
            Section memory short = p.sections[1];
            uint8[3] memory legs =
                [MemberTypes.AAVE_V3_ARBITRUM, MemberTypes.AAVE_V3_ETHEREUM, MemberTypes.SPARK_ETHEREUM];
            assertEq(long.memberType, legs[i / 2]);
            assertEq(short.memberType, MemberTypes.HYPERCORE);
            HyperliquidSection memory h = abi.decode(short.data, (HyperliquidSection));
            assertEq(h.perpCoin, p.underlying);
            assertEq(short.holding, Profiles.assetOf(h.perpCoin));
            assertEq(h.perp, btc ? 0 : 1);
            AaveSection memory a = abi.decode(long.data, (AaveSection));
            assertEq(long.holding, btc ? Assets.WBTC : Assets.ETH);
            for (uint256 s; s < 2; ++s) {
                bytes32 held = p.sections[s].holding;
                assertTrue(p.pins[0].asset == held || p.pins[1].asset == held, "a holding no pin prices");
            }
            if (i / 2 != 0) {
                assertEq(a.minBoundBp, Chains.MAX_BOUND_ETHEREUM_BP, "the Ethereum deployments' cap");
                assertEq(a.rateFeed, address(0), "on Ethereum the oracle's price carries any discount");
            }
            _checkHubPins(p, a, btc, i / 2);
        }
    }

    /// Launch profile `p`'s hub pins on market `market` (0 Arbitrum's AAVE, 1 Ethereum's, 2 Spark): its
    /// own chain's feeds, the hub sitting beside its long; and the long's source and rate against them.
    function _checkHubPins(Profile memory p, AaveSection memory a, bool btc, uint256 market) internal pure {
        bool arbitrum = market == 0;
        if (btc) {
            assertTrue(a.assetIsToken0, "WBTC is USDC's token0 on both chains");
            assertEq(p.pins[0].asset, Assets.BTC);
            assertEq(p.pins[0].feed, arbitrum ? Chains.BTC_USD_ARBITRUM : Chains.BTC_USD);
            assertEq(p.pins[0].maxAge, arbitrum ? 2355 : 4200);
            assertEq(p.pins[1].asset, Assets.WBTC);
            assertEq(p.pins[1].feed, arbitrum ? Chains.WBTC_BTC_ARBITRUM : Chains.WBTC_BTC);
            assertEq(p.pins[1].baseFeed, arbitrum ? Chains.BTC_USD_ARBITRUM : Chains.BTC_USD);
            assertEq(p.pins[1].maxAge, 90_000);
            if (arbitrum) {
                assertEq(a.rateFeed, p.pins[1].feed, "the leg's rate is the hub's WBTC / BTC");
            } else {
                // the pegged source's two feeds, in order: WBTC / BTC, then the market's own BTC / USD
                assertEq(a.assetToPeg, Chains.WBTC_BTC);
                assertEq(a.pegToBase, market == 2 ? Chains.BTC_USD : Chains.AAVE_BTC_USD);
            }
        } else {
            assertEq(a.assetIsToken0, arbitrum, "WETH is USDC's token0 only on Arbitrum");
            assertEq(p.pins[0].asset, Assets.ETH);
            assertEq(p.pins[0].feed, arbitrum ? Chains.ETH_USD_ARBITRUM : Chains.ETH_USD);
            assertEq(p.pins[0].maxAge, arbitrum ? 2355 : 3600);
            assertEq(p.pins[1].asset, bytes32(0));
            assertEq(a.assetToPeg, address(0));
        }
    }

    // ── the chains' deployment data ─────────────────────────────────────────────────────────────────

    function test_theReceiversAreTheRepayWithCollateralBuild() public view {
        assertEq(d.receiverOf(Chains.AAVE_ARBITRUM, address(0)), Chains.RECEIVER_ARBITRUM);
        assertEq(d.aaveArbitrum().receiver, Chains.RECEIVER_ARBITRUM);
        assertEq(d.aaveArbitrum().psm, address(0), "no USDS route on Arbitrum");
        address aave = d.aaveEthereum().receiver;
        address spark = d.sparkEthereum().receiver;
        assertTrue(aave != spark, "one receiver per pool");
        assertEq(aave, d.receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM));
        assertEq(spark, d.receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM));
        // the creation code takes the pool, the router and the wrapper, in that order
        bytes memory init = d.receiverInit(Chains.SPARK_ETHEREUM, Chains.USDS_PSM);
        bytes memory args = new bytes(96);
        for (uint256 i; i < 96; ++i) {
            args[i] = init[init.length - 96 + i];
        }
        (address pool, address router, address psm) = abi.decode(args, (address, address, address));
        assertEq(pool, Chains.SPARK_ETHEREUM);
        assertEq(router, Chains.SWAP_ROUTER_02);
        assertEq(psm, Chains.USDS_PSM);
        assertEq(d.receivers(1).length, 2);
        assertEq(d.receivers(1)[0], aave);
        assertEq(d.receivers(1)[1], spark);
        assertEq(d.receivers(42161).length, 1);
        assertEq(d.receivers(999).length, 0);
        assertEq(d.sparkEthereum().memberType, MemberTypes.SPARK_ETHEREUM);
        assertFalse(d.sparkEthereum().virtualLiquidity, "Spark keeps no virtual accounting");
        assertTrue(d.aaveEthereum().virtualLiquidity);
        assertEq(d.aaveEthereum().usds, Chains.USDS_ETHEREUM);
        assertEq(d.aaveEthereum().sequencer, address(0));
        assertEq(d.aaveEthereum().rewardToken, address(0), "no rewards path");
        assertEq(d.aaveArbitrum().sequencer, Chains.SEQUENCER_ARBITRUM);
    }

    // ── the run ─────────────────────────────────────────────────────────────────────────────────────

    /// The AAVE legs' world on Ethereum, as their constructors read it: what AAVE, Spark, their receivers and
    /// Sky's wrapper answer, at their addresses.
    function _ethereum() internal {
        vm.chainId(1);
        bytes memory aave = type(AaveEthereumAnswers).runtimeCode;
        bytes memory spark = type(SparkAnswers).runtimeCode;
        vm.etch(Chains.AAVE_ETHEREUM, aave);
        vm.etch(Chains.AAVE_ETHEREUM_PROVIDER, aave);
        vm.etch(d.receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM), aave);
        vm.etch(Chains.USDS_PSM, aave);
        vm.etch(Chains.SPARK_ETHEREUM, spark);
        vm.etch(Chains.SPARK_PROVIDER, spark);
        vm.etch(d.receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM), spark);
    }

    /// The same on Arbitrum: its AAVE, its receiver and its rewards path.
    function _arbitrum() internal {
        vm.chainId(42161);
        bytes memory answers = type(ArbitrumAnswers).runtimeCode;
        address[6] memory targets = [
            Chains.AAVE_ARBITRUM,
            Chains.AAVE_ARBITRUM_PROVIDER,
            Chains.RECEIVER_ARBITRUM,
            Chains.ARB,
            Chains.ARB_POOL,
            Chains.ARB_USD
        ];
        for (uint256 i; i < targets.length; ++i) {
            vm.etch(targets[i], answers);
        }
    }

    /// A run on `chainId` deploys every piece of every release at its pin, and a second run deploys nothing.
    function _runs(uint256 chainId) internal {
        d.run();
        for (uint256 n = 1; n <= d.releaseCount(); ++n) {
            Pinning.Piece[] memory q = d.pieces(n, chainId);
            for (uint256 i; i < q.length; ++i) {
                assertEq(q[i].deployed.codehash, q[i].codeHash, q[i].name);
                assertEq(q[i].deployed, vm.parseJsonAddress(pins, _pinned(chainId, n, i, q[i].name, "address")), q[i].name);
            }
        }
        Pinning.Piece[] memory p = d.pieces(d.releaseCount(), chainId);
        Registry r = Registry(vm.parseJsonAddress(pins, ".REGISTRY"));
        assertEq(r.admin(), d.ADMIN());
        assertEq(Builder(vm.parseJsonAddress(pins, ".BUILDER")).REGISTRY(), address(r));
        vm.recordLogs();
        d.run();
        assertEq(vm.getRecordedLogs().length, 0);
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].deployed.codehash, p[i].codeHash, p[i].name);
        }
    }

    function test_aRunOnEthereumDeploysItsPiecesAtTheirPins() public {
        _ethereum();
        _runs(1);
    }

    function test_aRunOnArbitrumDeploysItsPiecesAtTheirPins() public {
        _arbitrum();
        _runs(42161);
    }

    function test_aRunOnHyperEvmDeploysItsPiecesAtTheirPins() public {
        vm.chainId(999);
        _runs(999);
    }

    // ── the run's refusals ──────────────────────────────────────────────────────────────────────────

    string constant OTHER = "0x00000000000000000000000000000000000B0B0B";

    /// A run against `editedPins` refuses with `why`, before anything is sent.
    function _refuses(string memory editedPins, string memory why) internal {
        _ethereum();
        EditedPinsDeploy e = new EditedPinsDeploy();
        e.setPins(editedPins);
        vm.expectRevert(bytes(why));
        e.run();
        assertEq(vm.parseJsonAddress(pins, ".KERNEL").code.length, 0);
    }

    function test_theRunRefusesAPieceAwayFromItsPin() public {
        string memory hub = vm.toString(vm.parseJsonAddress(pins, ".ETHEREUM.releases.1.Hub.address"));
        _refuses(vm.replace(pins, hub, OTHER), "Hub is not at its pin");
    }

    function test_theRunRefusesAnotherCodeHash() public {
        string memory h = vm.toString(vm.parseJsonBytes32(pins, ".ETHEREUM.releases.1.HubFee.codeHash"));
        _refuses(vm.replace(pins, h, vm.toString(keccak256("other"))), "HubFee's code is not its pin");
    }

    function test_theRunRefusesAnotherAdmin() public {
        string memory r = string.concat('"ADMIN": "', vm.toString(d.ADMIN()), '"');
        _refuses(vm.replace(pins, r, string.concat('"ADMIN": "', OTHER, '"')), "ADMIN is not the pinned one");
    }

    function test_theRunRefusesAnotherBuilderPin() public {
        string memory b = string.concat('"BUILDER": "', vm.toString(vm.parseJsonAddress(pins, ".BUILDER")), '"');
        _refuses(vm.replace(pins, b, string.concat('"BUILDER": "', OTHER, '"')), "the builder is not at its pin");
    }

    function test_theRunReadsThePinsFile() public {
        _ethereum();
        EditedPinsDeploy e = new EditedPinsDeploy();
        e.run();
        assertGt(vm.parseJsonAddress(pins, ".BUILDER").code.length, 0);
    }

    function test_theRunRefusesAnotherChain() public {
        vm.chainId(8453);
        vm.expectRevert(bytes("the DLTX contracts deploy on Ethereum, Arbitrum and HyperEVM only"));
        d.run();
    }

    function test_theRunRefusesAnotherDeployer() public {
        _ethereum();
        vm.etch(DEPLOYER, hex"00");
        vm.expectRevert(bytes("no canonical deterministic deployer on this chain"));
        d.run();
    }

    function test_theRunRefusesAMissingReceiver() public {
        _ethereum();
        vm.etch(d.receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM), "");
        vm.expectRevert(bytes("deploy the repay-with-collateral receiver first"));
        d.run();
    }

    function test_aRehearsalNeverBroadcastsToARealNode() public {
        _ethereum();
        d.setRehearsal(true);
        d.setBroadcast(true, false);
        vm.expectRevert(bytes("REHEARSAL=1 broadcasts only to a local anvil node"));
        d.run();
    }

    function test_aRehearsalBroadcastsToAnvil() public {
        _ethereum();
        d.setRehearsal(true);
        d.setBroadcast(true, true);
        d.run();
        assertGt(vm.parseJsonAddress(pins, ".BUILDER").code.length, 0);
    }
}
