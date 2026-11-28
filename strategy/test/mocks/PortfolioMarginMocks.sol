// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {CoreState, MockERC20} from "./Mocks.sol";
import {HyperCore} from "../../src/lib/HyperCore.sol";

/// Circle's CoreDepositWallet for the portfolio-margin leg, etched at its address: takes the USDC,
/// records the deposit and its destination dex, and makes the depositor's HyperCore account exist, as a
/// first USDC deposit does.
contract PortfolioMarginDepositWallet {
    address internal constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    uint256 public lastAmount;
    uint32 public lastDex;
    address public lastFrom;

    function deposit(uint256 amount, uint32 dex) external {
        MockERC20(USDC).transferFrom(msg.sender, address(this), amount);
        (lastAmount, lastDex, lastFrom) = (amount, dex, msg.sender);
        CoreState(STATE).setExists(msg.sender, true);
    }
}

/// HyperCore's portfolio-margin reads beyond what `CoreState` answers: the borrow-lend reserve's whole
/// state, any read precompile refused on demand, and every capped read made to cost its whole cap.
/// Etched at a fixed address beside `CoreState`.
contract PortfolioMarginCoreState {
    struct Reserve {
        uint64 balance;
        uint64 utilization;
        uint64 oraclePx;
        uint64 ltvX1e4;
        uint64 totalSupplied;
        uint64 totalBorrowed;
        bool set;
    }

    mapping(uint64 => Reserve) public reserves;
    mapping(address => bool) public refused;
    bool public atCap;

    /// A reserve's balance, ltv and oracle price (the other words zero).
    function setReserve(uint64 token, uint64 balance, uint64 ltvX1e4, uint64 oraclePx) external {
        reserves[token] = Reserve(balance, 0, oraclePx, ltvX1e4, 0, 0, true);
    }

    /// Precompile `px` refuses every read (`true`) or answers again (`false`).
    function setRefused(address px, bool r) external {
        refused[px] = r;
    }

    /// Every capped read answered, then burnt down to its cap (`true`), or answered at its own cost.
    function setAtCap(bool c) external {
        atCap = c;
    }
}

/// Etched at each read precompile in place of `PrecompileStub`: refuses while `PortfolioMarginCoreState` says so, as
/// HyperEVM refuses a read (spending the frame's whole allowance); answers the reserve (0x812) of a token
/// `PortfolioMarginCoreState` holds whole, and forwards every other read to `CoreState`; at cap, burns a capped read's
/// frame down to `KEPT` before it returns.
contract PortfolioMarginPrecompileStub {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    address internal constant PORTFOLIO_MARGIN_STATE = 0x00000000000000000000000000000000c0eC0dE1;
    uint256 internal constant KEPT = 100;

    fallback(bytes calldata input) external returns (bytes memory) {
        bool capped = gasleft() <= HyperCore.READ_GAS;
        PortfolioMarginCoreState portfolioMargin = PortfolioMarginCoreState(PORTFOLIO_MARGIN_STATE);
        if (portfolioMargin.refused(address(this))) {
            assembly ("memory-safe") {
                invalid()
            }
        }
        bytes memory out = _answer(portfolioMargin, input);
        if (capped && portfolioMargin.atCap()) {
            assembly ("memory-safe") {
                for { let i := 0 } and(gt(gas(), KEPT), lt(i, 20000)) { i := add(i, 1) } {}
                return(add(out, 0x20), mload(out))
            }
        }
        return out;
    }

    function _answer(PortfolioMarginCoreState portfolioMargin, bytes calldata input) internal view returns (bytes memory) {
        if (uint160(address(this)) == 0x812) {
            (uint64 balance, uint64 util, uint64 px, uint64 ltv, uint64 supplied, uint64 borrowed, bool set) =
                portfolioMargin.reserves(abi.decode(input, (uint64)));
            if (set) return abi.encode(uint64(0), uint64(0), balance, util, px, ltv, supplied, borrowed);
        }
        (bool ok, bytes memory out) = CoreState(STATE).answer(address(this), input);
        if (!ok) revert("precompile error");
        return out;
    }
}
