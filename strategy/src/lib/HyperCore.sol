// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ICoreWriter} from "../interfaces/Protocols.sol";

/*
 * HyperCore from HyperEVM: the read precompiles and CoreWriter's actions, with their encodings and the
 * precompile layouts.
 *
 * Units:
 * - perp sizes (`position.szi`) in 10^-szDecimals; perp prices (oracle, mark) in 10^-(6 - szDecimals);
 * - spot balances in the token's wei (8 decimals for USDC and HYPE);
 * - margin figures (withdrawable, margin summary) in USD × 1e6; CoreWriter 7's `ntl` likewise;
 * - an order's price and size in 1e8 × the human value.
 */
library HyperCore {
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;

    address internal constant PX_POSITION = 0x0000000000000000000000000000000000000800;
    address internal constant PX_SPOT_BALANCE = 0x0000000000000000000000000000000000000801;
    address internal constant PX_WITHDRAWABLE = 0x0000000000000000000000000000000000000803;
    address internal constant PX_MARK = 0x0000000000000000000000000000000000000806;
    address internal constant PX_ORACLE = 0x0000000000000000000000000000000000000807;
    address internal constant PX_L1_BLOCK = 0x0000000000000000000000000000000000000809;
    address internal constant PX_PERP_ASSET_INFO = 0x000000000000000000000000000000000000080a;
    address internal constant PX_MARGIN_SUMMARY = 0x000000000000000000000000000000000000080F;
    address internal constant PX_CORE_USER_EXISTS = 0x0000000000000000000000000000000000000810;

    /// The spot "DEX" in `sendAsset`.
    uint32 internal constant SPOT_DEX = type(uint32).max;
    uint8 internal constant TIF_IOC = 3;

    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct SpotBalance {
        uint64 total;
        uint64 hold;
        uint64 entryNtl;
    }

    struct MarginSummary {
        int64 accountValue;
        uint64 marginUsed;
        uint64 ntlPos;
        int64 rawUsd;
    }

    struct PerpAssetInfo {
        string coin;
        uint32 marginTableId;
        uint8 szDecimals;
        uint8 maxLeverage;
        bool onlyIsolated;
    }

    error PrecompileFailed(address precompile);

    /// The gas a non-reverting read may spend. A read HyperCore answers costs its caller at most about
    /// 11,000 (`perpAssetInfo`, whose answer carries the coin's name, is the dearest; the others 2,400 to
    /// 9,000). A read HyperCore refuses (an unknown or delisted perp, token or DEX) spends its whole
    /// allowance, so the cap is what a refused read costs: uncapped, it would leave the rest of the call
    /// 1/64 of its gas, and every call that makes several of them must fit half of HyperEVM's small block
    /// with each of its capped reads refused.
    uint256 internal constant READ_GAS = 25_000;

    // ── reads ────────────────────────────────────────────────────────────────────────────────────────

    function _read(address precompile, bytes memory input) private view returns (bytes memory out) {
        bool ok;
        (ok, out) = precompile.staticcall(input);
        if (!ok || out.length == 0) revert PrecompileFailed(precompile);
    }

    function position(address user, uint32 perp) internal view returns (Position memory) {
        return abi.decode(_read(PX_POSITION, abi.encode(user, uint16(perp))), (Position));
    }

    /// `position`, never reverting: false when the precompile fails (an unknown or delisted perp), so an
    /// exit can go on under its gate.
    function tryPosition(address user, uint32 perp) internal view returns (bool ok, Position memory p) {
        bytes memory out;
        (ok, out) = PX_POSITION.staticcall{gas: READ_GAS}(abi.encode(user, uint16(perp)));
        if (!ok || out.length < 160) return (false, p);
        p = abi.decode(out, (Position));
    }

    function spotBalance(address user, uint64 token) internal view returns (SpotBalance memory) {
        return abi.decode(_read(PX_SPOT_BALANCE, abi.encode(user, token)), (SpotBalance));
    }

    /// What can move or be sold: total − hold.
    function spotAvailable(address user, uint64 token) internal view returns (uint64) {
        SpotBalance memory b = spotBalance(user, token);
        unchecked {
            return b.total > b.hold ? b.total - b.hold : 0; // a hold read above the total: nothing, never a revert
        }
    }

    /// `spotBalance`, never reverting: false when the precompile fails or answers short.
    function trySpotBalance(address user, uint64 token) internal view returns (bool ok, uint64 total, uint64 hold) {
        bytes memory out;
        (ok, out) = PX_SPOT_BALANCE.staticcall{gas: READ_GAS}(abi.encode(user, token));
        if (!ok || out.length < 96) return (false, 0, 0);
        uint256 t;
        uint256 h;
        assembly ("memory-safe") {
            t := mload(add(out, 32))
            h := mload(add(out, 64))
        }
        if (t > type(uint64).max || h > type(uint64).max) return (false, 0, 0);
        return (true, uint64(t), uint64(h));
    }

    /// DEX 0's withdrawable margin (USD × 1e6), never reverting: 0 when the precompile fails.
    function tryWithdrawable(address user) internal view returns (uint64 w) {
        (bool ok, bytes memory out) = PX_WITHDRAWABLE.staticcall{gas: READ_GAS}(abi.encode(user));
        if (!ok || out.length < 32) return 0;
        uint256 v = abi.decode(out, (uint256));
        if (v <= type(uint64).max) w = uint64(v);
    }

    /// A DEX 0 perp's mark price, the price `accountValue` holds its positions at
    /// (`rawUsd + szi × markPx == accountValue` to 1e-6 USD in both account modes).
    function markPx(uint32 perp) internal view returns (uint64) {
        return abi.decode(_read(PX_MARK, abi.encode(perp)), (uint64));
    }

    function oraclePx(uint32 perp) internal view returns (uint64) {
        return abi.decode(_read(PX_ORACLE, abi.encode(perp)), (uint64));
    }

    /// HyperCore's own block number: the clock of the contract route's window,
    /// which stops when HyperCore does. A 0 is a failed read:
    /// the window would record "never" and stay open.
    function l1BlockNumber() internal view returns (uint64 n) {
        n = abi.decode(_read(PX_L1_BLOCK, ""), (uint64));
        if (n == 0) revert PrecompileFailed(PX_L1_BLOCK);
    }

    /// `l1BlockNumber`, never reverting: 0 when the read fails.
    function tryL1BlockNumber() internal view returns (uint64 n) {
        (bool ok, bytes memory out) = PX_L1_BLOCK.staticcall{gas: READ_GAS}("");
        if (!ok || out.length < 32) return 0;
        uint256 v = abi.decode(out, (uint256));
        if (v <= type(uint64).max) n = uint64(v);
    }

    function perpSzDecimals(uint32 perp) internal view returns (uint8) {
        return abi.decode(_read(PX_PERP_ASSET_INFO, abi.encode(perp)), (PerpAssetInfo)).szDecimals;
    }

    /// A perp's price at `precompile` (`PX_MARK` or `PX_ORACLE`), never reverting: 0 when the read fails, as
    /// a delisted perp's may, so an exit goes on past a perp it can't price.
    function tryPx(address precompile, uint32 perp) internal view returns (uint64 px) {
        (bool ok, bytes memory out) = precompile.staticcall{gas: READ_GAS}(abi.encode(perp));
        if (!ok || out.length < 32) return 0;
        uint256 v = abi.decode(out, (uint256));
        if (v <= type(uint64).max) px = uint64(v);
    }

    /// A perp's size decimals and max leverage, never reverting: `maxLev` 0 when the read fails or shows
    /// what no perp has (a max leverage of 0, over 6 size decimals), or when the answer's first word is not
    /// the struct's offset 0x20 (the fields would not be where they are read). Read from the answer's head (the
    /// struct's offset, `coin`'s offset, `marginTableId`, `szDecimals`, `maxLeverage`): the coin is not
    /// decoded, so no answer can make it revert.
    function tryPerpInfo(uint32 perp) internal view returns (uint8 szd, uint8 maxLev) {
        (bool ok, bytes memory out) = PX_PERP_ASSET_INFO.staticcall{gas: READ_GAS}(abi.encode(perp));
        if (!ok || out.length < 160) return (0, 0);
        uint256 head;
        uint256 s;
        uint256 l;
        assembly ("memory-safe") {
            head := mload(add(out, 32))
            s := mload(add(out, 128))
            l := mload(add(out, 160))
        }
        // the tuple holds a string: its encoding starts with the offset 0x20, else the fields aren't where read
        if (head != 0x20 || s > 6 || l == 0 || l > type(uint8).max) return (0, 0);
        return (uint8(s), uint8(l));
    }

    /// One perp DEX's summary for `user`; `ok` false when the precompile refuses the DEX.
    function marginSummary(uint32 dex, address user) internal view returns (bool ok, MarginSummary memory m) {
        bytes memory out;
        (ok, out) = PX_MARGIN_SUMMARY.staticcall{gas: READ_GAS}(abi.encode(dex, user));
        if (!ok || out.length < 128) return (false, m);
        m = abi.decode(out, (MarginSummary));
    }

    function coreUserExists(address user) internal view returns (bool) {
        return abi.decode(_read(PX_CORE_USER_EXISTS, abi.encode(user)), (bool));
    }

    // ── CoreWriter: version byte 1, a 3-byte action id, then the ABI-encoded fields ────────────────────

    function _send(uint24 id, bytes memory fields) private {
        ICoreWriter(CORE_WRITER).sendRawAction(abi.encodePacked(uint8(1), id, fields));
    }

    /// Action 1: an IOC limit order, under client id `cloid` (0: none).
    function orderIoc(uint32 asset, bool isBuy, uint64 px, uint64 sz, bool reduceOnly, uint128 cloid) internal {
        _send(1, abi.encode(asset, isBuy, px, sz, reduceOnly, TIF_IOC, cloid));
    }

    function usdClassTransfer(uint64 ntl, bool toPerp) internal {
        _send(7, abi.encode(ntl, toPerp));
    }

    /// Action 13: `sendAsset` (destination, sub-account none, source DEX, destination DEX, token, wei).
    function sendAsset(address to, uint32 srcDex, uint32 dstDex, uint64 token, uint64 amountWei) internal {
        _send(13, abi.encode(to, address(0), srcDex, dstDex, token, amountWei));
    }

    /// Action 16's standard account mode (`disabled`): the perp's margin and spot kept apart, each
    /// precompile read meaning what this code reads it as.
    uint8 internal constant ABSTRACTION_STANDARD = 1;

    /// Action 16: `setAbstraction` (the account, its mode), always to `ABSTRACTION_STANDARD`: the only mode
    /// this code sets.
    function setStandardMode(address user) internal {
        _send(16, abi.encode(user, ABSTRACTION_STANDARD));
    }

    /// The one name an agent of this code is ever approved under: the keyless referral agent's. A later
    /// approval under it replaces the agent it named.
    string internal constant REFERRAL_AGENT_NAME = "dltx-referral";

    /// Action 9: `addApiWallet` (the agent, its name), always under `REFERRAL_AGENT_NAME`: the only agent
    /// action this code sends.
    function approveReferralAgent(address agent) internal {
        _send(9, abi.encode(agent, REFERRAL_AGENT_NAME));
    }

    // ── prices ───────────────────────────────────────────────────────────────────────────────────────

    /// `px1e8` (1e8 × the human price) moved by `bp` against the trade (a buy pays more, a sale gets
    /// less), then rounded to a price Hyperliquid accepts — at most 5 significant figures (an integer
    /// price always) and at most `maxDecimals` decimals — in the direction that keeps the bound:
    /// down for a buy's ceiling, up for a sale's floor. An invalid price would be dropped silently.
    function boundedPx(uint256 px1e8, uint256 bp, bool isBuy, uint256 maxDecimals) internal pure returns (uint64) {
        uint256 raw = isBuy ? px1e8 * (10_000 + bp) / 10_000 : px1e8 * (10_000 - bp) / 10_000;
        return roundPx(raw, maxDecimals, !isBuy);
    }

    function roundPx(uint256 px1e8, uint256 maxDecimals, bool up) internal pure returns (uint64) {
        uint256 step = 10 ** (8 - maxDecimals);
        uint256 digits;
        for (uint256 v = px1e8; v != 0; v /= 10) digits++;
        if (digits > 5) {
            uint256 sig = 10 ** (digits - 5);
            if (sig > 1e8) sig = 1e8; // an integer price is always accepted
            if (sig > step) step = sig;
        }
        uint256 r = px1e8 / step * step;
        if (up && r < px1e8) r += step;
        return uint64(r); // a zero price is refused by Hyperliquid: never a looser bound

    }
}
