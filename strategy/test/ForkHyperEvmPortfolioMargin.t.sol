// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Chains} from "../script/Chains.sol";
import {PerpInfoFork} from "./fixtures/ForkWorld.sol";

/*
 * The portfolio-margin leg's reads, as HyperCore's own node answers them: HYPE's perp facts (0x80a), an
 * account's borrow and supply of a token (0x811), a token's reserve (0x812) and the spot pair's price
 * (0x808). The read precompiles do not run inside an EVM fork, so each answer is the node's own, asked
 * through its JSON-RPC at the latest block, read only: nothing is sent. The account is one that holds
 * lending state on HyperCore, so the loan reads are tested for their layout. Runs on `HYPEREVM_RPC_URL`; with none set it
 * falls back to the public endpoint and still runs, as the other HyperEVM fork suites do, and is skipped
 * only when no node answers.
 */
contract ForkHyperEvmPortfolioMarginTest is Test {
    string internal constant HYPEREVM_PUBLIC = "https://rpc.hyperliquid.xyz/evm";
    /// An account that holds lending state on HyperCore, whose reads are tested for their layout.
    address internal constant HOLDER = 0x666A4Aa57394e1AC01a05Bd9F5a865b7711b14ED;

    bool internal live;

    function setUp() public {
        string memory url = vm.envOr("HYPEREVM_RPC_URL", string(""));
        if (bytes(url).length == 0) url = HYPEREVM_PUBLIC;
        try vm.createSelectFork(url) returns (uint256) {
            live = true;
        } catch {
            live = false;
        }
    }

    modifier onNode() {
        if (!live) vm.skip(true);
        _;
    }

    /// The node's answer of precompile `px` to `input`, at its latest block.
    function nodeCall(uint160 px, bytes memory input) public returns (bytes memory) {
        string memory params =
            string.concat('[{"to":"', vm.toString(address(px)), '","data":"', vm.toString(input), '"},"latest"]');
        return vm.rpc("eth_call", params);
    }

    /// HYPE's perp: index 159, coin HYPE, 2 size decimals, 10 times at most.
    function test_hypesPerpFacts() public onNode {
        PerpInfoFork memory info = abi.decode(nodeCall(0x80a, abi.encode(Chains.HYPE_PERP)), (PerpInfoFork));
        assertEq(info.coin, "HYPE");
        assertEq(info.szDecimals, 2);
        assertEq(info.maxLeverage, 10, "the perp's maximum leverage is the leg's compiled one");
        assertFalse(info.onlyIsolated);
    }

    /// The pair 107's price, in 10^-6 USD per HYPE unit, is the perp oracle's (in 10^-4) within 5 %.
    function test_theSpotPairPriceReadsInMicroDollars() public onNode {
        uint256 spot = abi.decode(nodeCall(0x808, abi.encode(Chains.HYPE_SPOT_PAIR)), (uint256));
        uint256 oracle = abi.decode(nodeCall(0x807, abi.encode(Chains.HYPE_PERP)), (uint256));
        assertGt(spot, 0);
        assertGt(oracle, 0);
        // the spot price x 10^6 = the oracle x 10^4 x 100 (sizes are 2 decimals): equal scales of USD
        uint256 a = spot / 100;
        uint256 gap = a > oracle ? a - oracle : oracle - a;
        assertLt(gap * 20, oracle, "the pair's price is within 5 % of the perp oracle");
    }

    /// A token's reserve is eight words: HYPE's ltv in 10^-4 is above zero and below one, its oracle price
    /// is set; USDC's reserve answers too.
    function test_aReservesLayout() public onNode {
        uint64[2] memory tokens = [Chains.HYPE_TOKEN, 0];
        for (uint256 i; i < 2; ++i) {
            bytes memory out = nodeCall(0x812, abi.encode(tokens[i]));
            assertEq(out.length, 256, "eight words");
            uint256[8] memory w = abi.decode(out, (uint256[8]));
            // borrowYearlyRate, supplyYearlyRate, balance, utilization, oraclePx, ltv, totalSupplied, totalBorrowed
            assertGt(w[4], 0, "an oracle price");
            assertLe(w[5], 10_000, "ltv in 10^-4");
            assertGe(w[6], w[7], "no more is borrowed than supplied");
            if (i == 0) {
                assertGt(w[5], 0, "HYPE counts as collateral");
                assertLt(w[5], 10_000);
            }
        }
    }

    /// The loan read is four words: borrow basis, borrow value, supply basis and supply value, in 8
    /// decimals. The probe contract holds lending state in at least one of USDC and HYPE, so at least
    /// one of the two reads must answer (both reverting fails the test); each answer is decoded in full
    /// and its values must agree (no value without its basis, all within 64 bits). A loan itself is
    /// covered by the unit tests, which use words measured on the live venue.
    function test_anAccountsLoanReadsDecode() public onNode {
        uint64[2] memory tokens = [Chains.HYPE_TOKEN, 0];
        uint256 answered;
        for (uint256 i; i < 2; ++i) {
            bytes memory out;
            try this.nodeCall(0x811, abi.encode(HOLDER, tokens[i])) returns (bytes memory o) {
                out = o;
            } catch {
                continue;
            }
            ++answered;
            assertEq(out.length, 128, "four words");
            (uint256 borrowBasis, uint256 borrowValue, uint256 supplyBasis, uint256 supplyValue) =
                abi.decode(out, (uint256, uint256, uint256, uint256));
            assertLe(borrowBasis, type(uint64).max);
            assertLe(borrowValue, type(uint64).max);
            assertLe(supplyBasis, type(uint64).max);
            assertLe(supplyValue, type(uint64).max);
            if (borrowBasis == 0) assertEq(borrowValue, 0, "no borrow value without a basis");
            if (supplyBasis == 0) assertEq(supplyValue, 0, "no supply value without a basis");
        }
        assertGt(answered, 0, "the probe's lending state answers for USDC or HYPE");
    }
}
