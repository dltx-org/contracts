// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

/// `CoreState`'s portfolio-margin state and setters, kept apart from the mock's file; `CoreState`'s
/// `answer` reads them.
abstract contract CoreStatePortfolioMargin {
    // the borrow-lend user (0x811) and reserve (0x812), a spot pair's price (0x808) and
    // each account's abstraction as action 16 set it (0: never set)
    struct BorrowLend {
        uint64 borrow;
        uint64 supply;
        bool present; // the account holds state in the token: else the read fails, as the venue's does
    }

    struct Reserve {
        uint64 ltvX1e4;
        uint64 oraclePx;
    }

    mapping(address => mapping(uint64 => BorrowLend)) public borrowLends;
    mapping(address => mapping(uint64 => bool)) public borrowLendRefused;
    mapping(uint64 => Reserve) public reserves;
    mapping(uint32 => uint64) public spotPxOf;
    mapping(address => uint8) public abstraction;

    function setBorrowLend(address u, uint64 token, uint64 borrow, uint64 supply) external {
        borrowLends[u][token] = BorrowLend(borrow, supply, true);
    }

    function setBorrowLendEmpty(address u, uint64 token) external {
        borrowLends[u][token] = BorrowLend(0, 0, true);
    }

    function setBorrowLendRefused(address u, uint64 token) external {
        borrowLendRefused[u][token] = true;
    }

    function setReserve(uint64 token, uint64 ltvX1e4, uint64 oraclePx) external {
        reserves[token] = Reserve(ltvX1e4, oraclePx);
    }

    function setSpotPx(uint32 pair, uint64 px) external {
        spotPxOf[pair] = px;
    }

    function setAbstraction(address u, uint8 mode) external {
        abstraction[u] = mode;
    }
}
