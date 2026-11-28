// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ICoreWriter} from "../interfaces/Protocols.sol";
import {HyperCore} from "./HyperCore.sol";

/*
 * HyperCore reads and actions of a portfolio-margin account, beside `HyperCore`.
 *
 * Every reader is capped at `HyperCore.READ_GAS` and never reverts: it answers `ok = false` when the
 * precompile fails or answers fewer words than its layout.
 *
 * Layouts (words of 32 bytes):
 * - spot price (0x808), input a spot pair: the price, in 10^-(8 - szDecimals) of the quote per base;
 * - borrow-lend user (0x811), input (user, token): borrow basis, borrow value, supply basis, supply
 *   value, in the token's 8 decimals; it fails for a token the account has no state in;
 * - borrow-lend reserve (0x812), input a token: borrow rate, supply rate, balance, utilization, oracle
 *   price, ltv (x 10^4), total supplied, total borrowed. USDC's oracle price is the integer 1;
 * - spot info (0x80b), input a spot pair: its name and its two tokens, base then quote;
 * - token info (0x80c), input a token: `TokenInfo`, read only at a leg's creation.
 */
library HyperCorePortfolioMargin {
    address internal constant PX_SPOT_PX = 0x0000000000000000000000000000000000000808;
    address internal constant PX_BORROW_LEND_USER = 0x0000000000000000000000000000000000000811;
    address internal constant PX_BORROW_LEND_RESERVE = 0x0000000000000000000000000000000000000812;
    address internal constant PX_SPOT_INFO = 0x000000000000000000000000000000000000080b;
    address internal constant PX_TOKEN_INFO = 0x000000000000000000000000000000000000080C;

    struct SpotInfo {
        string name;
        uint64[2] tokens; // the base, then the quote
    }

    struct TokenInfo {
        string name;
        uint64[] spots;
        uint64 deployerTradingFeeShare;
        address deployer;
        address evmContract;
        uint8 szDecimals;
        uint8 weiDecimals;
        int8 evmExtraWeiDecimals;
    }

    /// Action 16's modes: the standard account and the portfolio-margin account.
    uint8 internal constant STANDARD = 1;
    uint8 internal constant PORTFOLIO_MARGIN = 3;

    /// A spot pair's price, never reverting.
    function trySpotPx(uint32 pair) internal view returns (bool ok, uint64 px) {
        bytes memory out;
        (ok, out) = PX_SPOT_PX.staticcall{gas: HyperCore.READ_GAS}(abi.encode(pair));
        if (!ok || out.length < 32) return (false, 0);
        uint256 v;
        assembly ("memory-safe") {
            v := mload(add(out, 32))
        }
        if (v > type(uint64).max) return (false, 0);
        return (true, uint64(v));
    }

    /// An account's borrow value and supply value of a token (8 decimals), never reverting.
    function tryBorrowLend(address user, uint64 token) internal view returns (bool ok, uint64 borrow, uint64 supply) {
        bytes memory out;
        (ok, out) = PX_BORROW_LEND_USER.staticcall{gas: HyperCore.READ_GAS}(abi.encode(user, token));
        if (!ok || out.length < 128) return (false, 0, 0);
        uint256 b;
        uint256 s;
        assembly ("memory-safe") {
            b := mload(add(out, 64))
            s := mload(add(out, 128))
        }
        if (b > type(uint64).max || s > type(uint64).max) return (false, 0, 0);
        return (true, uint64(b), uint64(s));
    }

    /// A token's reserve: its ltv (x 10^4) and its oracle price, never reverting.
    function tryReserve(uint64 token) internal view returns (bool ok, uint64 ltvX1e4, uint64 oraclePx) {
        bytes memory out;
        (ok, out) = PX_BORROW_LEND_RESERVE.staticcall{gas: HyperCore.READ_GAS}(abi.encode(token));
        if (!ok || out.length < 256) return (false, 0, 0);
        uint256 px;
        uint256 ltv;
        assembly ("memory-safe") {
            px := mload(add(out, 160))
            ltv := mload(add(out, 192))
        }
        if (px > type(uint64).max || ltv > type(uint64).max) return (false, 0, 0);
        return (true, uint64(ltv), uint64(px));
    }

    /// A token's reserve: its ltv (x 10^4, the layout's sixth word) and its balance (the third word: what
    /// the reserve holds and can lend, in the token's 8 decimals), never reverting.
    function tryReserveBalance(uint64 token) internal view returns (bool ok, uint64 ltvX1e4, uint64 balance) {
        bytes memory out;
        (ok, out) = PX_BORROW_LEND_RESERVE.staticcall{gas: HyperCore.READ_GAS}(abi.encode(token));
        if (!ok || out.length < 256) return (false, 0, 0);
        uint256 b;
        uint256 ltv;
        assembly ("memory-safe") {
            b := mload(add(out, 96))
            ltv := mload(add(out, 192))
        }
        if (b > type(uint64).max || ltv > type(uint64).max) return (false, 0, 0);
        return (true, uint64(ltv), uint64(b));
    }

    /// Action 16: `setAbstraction` of this account to `mode` (`STANDARD` or `PORTFOLIO_MARGIN`).
    function setAbstraction(uint8 mode) internal {
        ICoreWriter(HyperCore.CORE_WRITER)
            .sendRawAction(abi.encodePacked(uint8(1), uint24(16), abi.encode(address(this), mode)));
    }
}
