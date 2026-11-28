// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {CoreStatePortfolioMargin} from "./CoreStatePortfolioMargin.sol";

/*
 * Test doubles. Everything here is test-only; nothing is deployed.
 */

/// An ERC-20 with decimals, for an asset profile's token and aToken.
contract MockToken {
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(uint8 d) {
        decimals = d;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function burn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// A Uniswap V3 pool's `slot0`, settable (the leg's band reads it).
contract MockSlot0 {
    uint160 public sqrtPriceX96;

    function setPrice(uint160 p) external {
        sqrtPriceX96 = p;
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, 0, 0, 0, 0, 0, true);
    }
}

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public frozen; // USDC's issuer blocks an address: every transfer to it, and every approval of it or by it, reverts

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    /// A token-level event the holder didn't cause (a balance below `booked`).
    function burn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
    }

    function setFrozen(address a, bool f) external {
        frozen[a] = f;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        require(!frozen[msg.sender] && !frozen[spender], "frozen");
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(!frozen[to], "frozen");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(!frozen[to], "frozen");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// `MockERC20` with USDC's EIP-2612 `permit` ("USD Coin", version "2"), its domain from its own address
/// and the chain, so it works once etched at a USDC's address over a `MockERC20` (its storage extends it).
contract MockPermitERC20 is MockERC20 {
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    mapping(address => uint256) public nonces;

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("USD Coin"),
                keccak256("2"),
                block.chainid,
                address(this)
            )
        );
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(block.timestamp <= deadline, "expired");
        bytes32 h = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner]++, deadline));
        address signer = ecrecover(keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), h)), v, r, s);
        require(signer != address(0) && signer == owner, "permit");
        allowance[owner][spender] = value;
    }
}

/// Circle's addresses, the same on every chain, and each chain's USDC by its Circle domain.
library CircleTest {
    address internal constant TRANSMITTER = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    address internal constant MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    address internal constant USDC_ETHEREUM = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDC_ARBITRUM = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant USDC_HYPEREVM = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;

    function usdcOf(uint32 domain) internal pure returns (address) {
        if (domain == 0) return USDC_ETHEREUM;
        if (domain == 3) return USDC_ARBITRUM;
        if (domain == 19) return USDC_HYPEREVM;
        revert("unknown domain");
    }
}

/// Circle's MessageTransmitterV2, etched at its address and shared by every chain of the test world:
/// `localDomain` is the chain the world is on. Messages and burns (queued by the messenger) wait in one
/// outbox, in send order; `relay(i)` delivers item `i` on its destination, a message to its recipient's
/// handler at its finality, a burn by the messenger's mint. Pausable, sends and relays alike.
contract MockTransmitter {
    uint32 public localDomain;
    bool public paused;

    struct Sent {
        uint32 sourceDomain;
        uint32 destinationDomain;
        bytes32 recipient;
        bytes32 destinationCaller;
        uint32 minFinalityThreshold;
        bytes body;
        address sender;
    }

    /// One outbox entry: a message (`_sent[index]`) or a burn (the messenger's `burn(index)`).
    struct Item {
        bool isBurn;
        uint256 index;
        uint32 destinationDomain;
        bytes32 destinationCaller; // zero: anyone may relay it
        bool delivered;
    }

    Sent[] internal _sent;
    Item[] internal _items;

    function setLocalDomain(uint32 d) external {
        localDomain = d;
    }

    function setPaused(bool p) external {
        paused = p;
    }

    /// Circle's V2 event: the message as relayed, its 148-byte header then its body.
    event MessageSent(bytes message);

    /// Whether a send emits Circle's `MessageSent`, metered (the gas bar's worlds): off, a send costs
    /// nothing, and a test that counts logs sees none of the transmitter's.
    bool public metered;

    function setMetered(bool m) external {
        metered = m;
    }

    /// Queues a message. Its bookkeeping is not metered: Circle's own `sendMessage` only emits an event,
    /// far cheaper than this outbox's storage, and a member tries a message with a gas limit sized for
    /// Circle's. When `metered`, that event is emitted, metered, so a send costs about what Circle's does.
    function sendMessage(uint32 d, bytes32 r, bytes32 c, uint32 f, bytes calldata body) external {
        require(!paused, "Pausable: paused");
        require(d != localDomain, "Domain is local domain");
        require(r != bytes32(0), "Recipient must be nonzero");
        Vm cheats = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
        cheats.pauseGasMetering();
        _sent.push(Sent(localDomain, d, r, c, f, body, msg.sender));
        _items.push(Item(false, _sent.length - 1, d, c, false));
        bool emitting = metered;
        cheats.resumeGasMetering();
        if (!emitting) return;
        emit MessageSent(
            abi.encodePacked(
                uint32(1), localDomain, d, bytes32(0), bytes32(uint256(uint160(msg.sender))), r, c, f, uint32(0), body
            )
        );
    }

    /// The messenger queues its burn `index` behind every message sent before it.
    function queueBurn(uint256 index, uint32 destinationDomain, bytes32 destinationCaller) external {
        require(msg.sender == CircleTest.MESSENGER, "messenger only");
        _items.push(Item(true, index, destinationDomain, destinationCaller, false));
    }

    function sentCount() external view returns (uint256) {
        return _sent.length;
    }

    function sent(uint256 i) external view returns (Sent memory) {
        return _sent[i];
    }

    function itemCount() external view returns (uint256) {
        return _items.length;
    }

    function item(uint256 i) external view returns (Item memory) {
        return _items[i];
    }

    /// Delivers outbox item `i` once, on its destination chain: a message at finality 2000 to the
    /// finalized handler when its threshold asks for 2000, else at 1000 to the unfinalized one; a burn is
    /// minted by the messenger. Only an item's destination caller may relay it, when it names one.
    function relay(uint256 i) external {
        Item storage it = _take(i);
        if (it.isBurn) {
            MockTokenMessenger(CircleTest.MESSENGER).mintOnRelay(it.index, msg.sender);
            return;
        }
        Sent storage m = _sent[it.index];
        _deliver(m, m.minFinalityThreshold >= 2000 ? 2000 : 1000);
    }

    /// Delivers message `i` early, at finality 1000 to the unfinalized handler, whatever it asked for.
    function relayUnfinalized(uint256 i) external {
        Item storage it = _take(i);
        require(!it.isBurn, "a burn");
        _deliver(_sent[it.index], 1000);
    }

    function _take(uint256 i) internal returns (Item storage it) {
        require(!paused, "Pausable: paused");
        it = _items[i];
        require(!it.delivered, "delivered");
        require(it.destinationDomain == localDomain, "Invalid destination domain");
        require(
            it.destinationCaller == bytes32(0) || it.destinationCaller == bytes32(uint256(uint160(msg.sender))),
            "Invalid caller for message"
        );
        it.delivered = true;
    }

    function _deliver(Sent storage m, uint32 finality) internal {
        address to = address(uint160(uint256(m.recipient)));
        bytes32 from = bytes32(uint256(uint160(m.sender)));
        bool ok = finality >= 2000
            ? IHandler(to).handleReceiveFinalizedMessage(m.sourceDomain, from, finality, m.body)
            : IHandler(to).handleReceiveUnfinalizedMessage(m.sourceDomain, from, finality, m.body);
        require(ok, "handleReceiveMessage() failed");
    }

    mapping(bytes32 => bool) public usedNonces;

    /// Circle's relay of a burn's mint (CCTP V2's layout: a 148-byte header, then BurnMessageV2): checks
    /// this chain as the destination, the destination caller, the nonce; mints `amount − feeExecuted` of
    /// this chain's etched USDC to the mint recipient. No attestation is checked: the test plays Circle.
    function receiveMessage(bytes calldata message, bytes calldata) external returns (bool) {
        require(uint32(bytes4(message[8:12])) == localDomain, "Invalid destination domain");
        bytes32 caller = bytes32(message[108:140]);
        require(caller == bytes32(0) || caller == bytes32(uint256(uint160(msg.sender))), "Invalid caller for message");
        bytes32 nonce = bytes32(message[12:44]);
        require(!usedNonces[nonce], "Nonce already used");
        usedNonces[nonce] = true;
        address to = address(uint160(uint256(bytes32(message[184:216]))));
        uint256 amount = uint256(bytes32(message[216:248]));
        uint256 fee = uint256(bytes32(message[312:344]));
        MockERC20(CircleTest.usdcOf(localDomain)).mint(to, amount - fee);
        return true;
    }

    function deliver(address recipient, uint32 sourceDomain, bytes32 sender, bytes calldata body)
        external
        returns (bool)
    {
        return IHandler(recipient).handleReceiveFinalizedMessage(sourceDomain, sender, 2000, body);
    }
}

interface IHandler {
    function handleReceiveFinalizedMessage(uint32, bytes32, uint32, bytes calldata) external returns (bool);
    function handleReceiveUnfinalizedMessage(uint32, bytes32, uint32, bytes calldata) external returns (bool);
}

/// Circle's TokenMessengerV2, etched: pulls the burn, records it and queues it in the transmitter's
/// outbox; pausable. It burns only this chain's USDC, a nonzero amount, to a nonzero recipient on another
/// chain, with a most fee below the amount. A fast burn (finality under 2000) must allow Circle's minimum
/// fee and pays it on relay; a standard one pays nothing.
contract MockTokenMessenger {
    bool public paused;
    uint256 public minFeeBp;

    function setMinFeeBp(uint256 bp) external {
        minFeeBp = bp;
    }

    /// The least minimum fee, in USDC units, whatever the amount (0: none): a tiny amount's fee then
    /// stands above any share of it.
    uint256 public minFeeFloor;

    function setMinFeeFloor(uint256 floor) external {
        minFeeFloor = floor;
    }

    /// Circle's: `amount × minFee / 1e7`, here in bp, at least `minFeeFloor`.
    function getMinFeeAmount(uint256 amount) external view returns (uint256) {
        uint256 fee = amount * minFeeBp / 10_000;
        return fee < minFeeFloor ? minFeeFloor : fee;
    }

    struct Burn {
        uint256 amount;
        uint32 destinationDomain;
        bytes32 mintRecipient;
        address burnToken;
        bytes32 destinationCaller;
        uint256 maxFee;
        uint32 minFinalityThreshold;
        address from;
        uint32 sourceDomain;
        uint256 feeExecuted;
        bool minted;
    }

    Burn[] internal _burns;

    function setPaused(bool p) external {
        paused = p;
    }

    function depositForBurn(uint256 a, uint32 d, bytes32 r, address t, bytes32 c, uint256 f, uint32 m) external {
        require(!paused, "Pausable: paused");
        uint32 source = MockTransmitter(CircleTest.TRANSMITTER).localDomain();
        require(t == CircleTest.usdcOf(source), "Invalid burn token");
        require(a > 0, "Amount must be nonzero");
        require(f < a, "Max fee must be less than amount");
        require(r != bytes32(0), "Mint recipient must be nonzero");
        require(d != source, "Invalid destination domain");
        uint256 fee = m < 2000 ? a * minFeeBp / 10_000 : 0;
        require(f >= fee, "Insufficient max fee");
        MockERC20(t).transferFrom(msg.sender, address(this), a);
        _burns.push(Burn(a, d, r, t, c, f, m, msg.sender, source, fee, false));
        MockTransmitter(CircleTest.TRANSMITTER).queueBurn(_burns.length - 1, d, c);
    }

    /// The transmitter's relay of burn `i` by `relayer`: mints its amount less its fee of the destination's
    /// USDC to its recipient; only its destination caller may relay it, when it names one.
    function mintOnRelay(uint256 i, address relayer) external {
        require(msg.sender == CircleTest.TRANSMITTER, "transmitter only");
        Burn storage b = _burns[i];
        require(!b.minted, "minted");
        require(
            b.destinationCaller == bytes32(0) || b.destinationCaller == bytes32(uint256(uint160(relayer))),
            "Invalid caller for message"
        );
        b.minted = true;
        MockERC20(CircleTest.usdcOf(b.destinationDomain))
            .mint(address(uint160(uint256(b.mintRecipient))), b.amount - b.feeExecuted);
    }

    function burnCount() external view returns (uint256) {
        return _burns.length;
    }

    function burn(uint256 i) external view returns (Burn memory) {
        return _burns[i];
    }
}

/// Circle's CoreDepositWallet, etched: pulls the deposit and records it.
contract MockCoreDepositWallet {
    address public constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;
    uint256 public lastAmount;
    uint32 public lastDex;
    address public lastFrom;

    function deposit(uint256 amount, uint32 dex) external {
        MockERC20(USDC).transferFrom(msg.sender, address(this), amount);
        lastAmount = amount;
        lastDex = dex;
        lastFrom = msg.sender;
    }
}

/// CoreWriter, etched at 0x3333…3333: logs every action as the real one does, and keeps them.
contract MockCoreWriter {
    event RawAction(address indexed user, bytes data);

    struct Action {
        address user;
        bytes data;
    }

    Action[] internal _actions;

    // HyperCore's first-transfer fee, played on `CoreState` when a test turns it on (the first-fee
    // run): an account's first outgoing transfer pays `firstFee` USDC from spot on top of its amount,
    // once across CoreWriter 6 and 13; an action that can't pay amount + fee is dropped silently. Played:
    // the spot → HyperEVM USDC send (13), the spot send (6), and perp → spot (7: withdrawable to spot in
    // standard mode, nothing in `unified`, where spot is the whole balance). Only 6 and 13 count in
    // `landed` and `dropped`; the test credits HyperEVM itself. A `sendAsset` (13) to another account
    // takes from the sender's spot (spot → spot, any token) or from DEX 0's withdrawable (perp → spot,
    // USDC), the fee from spot USDC as above; the recipient is credited by nothing.
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    bool public playing;
    uint64 public firstFee;
    mapping(address => bool) public feePaid;
    bool public unified;
    uint256 public landed;
    uint256 public dropped;

    function playFirstFee(uint64 fee) external {
        playing = true;
        firstFee = fee;
    }

    function setUnified(bool u) external {
        unified = u;
    }

    /// The account paid its fee before (`prime`, when the strategy is set up).
    function setFeePaid(address u, bool p) external {
        feePaid[u] = p;
    }

    /// The last action-1 (limit order) entry, decoded.
    function lastOrder()
        external
        view
        returns (uint32 asset, bool isBuy, uint64 px, uint64 sz, bool reduceOnly, uint8 tif, uint128 cloid)
    {
        for (uint256 i = _actions.length; i > 0; --i) {
            bytes memory d = _actions[i - 1].data;
            if (d.length >= 4 && uint24(bytes3(bytes4(d) << 8)) == 1) {
                bytes memory body = new bytes(d.length - 4);
                for (uint256 j = 0; j < body.length; ++j) {
                    body[j] = d[j + 4];
                }
                return abi.decode(body, (uint32, bool, uint64, uint64, bool, uint8, uint128));
            }
        }
        revert("no order");
    }

    function sendRawAction(bytes calldata data) external {
        _actions.push(Action(msg.sender, data));
        emit RawAction(msg.sender, data);
        // action 16 (setAbstraction): the account's mode, recorded whether or not the first-fee play is on
        if (data.length >= 68 && uint24(bytes3(data[1:4])) == 16) {
            (address who, uint8 mode) = abi.decode(data[4:], (address, uint8));
            CoreState(STATE).setAbstraction(who, mode);
        }
        if (playing) _play(msg.sender, data);
    }

    function _play(address u, bytes calldata data) internal {
        uint24 id = uint24(bytes3(data[1:4]));
        CoreState st = CoreState(STATE);
        if (id == 7) {
            (uint64 ntl, bool toPerp) = abi.decode(data[4:], (uint64, bool));
            uint64 wd = st.withdrawableOf(u);
            if (unified || toPerp || ntl > wd) return;
            st.setWithdrawable(u, wd - ntl);
            st.setSpot(u, 0, st.spot(u, 0) + ntl * 100);
            return;
        }
        uint64 fee = feePaid[u] ? 0 : firstFee;
        uint64 usdc = st.spot(u, 0) - st.hold(u, 0);
        uint64 token;
        uint64 amount;
        if (id == 13) {
            address to;
            uint32 src;
            uint32 dst;
            (to,, src, dst, token, amount) = abi.decode(data[4:], (address, address, uint32, uint32, uint64, uint64));
            if (to != USDC_SYSTEM && src == 0 && dst == type(uint32).max && token == 0) {
                uint64 wd = st.withdrawableOf(u);
                if (amount / 100 > wd || fee > usdc) {
                    dropped++;
                    return;
                }
                st.setWithdrawable(u, wd - amount / 100);
                st.setSpot(u, 0, st.spot(u, 0) - fee);
                feePaid[u] = true;
                landed++;
                return;
            }
            if (src != type(uint32).max || dst != type(uint32).max || (to == USDC_SYSTEM && token != 0)) return;
        } else if (id == 6) {
            (, token, amount) = abi.decode(data[4:], (address, uint64, uint64));
        } else {
            return;
        }
        bool fits =
            token == 0 ? uint256(amount) + fee <= usdc : amount <= st.spot(u, token) - st.hold(u, token) && fee <= usdc;
        if (!fits) {
            dropped++;
            return;
        }
        st.setSpot(u, token, st.spot(u, token) - amount);
        st.setSpot(u, 0, st.spot(u, 0) - fee);
        feePaid[u] = true;
        landed++;
    }

    function count() external view returns (uint256) {
        return _actions.length;
    }

    /// Action `i`, a `sendAsset` (13): its fields.
    function sendAssetAt(uint256 i)
        external
        view
        returns (address to, address sub, uint32 srcDex, uint32 dstDex, uint64 token, uint64 amount)
    {
        bytes memory d = _actions[i].data;
        require(d.length >= 4 && uint24(bytes3(bytes4(d) << 8)) == 13, "not a sendAsset");
        bytes memory body = new bytes(d.length - 4);
        for (uint256 j; j < body.length; ++j) {
            body[j] = d[j + 4];
        }
        return abi.decode(body, (address, address, uint32, uint32, uint64, uint64));
    }

    function action(uint256 i) external view returns (Action memory) {
        return _actions[i];
    }
}

/// HyperCore's state as the read precompiles show it. Each precompile address is etched with
/// `PrecompileStub`, which forwards its raw input here with its own address.
contract CoreState is CoreStatePortfolioMargin {
    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct Margin {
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

    struct SpotInfo {
        string name;
        uint64[2] tokens;
    }

    mapping(address => mapping(uint16 => Position)) public positions;
    mapping(address => mapping(uint64 => uint64)) public spot;
    mapping(address => mapping(uint64 => uint64)) public hold;
    mapping(address => uint64) public withdrawableOf;
    mapping(uint32 => uint64) public oracle;
    /// The mark (0x806); zero unless set, so `setMargin`'s `rawUsd = accountValue` keeps the identity
    /// `accountValue = rawUsd + szi × mark` for a test that never sets one.
    mapping(uint32 => uint64) public mark;
    mapping(uint32 => uint8) public szDecimals;
    mapping(uint32 => uint64) public spotBaseOf;
    mapping(uint32 => uint64[2]) public bboOf;
    mapping(uint32 => mapping(address => Margin)) public margins;
    mapping(uint32 => bool) public dexRefused;
    mapping(uint32 => bool) public bboRefused;
    mapping(address => bool) public exists;
    mapping(uint32 => string) public coinOf; // a perp's `coin` ("X" unless set)

    mapping(uint32 => uint8) public maxLeverageOf; // a perp's max leverage (25 unless set)

    uint64 public l1Block;

    function setMaxLeverage(uint32 p, uint8 maxLev) external {
        maxLeverageOf[p] = maxLev;
    }

    function setL1Block(uint64 n) external {
        l1Block = n;
    }

    function setIsolated(address u, uint16 p, bool iso) external {
        positions[u][p].isIsolated = iso;
    }

    function setCoin(uint32 p, string calldata coin) external {
        coinOf[p] = coin;
    }

    function setPosition(address u, uint16 p, int64 szi) external {
        positions[u][p].szi = szi;
    }

    /// Every field of a position, as HyperCore's position precompile answers it.
    function setPositionFull(address u, uint16 p, Position calldata pos) external {
        positions[u][p] = pos;
    }

    function setSpot(address u, uint64 t, uint64 total) external {
        spot[u][t] = total;
    }

    function setHold(address u, uint64 t, uint64 h) external {
        hold[u][t] = h;
    }

    function setWithdrawable(address u, uint64 w) external {
        withdrawableOf[u] = w;
    }

    function setMark(uint32 p, uint64 px) external {
        mark[p] = px;
    }

    function setOracle(uint32 p, uint64 px, uint8 szd) external {
        oracle[p] = px;
        szDecimals[p] = szd;
    }

    function setSpotBase(uint32 s, uint64 t) external {
        spotBaseOf[s] = t;
    }

    function setBbo(uint32 a, uint64 bid, uint64 ask) external {
        bboOf[a] = [bid, ask];
    }

    function setBboRefused(uint32 a, bool r) external {
        bboRefused[a] = r;
    }

    function setMargin(uint32 dex, address u, int64 av, uint64 used, uint64 ntl) external {
        margins[dex][u] = Margin(av, used, ntl, av);
    }

    /// A summary whose `rawUsd` differs from its account value (open positions: av = rawUsd + Σ szi × mark).
    function setMarginRaw(uint32 dex, address u, int64 av, uint64 used, uint64 ntl, int64 raw) external {
        margins[dex][u] = Margin(av, used, ntl, raw);
    }

    function setDexRefused(uint32 dex, bool r) external {
        dexRefused[dex] = r;
    }

    function setExists(address u, bool e) external {
        exists[u] = e;
    }

    function answer(address px, bytes calldata input) external view returns (bool ok, bytes memory out) {
        uint256 id = uint160(px);
        if (id == 0x800) {
            (address u, uint16 p) = abi.decode(input, (address, uint16));
            return (true, abi.encode(positions[u][p]));
        }
        if (id == 0x801) {
            (address u, uint64 t) = abi.decode(input, (address, uint64));
            return (true, abi.encode(spot[u][t], hold[u][t], uint64(0)));
        }
        if (id == 0x803) return (true, abi.encode(withdrawableOf[abi.decode(input, (address))]));
        if (id == 0x806) return (true, abi.encode(mark[abi.decode(input, (uint32))]));
        if (id == 0x807) return (true, abi.encode(oracle[abi.decode(input, (uint32))]));
        if (id == 0x809) return (true, abi.encode(l1Block));
        if (id == 0x808) return (true, abi.encode(spotPxOf[abi.decode(input, (uint32))]));
        if (id == 0x811) {
            (address u, uint64 t) = abi.decode(input, (address, uint64));
            BorrowLend memory b = borrowLends[u][t];
            if (borrowLendRefused[u][t] || !b.present) return (false, "");
            return (true, abi.encode(b.borrow, b.borrow, b.supply, b.supply));
        }
        if (id == 0x812) {
            Reserve memory r = reserves[abi.decode(input, (uint64))];
            return
                (
                    true,
                    abi.encode(uint64(0), uint64(0), uint64(0), uint64(0), r.oraclePx, r.ltvX1e4, uint64(0), uint64(0))
                );
        }
        if (id == 0x80a) {
            uint32 p = abi.decode(input, (uint32));
            if (p >= 100_000) return (false, "");
            string memory coin = bytes(coinOf[p]).length == 0 ? "X" : coinOf[p];
            return (
                true,
                abi.encode(PerpAssetInfo(coin, 0, szDecimals[p], maxLeverageOf[p] == 0 ? 25 : maxLeverageOf[p], false))
            );
        }
        if (id == 0x80b) {
            uint32 s = abi.decode(input, (uint32));
            return (true, abi.encode(SpotInfo("S", [spotBaseOf[s], uint64(0)])));
        }
        if (id == 0x80e) {
            uint32 a = abi.decode(input, (uint32));
            if (bboRefused[a]) return (false, "");
            return (true, abi.encode(bboOf[a][0], bboOf[a][1]));
        }
        if (id == 0x80f) {
            (uint32 dex, address u) = abi.decode(input, (uint32, address));
            if (dexRefused[dex]) return (false, "");
            return (true, abi.encode(margins[dex][u]));
        }
        if (id == 0x810) return (true, abi.encode(exists[abi.decode(input, (address))]));
        return (false, "");
    }
}

/// Etched at each precompile address: answers from `CoreState` at a fixed address.
contract PrecompileStub {
    address internal constant STATE = 0x00000000000000000000000000000000c0eC0dE0;

    fallback(bytes calldata input) external returns (bytes memory) {
        (bool ok, bytes memory out) = CoreState(STATE).answer(address(this), input);
        if (!ok) revert("precompile error");
        return out;
    }
}

/// CoreWriter at the real one's cost: it only logs (for the gas measurement).
contract LogOnlyCoreWriter {
    event RawAction(address indexed user, bytes data);

    function sendRawAction(bytes calldata data) external {
        emit RawAction(msg.sender, data);
    }
}
