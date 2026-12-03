// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {AaveEthereumAnswers, ArbitrumAnswers, SparkAnswers} from "./Answers.sol";
import {Chains} from "./Chains.sol";
import {AaveModules} from "../src/AaveV3Leg.sol";
import {AaveDeployment} from "../src/AaveV3LegState.sol";
import {HyperliquidModules} from "../src/HyperliquidLegState.sol";
import {HyperliquidPortfolioMarginModules} from "../src/HyperliquidPortfolioMarginLegState.sol";
import {
    AaveSection,
    HyperliquidSection,
    MemberTypes,
    HyperliquidPortfolioMarginSection,
    PricePin,
    Profile,
    Profiles,
    Section
} from "../src/Types.sol";

/*
 * The contracts' pieces, computed from the bytes it deploys. On every chain, at one address everywhere: the
 * kernel (no argument), the registry (its first admin `ADMIN`) and the builder (the registry). Then the legs' owner module (no argument, so one address on every chain), the hub on Ethereum
 * and Arbitrum only (built with the chain's USDC and its L2 sequencer feed, none on Ethereum: a kind names
 * one of the two for its hub; a hub on HyperEVM is over its half-block gas bar in every layout, so none is
 * built there), and the chain's legs, each logic after its modules: on Ethereum the AAVE V3 leg on
 * Ethereum's AAVE and Spark's; on Arbitrum the AAVE V3 leg; on HyperEVM the Hyperliquid leg. Each is
 * CREATE2 through the deterministic deployer, salt `keccak256("dltx.<name>")` (the registry's
 * `REGISTRY_SALT`). The kernel, the registry and the builder are never released: they come from this
 * build (`vm.getCode`; `type(X).creationCode` is never used: it would compile every contract into one
 * unit). Every member logic and module comes from a release, its creation code as `releases/<n>/` pins
 * it, so a release stays deployable and checkable as it was deployed whatever the sources become:
 * `pieces(n, chain)` is release `n` on a chain, complete. A piece has one name in every release, so a
 * piece a release leaves unchanged lands at the address it already has, and one it changes at a new one.
 * A release's number is the one its changed logics are listed under, on their lines.
 * No piece names another: the registry starts empty, and each logic becomes a release on its kind's line
 * only when the admin lists it, after the deployment. The repay-with-collateral receivers the AAVE legs
 * name are deployed first by their own project; here only their addresses are computed.
 *
 * The launch profiles are the files `profiles/<id>.json`, each one `Profile`: they are listed by the
 * admin after the deployment, like every kind and release.
 */
abstract contract Pinning is Script {
    /// The registry's first admin, its constructor argument, and so part of the registry's and the
    /// builder's address.
    address public constant ADMIN = 0x1e4293d88a54c3c36338e0d0f688F89f330EDd9D;
    address public constant DEPLOYER = Chains.DEPLOYER;
    bytes32 public constant DEPLOYER_CODEHASH = keccak256(Chains.DEPLOYER_RUNTIME);

    uint256 public constant ETHEREUM = 1;
    uint256 public constant ARBITRUM = 42161;
    uint256 public constant HYPEREVM = 999;
    /// The kernel, the registry and the builder: the first three pieces on every chain.
    uint256 public constant SHARED = 3;

    /// The receiver's pinned creation code, read once: every AAVE deployment names a receiver.
    bytes internal receiverCode;

    constructor() {
        receiverCode = vm.parseBytes(
            vm.trim(vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/RepayWithCollateral.hex")))
        );
    }

    struct Piece {
        string name;
        bytes init;
        address deployed;
        bytes32 codeHash;
    }

    /// The registry's salt: the registry of the kernel line, at an address apart from any registry
    /// deployed before it from the same code.
    bytes32 public constant REGISTRY_SALT = keccak256("dltx.registry.kernel-line");

    /// A piece's salt: `keccak256("dltx.<name>")`, the registry's `REGISTRY_SALT`.
    function saltOf(string memory name) public pure returns (bytes32) {
        if (keccak256(bytes(name)) == keccak256("Registry")) return REGISTRY_SALT;
        return keccak256(bytes(string.concat("dltx.", name)));
    }

    /// The chain a chain id names, as `pins/pins.json` keys it.
    function chainName(uint256 chainId) public pure returns (string memory) {
        if (chainId == ETHEREUM) return "ETHEREUM";
        if (chainId == ARBITRUM) return "ARBITRUM";
        if (chainId == HYPEREVM) return "HYPEREVM";
        revert("the DLTX contracts deploy on Ethereum, Arbitrum and HyperEVM only");
    }

    /// The name of the piece that is member type `t`'s logic on chain `chainId`: the hub on Ethereum and
    /// Arbitrum, each leg type on its own chain only.
    function logicOf(uint8 t, uint256 chainId) public pure returns (string memory name) {
        chainName(chainId);
        uint256 home;
        if (t == MemberTypes.HUB) {
            require(chainId != HYPEREVM, "this member type has no logic on this chain");
            return "Hub";
        } else if (t == MemberTypes.AAVE_V3_ARBITRUM) (name, home) = ("AaveV3Leg", ARBITRUM);
        else if (t == MemberTypes.HYPERCORE) (name, home) = ("HyperliquidLeg", HYPEREVM);
        else if (t == MemberTypes.AAVE_V3_ETHEREUM) (name, home) = ("AaveV3LegEthereum", ETHEREUM);
        else if (t == MemberTypes.SPARK_ETHEREUM) (name, home) = ("AaveV3LegSpark", ETHEREUM);
        else if (t == MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) (name, home) = ("HyperliquidPortfolioMarginLeg", HYPEREVM);
        else revert("no such member type");
        require(chainId == home, "this member type has no logic on this chain");
    }

    // ── the chains' deployment data ─────────────────────────────────────────────────────────────────

    function aaveArbitrum() public pure returns (AaveDeployment memory) {
        return Chains.aaveArbitrum();
    }

    function aaveEthereum() public view returns (AaveDeployment memory) {
        return Chains.aaveEthereum(receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM));
    }

    function sparkEthereum() public view returns (AaveDeployment memory) {
        return Chains.sparkEthereum(receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM));
    }

    /// Where the repay-with-collateral receiver for `pool` (router SwapRouter02) and the PSM wrapper `psm`
    /// (zero where no debt is converted) lands through the deterministic deployer, from its pinned code.
    function receiverOf(address pool, address psm) public view returns (address) {
        return _at(Chains.RECEIVER_SALT, receiverInit(pool, psm));
    }

    /// The receiver's creation code for `pool` and `psm`: its pinned code and its three arguments.
    function receiverInit(address pool, address psm) public view returns (bytes memory) {
        return abi.encodePacked(receiverCode, abi.encode(pool, Chains.SWAP_ROUTER_02, psm));
    }

    /// The receivers the chain's AAVE deployments name (none on HyperEVM).
    function receivers(uint256 chainId) public view returns (address[] memory r) {
        if (chainId == ETHEREUM) {
            r = new address[](2);
            r[0] = aaveEthereum().receiver;
            r[1] = sparkEthereum().receiver;
        } else if (chainId == ARBITRUM) {
            r = new address[](1);
            r[0] = aaveArbitrum().receiver;
        }
    }

    // ── the pieces ──────────────────────────────────────────────────────────────────────────────────

    /// Release `n`'s pieces on chain `chainId`, in their deployment order: the kernel, the registry and
    /// the builder (never released: the same three in every release), then the release's members from
    /// `releases/<n>/`: the legs' owner module, the hub after its four modules (Ethereum and Arbitrum),
    /// then each leg logic after its modules. A piece keeps its name, and so its salt, in every release:
    /// a piece whose code in release `n` is an earlier release's byte for byte lands at that release's
    /// address (reused, never deployed twice), and a changed piece at an address of its own. Each code
    /// hash is read where the piece already is, else measured by deploying it in a state that is then
    /// thrown away.
    function pieces(uint256 n, uint256 chainId) public returns (Piece[] memory p) {
        chainName(chainId);
        require(n >= 1 && n <= releaseCount(), string.concat("no release ", vm.toString(n), " in releases/"));
        p = new Piece[](SHARED + 1 + (chainId == HYPEREVM ? 4 : 5 + (chainId == ETHEREUM ? 14 : 7)));
        uint256 snap = vm.snapshotState();
        // every logic records the chain it is built on, and refuses to run on another
        uint256 was = block.chainid;
        if (was != chainId) vm.chainId(chainId);
        _stage(chainId);
        p[0] = _place("Kernel", vm.getCode("Kernel.sol:Kernel"));
        p[1] = _place("Registry", abi.encodePacked(vm.getCode("Registry.sol:Registry"), abi.encode(ADMIN)));
        p[2] = _place("Builder", abi.encodePacked(vm.getCode("Builder.sol:Builder"), abi.encode(p[1].deployed)));
        p[3] = _place("LegOwner", released(n, "LegOwner"));
        if (chainId != HYPEREVM) _hub(p, 4, chainId, n);
        if (chainId == ETHEREUM) {
            _family(p, 9, "Ethereum", aaveEthereum(), n);
            _family(p, 16, "Spark", sparkEthereum(), n);
        } else if (chainId == ARBITRUM) {
            _family(p, 9, "", aaveArbitrum(), n);
        } else {
            bytes memory usdc = abi.encode(Chains.USDC_HYPEREVM);
            p[4] = _place("HyperliquidLegRoute", abi.encodePacked(released(n, "HyperliquidLegRoute"), usdc));
            p[5] = _place("HyperliquidLegUnwind", abi.encodePacked(released(n, "HyperliquidLegUnwind"), usdc));
            p[6] = _place("HyperliquidLegMargin", abi.encodePacked(released(n, "HyperliquidLegMargin"), usdc));
            HyperliquidModules memory m = HyperliquidModules(
                p[4].deployed, p[4].codeHash, p[5].deployed, p[5].codeHash, p[6].deployed, p[6].codeHash, p[3].deployed, p[3].codeHash
            );
            p[7] = _place("HyperliquidLeg", abi.encodePacked(released(n, "HyperliquidLeg"), abi.encode(Chains.USDC_HYPEREVM, m)));
        }
        vm.revertToState(snap);
        if (was != chainId) vm.chainId(was);
    }

    /// How many releases `releases/` holds: releases 1 to the highest `n` with a
    /// `releases/<n>/manifest.json`, none missing below it.
    function releaseCount() public returns (uint256 n) {
        while (vm.exists(string.concat(vm.projectRoot(), "/releases/", vm.toString(n + 1), "/manifest.json"))) ++n;
        require(n >= 1, "no release in releases/");
    }

    /// Contract `name`'s creation code as release `n` pinned it, `releases/<n>/<name>.hex`: what that
    /// release deploys, whatever the sources build today.
    function released(uint256 n, string memory name) public view returns (bytes memory) {
        return vm.parseBytes(
            vm.trim(vm.readFile(string.concat(vm.projectRoot(), "/releases/", vm.toString(n), "/", name, ".hex")))
        );
    }

    /// The portfolio-margin leg's pieces on HyperEVM, in their deployment order: its route, unwind and
    /// margin modules, then the leg after them and the legs' owner module (the one piece every leg shares,
    /// already there with the first leg: measured here, never deployed by the portfolio-margin script). Apart from `pieces`: the first
    /// release's pieces are untouched by them. Each code hash is read where the piece already is, else
    /// measured by deploying it in a state that is then thrown away.
    function portfolioMarginPieces(uint256 chainId) public returns (Piece[] memory p) {
        require(chainId == HYPEREVM, "the portfolio-margin leg is built on HyperEVM only");
        p = new Piece[](4);
        uint256 snap = vm.snapshotState();
        uint256 was = block.chainid;
        if (was != chainId) vm.chainId(chainId);
        _deployer();
        Piece memory owner = _place("LegOwner", released(1, "LegOwner"));
        string[3] memory modules = ["HyperliquidPortfolioMarginLegRoute", "HyperliquidPortfolioMarginLegUnwind", "HyperliquidPortfolioMarginLegMargin"];
        for (uint256 i; i < 3; ++i) {
            p[i] = _place(
                modules[i],
                abi.encodePacked(
                    vm.getCode(string.concat(modules[i], ".sol:", modules[i])), abi.encode(Chains.USDC_HYPEREVM)
                )
            );
        }
        HyperliquidPortfolioMarginModules memory m =
            HyperliquidPortfolioMarginModules(p[0].deployed, p[0].codeHash, p[1].deployed, p[1].codeHash, p[2].deployed, p[2].codeHash, owner.deployed, owner.codeHash);
        p[3] = _place("HyperliquidPortfolioMarginLeg", abi.encodePacked(vm.getCode("HyperliquidPortfolioMarginLeg.sol:HyperliquidPortfolioMarginLeg"), abi.encode(Chains.USDC_HYPEREVM, m)));
        vm.revertToState(snap);
        if (was != chainId) vm.chainId(was);
    }

    /// The chain's USDC and its L2 sequencer uptime feed (zero where it has none), as the hub's pieces
    /// take them: on Ethereum and Arbitrum, the hub's only chains.
    function hubFacts(uint256 chainId) public pure returns (address usdc, address sequencer) {
        if (chainId == ETHEREUM) return (Chains.USDC_ETHEREUM, address(0));
        if (chainId == ARBITRUM) return (Chains.USDC_ARBITRUM, Chains.SEQUENCER_ARBITRUM);
        revert("the hub is built on Ethereum and Arbitrum only");
    }

    /// The hub's five pieces at `p[first..first+4]`: its fee, unwind, owner and value modules, then the hub with
    /// them, each built with chain `chainId`'s facts (`hubFacts`). The names are the same on both chains.
    function _hub(Piece[] memory p, uint256 first, uint256 chainId, uint256 n) internal {
        (address usdc, address sequencer) = hubFacts(chainId);
        p[first] = _place("HubFee", abi.encodePacked(released(n, "HubFee"), abi.encode(usdc)));
        p[first + 1] = _place("HubUnwind", abi.encodePacked(released(n, "HubUnwind"), abi.encode(usdc)));
        p[first + 2] = _place("HubOwner", abi.encodePacked(released(n, "HubOwner"), abi.encode(usdc)));
        p[first + 3] = _place("HubValue", abi.encodePacked(released(n, "HubValue"), abi.encode(usdc, sequencer)));
        p[first + 4] = _place(
            "Hub",
            abi.encodePacked(
                released(n, "Hub"),
                abi.encode(
                    usdc,
                    p[first].deployed,
                    p[first].codeHash,
                    p[first + 1].deployed,
                    p[first + 1].codeHash,
                    p[first + 2].deployed,
                    p[first + 2].codeHash,
                    p[first + 3].deployed,
                    p[first + 3].codeHash
                )
            )
        );
    }

    /// One AAVE V3 family leg's seven pieces first `p[first..first+6]`: its six modules, then the leg with them and
    /// the legs' owner module (`p[3]`); each name carries `suffix` (none for Arbitrum's).
    function _family(Piece[] memory p, uint256 first, string memory suffix, AaveDeployment memory d, uint256 n)
        internal
    {
        string[6] memory modules = [
            "AaveV3LegMarket",
            "AaveV3LegUnwindDebt",
            "AaveV3LegUnwindResidue",
            "AaveV3LegReadings",
            "AaveV3LegRewards",
            "AaveV3LegLever"
        ];
        for (uint256 i; i < 6; ++i) {
            p[first + i] = _place(
                string.concat(modules[i], suffix),
                abi.encodePacked(released(n, modules[i]), abi.encode(d))
            );
        }
        p[first + 6] = _place(
            string.concat("AaveV3Leg", suffix),
            abi.encodePacked(released(n, "AaveV3Leg"), abi.encode(d, _modules(p, first)))
        );
    }

    /// The six modules first `p[first..first+5]` and the legs' owner module (`p[3]`), as the AAVE leg takes them.
    function _modules(Piece[] memory p, uint256 first) internal pure returns (AaveModules memory m) {
        (m.market, m.marketHash) = (p[first].deployed, p[first].codeHash);
        (m.unwindDebt, m.unwindDebtHash) = (p[first + 1].deployed, p[first + 1].codeHash);
        (m.unwindResidue, m.unwindResidueHash) = (p[first + 2].deployed, p[first + 2].codeHash);
        (m.readings, m.readingsHash) = (p[first + 3].deployed, p[first + 3].codeHash);
        (m.rewards, m.rewardsHash) = (p[first + 4].deployed, p[first + 4].codeHash);
        (m.owner, m.ownerHash) = (p[3].deployed, p[3].codeHash);
        (m.lever, m.leverHash) = (p[first + 5].deployed, p[first + 5].codeHash);
    }

    /// The throwaway state's world: the deterministic deployer where it is missing, and for the AAVE legs'
    /// pieces what their pools, receivers and wrappers answer their constructors.
    function _stage(uint256 chainId) internal {
        _deployer();
        if (chainId == ARBITRUM) {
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
        } else if (chainId == ETHEREUM) {
            bytes memory aave = type(AaveEthereumAnswers).runtimeCode;
            bytes memory spark = type(SparkAnswers).runtimeCode;
            address[4] memory aaveAt = [
                Chains.AAVE_ETHEREUM,
                Chains.AAVE_ETHEREUM_PROVIDER,
                receiverOf(Chains.AAVE_ETHEREUM, Chains.USDS_PSM),
                Chains.USDS_PSM
            ];
            address[3] memory sparkAt =
                [Chains.SPARK_ETHEREUM, Chains.SPARK_PROVIDER, receiverOf(Chains.SPARK_ETHEREUM, Chains.USDS_PSM)];
            for (uint256 i; i < aaveAt.length; ++i) {
                vm.etch(aaveAt[i], aave);
            }
            for (uint256 i; i < sparkAt.length; ++i) {
                vm.etch(sparkAt[i], spark);
            }
        }
    }

    /// The deterministic deployer, where it is missing.
    function _deployer() internal {
        if (DEPLOYER.code.length == 0) vm.etch(DEPLOYER, Chains.DEPLOYER_RUNTIME);
    }

    /// A piece at its address, deployed there when it is not yet, and its code hash.
    function _place(string memory name, bytes memory init) internal returns (Piece memory p) {
        p.name = name;
        p.init = init;
        p.deployed = _at(saltOf(name), init);
        if (p.deployed.code.length == 0) _create(saltOf(name), init, p.deployed);
        p.codeHash = p.deployed.codehash;
    }

    function _at(bytes32 salt, bytes memory init) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), DEPLOYER, salt, keccak256(init))))));
    }

    function _create(bytes32 salt, bytes memory init, address expected) internal {
        (bool ok, bytes memory ret) = DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok && ret.length == 20 && address(bytes20(ret)) == expected, "the deterministic deployer failed");
    }

    // ── the launch profiles ─────────────────────────────────────────────────────────────────────────

    /// Every `profiles/*.json`, by id ascending (each id `Profiles.entryId(abi.encode(profile))`).
    function profileFiles() public view returns (Profile[] memory out, bytes32[] memory ids) {
        VmSafe.DirEntry[] memory entries = vm.readDir(string.concat(vm.projectRoot(), "/profiles"));
        uint256 n;
        for (uint256 i; i < entries.length; ++i) {
            if (_isJson(entries[i])) ++n;
        }
        out = new Profile[](n);
        ids = new bytes32[](n);
        uint256 k;
        for (uint256 i; i < entries.length; ++i) {
            if (!_isJson(entries[i])) continue;
            Profile memory p = profileFrom(vm.readFile(entries[i].path));
            bytes32 id = Profiles.entryId(abi.encode(p));
            uint256 j = k++;
            while (j > 0 && ids[j - 1] > id) {
                ids[j] = ids[j - 1];
                out[j] = out[j - 1];
                --j;
            }
            ids[j] = id;
            out[j] = p;
        }
    }

    /// Every `profiles/portfolio-margin/*.json`, by id ascending: the portfolio-margin profiles, apart from the first
    /// release's `profileFiles`, which reads the top directory's files only.
    function portfolioMarginProfileFiles() public view returns (Profile[] memory out, bytes32[] memory ids) {
        VmSafe.DirEntry[] memory entries = vm.readDir(string.concat(vm.projectRoot(), "/profiles/portfolio-margin"));
        uint256 n;
        for (uint256 i; i < entries.length; ++i) {
            if (_isJson(entries[i])) ++n;
        }
        out = new Profile[](n);
        ids = new bytes32[](n);
        uint256 k;
        for (uint256 i; i < entries.length; ++i) {
            if (!_isJson(entries[i])) continue;
            Profile memory p = profileFrom(vm.readFile(entries[i].path));
            bytes32 id = Profiles.entryId(abi.encode(p));
            uint256 j = k++;
            while (j > 0 && ids[j - 1] > id) {
                ids[j] = ids[j - 1];
                out[j] = out[j - 1];
                --j;
            }
            ids[j] = id;
            out[j] = p;
        }
    }

    /// One profile file's `.profile`: asset ids by name (`keccak256("dltx.asset." ‖ name)`, "" for none),
    /// words as left-aligned strings, each section's data under `aave`, `hyperliquid` or `portfolioMargin` by its member type.
    function profileFrom(string memory json) public view returns (Profile memory p) {
        p.underlying = _word(vm.parseJsonString(json, ".profile.underlying"));
        for (uint256 i; i < 2; ++i) {
            string memory path = string.concat(".profile.pins[", vm.toString(i), "]");
            p.pins[i] = PricePin({
                asset: _assetId(vm.parseJsonString(json, string.concat(path, ".asset"))),
                kind: uint8(vm.parseJsonUint(json, string.concat(path, ".kind"))),
                feed: vm.parseJsonAddress(json, string.concat(path, ".feed")),
                baseFeed: vm.parseJsonAddress(json, string.concat(path, ".baseFeed")),
                maxAge: uint32(vm.parseJsonUint(json, string.concat(path, ".maxAge")))
            });
        }
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".profile.sections[", vm.toString(n), "]"))) ++n;
        p.sections = new Section[](n);
        for (uint256 i; i < n; ++i) {
            p.sections[i] = _section(json, string.concat(".profile.sections[", vm.toString(i), "]"));
        }
    }

    function _section(string memory json, string memory path) internal pure returns (Section memory s) {
        s.memberType = uint8(vm.parseJsonUint(json, string.concat(path, ".memberType")));
        s.holding = _assetId(vm.parseJsonString(json, string.concat(path, ".holding")));
        if (s.memberType == MemberTypes.HYPERCORE) {
            string memory h = string.concat(path, ".hyperliquid");
            s.data = abi.encode(
                HyperliquidSection({
                    perp: uint32(vm.parseJsonUint(json, string.concat(h, ".perp"))),
                    perpCoin: _word(vm.parseJsonString(json, string.concat(h, ".perpCoin"))),
                    szDecimals: uint8(vm.parseJsonUint(json, string.concat(h, ".szDecimals")))
                })
            );
        } else if (s.memberType == MemberTypes.HYPERLIQUID_PORTFOLIO_MARGIN) {
            s.data = abi.encode(_portfolioMargin(json, string.concat(path, ".portfolioMargin")));
        } else if (
            s.memberType == MemberTypes.AAVE_V3_ARBITRUM || s.memberType == MemberTypes.AAVE_V3_ETHEREUM
                || s.memberType == MemberTypes.SPARK_ETHEREUM
        ) {
            s.data = abi.encode(_aave(json, string.concat(path, ".aave")));
        } else {
            revert("a profile section names no leg type");
        }
    }

    function _portfolioMargin(string memory json, string memory a) internal pure returns (HyperliquidPortfolioMarginSection memory s) {
        s.perp = uint32(vm.parseJsonUint(json, string.concat(a, ".perp")));
        s.perpCoin = _word(vm.parseJsonString(json, string.concat(a, ".perpCoin")));
        s.perpSzDecimals = uint8(vm.parseJsonUint(json, string.concat(a, ".perpSzDecimals")));
        s.spotPair = uint32(vm.parseJsonUint(json, string.concat(a, ".spotPair")));
        s.spotToken = uint64(vm.parseJsonUint(json, string.concat(a, ".spotToken")));
        s.spotSzDecimals = uint8(vm.parseJsonUint(json, string.concat(a, ".spotSzDecimals")));
        s.maxShortNtlCeil = uint64(vm.parseJsonUint(json, string.concat(a, ".maxShortNtlCeil")));
        s.maxOrderSz = uint64(vm.parseJsonUint(json, string.concat(a, ".maxOrderSz")));
    }

    function _aave(string memory json, string memory a) internal pure returns (AaveSection memory s) {
        s.asset = vm.parseJsonAddress(json, string.concat(a, ".asset"));
        s.assetDecimals = uint8(vm.parseJsonUint(json, string.concat(a, ".assetDecimals")));
        s.aAsset = vm.parseJsonAddress(json, string.concat(a, ".aAsset"));
        s.assetIsToken0 = vm.parseJsonBool(json, string.concat(a, ".assetIsToken0"));
        s.minBoundBp = uint16(vm.parseJsonUint(json, string.concat(a, ".minBoundBp")));
        s.rateFeed = vm.parseJsonAddress(json, string.concat(a, ".rateFeed"));
        s.rateDescription = _word(vm.parseJsonString(json, string.concat(a, ".rateDescription")));
        s.rateMaxAge = uint32(vm.parseJsonUint(json, string.concat(a, ".rateMaxAge")));
        s.assetToPeg = vm.parseJsonAddress(json, string.concat(a, ".assetToPeg"));
        s.pegToBase = vm.parseJsonAddress(json, string.concat(a, ".pegToBase"));
        s.sourceMaxAge = uint32(vm.parseJsonUint(json, string.concat(a, ".sourceMaxAge")));
    }

    function _isJson(VmSafe.DirEntry memory e) internal pure returns (bool) {
        bytes memory s = bytes(e.path);
        uint256 n = s.length;
        return !e.isDir && n > 5 && s[n - 5] == "." && s[n - 4] == "j" && s[n - 3] == "s" && s[n - 2] == "o"
            && s[n - 1] == "n";
    }

    function _assetId(string memory name) internal pure returns (bytes32) {
        if (bytes(name).length == 0) return bytes32(0);
        return keccak256(abi.encodePacked("dltx.asset.", name));
    }

    function _word(string memory s) internal pure returns (bytes32 w) {
        bool fits;
        (w, fits) = Profiles.word(s);
        require(fits, "a profile word is longer than 32 bytes");
    }
}
