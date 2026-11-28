// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {AaveDeployment, AaveStore, AaveV3LegState, IAaveSources, IPoolFacts, IReceiverPins} from "./AaveV3LegState.sol";
import {AaveV3LegDebt} from "./AaveV3LegDebt.sol";
import {AaveV3LegSwaps} from "./AaveV3LegSwaps.sol";
import {IAavePool, IERC20, IMerklDistributor, IRewardsController} from "./interfaces/Protocols.sol";
import {PriceSource} from "./lib/PriceSource.sol";
import {MemberState, TransferStore} from "./MemberState.sol";
import {PoolSets} from "./Types.sol";

interface IUniswapV3Factory {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface IRouterFactory {
    function factory() external view returns (address);
}

/// A PEGGED source of AAVE's oracle: an adapter answering `asset / peg × peg / USD` (WBTC / BTC × BTC / USD)
/// without rounds of its own; its two Chainlink components.
interface IPeggedSource {
    function ASSET_TO_PEG() external view returns (address);
    function PEG_TO_BASE() external view returns (address);
}

/*
 * The AAVE V3 leg's REWARDS MODULE, run by DELEGATECALL in a leg's storage:
 * - the market's rewards path, when its deployment has one: claims (AAVE's and Merkl's, paid to the leg
 *   only), the reward's sale for USDC on its pinned pool, and the reward reserve switched off as
 *   collateral; the key's while the leg runs, anyone's while it is unwinding or revoked, held then to a
 *   band around the reward's price feed; the unwind's reward parts (`rewardPart`, the leg's own call);
 *   and the view of that path (`rewardPins`);
 * - the checks of the leg's facts on this chain, each a view: the owner's pool set at an instance's
 *   creation (`checkPools`), AAVE's source for a profile's asset (`checkSource`, the market module's
 *   section check, through the leg) and whether a pegged source is live (`peggedLive`, read by every
 *   bound on a sale, through the leg).
 */
contract AaveV3LegRewards is AaveV3LegDebt, AaveV3LegSwaps {
    bytes4 internal constant LATEST_ROUND_DATA = bytes4(keccak256("latestRoundData()"));

    constructor(AaveDeployment memory d) MemberState(d.usdc, d.memberType) AaveV3LegState(d) {}

    // ── the rewards path ─────────────────────────────────────────────────────────────────────────────

    /// The key's while the leg runs; anyone's while it is unwinding or revoked. Refused without a path.
    modifier rewardCaller() {
        if (!HAS_REWARDS) revert NoRewards();
        if (!_permissionless()) _checkExecution();
        _;
    }

    /// The unwind's reward parts, the leg's own call only, under its unwind step's lock: 9 turns the
    /// reward reserve's collateral off, 8 sells the reward held. Nothing without a rewards path.
    function rewardPart(uint8 part) external delegated onlySelf {
        if (!_permissionless()) revert NotAllowed();
        if (!HAS_REWARDS) return;
        if (part == 8) {
            if (_rewardHeld() >= REWARD_DUST) _swapReward(type(uint256).max, 0);
        } else if (part == 9) {
            _collateralOff();
        } else {
            revert Unsupported();
        }
    }

    /// AAVE's rewards on the leg's positions, claimed to the leg. Counted only when the leg gained, so a
    /// claim of nothing changes no reading.
    function claimRewards() external delegated nonReentrant rewardCaller {
        AaveStore.AaveLayout storage s = AaveStore.get();
        uint256 before = _claimable();
        address[] memory assets = new address[](4);
        assets[0] = s.aAsset;
        assets[1] = A_USDC;
        assets[2] = _debtToken();
        assets[3] = A_REWARD;
        IRewardsController(REWARDS_CONTROLLER).claimAllRewardsToSelf(assets);
        emit RewardClaimed(1, _gained(before));
    }

    /// Merkl's rewards for the leg, claimed to the leg (every user named is the leg), of the reward or USDC
    /// only (`BadAsset` for another token: nothing else is sold or brought home). Counted only when the
    /// leg gained.
    function claimMerkl(address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata proofs)
        external
        delegated
        nonReentrant
        rewardCaller
    {
        uint256 before = _claimable();
        address[] memory users = new address[](tokens.length);
        for (uint256 i; i < users.length; ++i) {
            if (tokens[i] != REWARD && tokens[i] != USDC) revert BadAsset();
            users[i] = address(this);
        }
        IMerklDistributor(MERKL_DISTRIBUTOR).claim(users, tokens, amounts, proofs);
        emit RewardClaimed(2, _gained(before));
    }

    /// The reward for USDC on its pool, at least the bound under its feed's price (`type(uint256).max`:
    /// everything held, idle and supplied).
    function swapReward(uint256 amountIn, uint256 minOut)
        external
        delegated
        nonReentrant
        rewardCaller
        counted
        returns (uint256)
    {
        return _swapReward(amountIn, minOut);
    }

    function _swapReward(uint256 amountIn, uint256 minOut) internal returns (uint256 out) {
        if (_rewardCollateralOn()) revert RewardCollateralOn();
        if (amountIn == type(uint256).max) {
            if (IERC20(A_REWARD).balanceOf(address(this)) > 0) _withdrawReward(type(uint256).max);
            amountIn = IERC20(REWARD).balanceOf(address(this));
        } else {
            uint256 held = IERC20(REWARD).balanceOf(address(this));
            if (held < amountIn) _withdrawReward(amountIn - held);
        }
        if (amountIn == 0 || amountIn > uint256(type(int256).max)) revert ZeroAmount();
        uint256 p = _rewardPrice();
        uint256 pu = _price(USDC);
        uint256 unit = 10 ** uint256(REWARD_DECIMALS);
        bool zeroForOne = REWARD_IS_TOKEN0;
        bool open = _permissionless();
        uint256 equity = open ? 0 : _equity();
        // while unwinding or revoked, at the feed's price less min(EXIT_BAND_BP, REWARD_BOUND_BP − the
        // pool's fee): the same pure `_limitAt` as the asset's
        uint160 limit = zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE;
        if (open) {
            uint256 band = REWARD_BOUND_BP - REWARD_FEE_BP;
            limit = _limitAt(p, pu, band < EXIT_BAND_BP ? band : EXIT_BAND_BP, REWARD_DECIMALS, zeroForOne);
            if (_beyond(_sqrtPrice(REWARD_POOL), limit, false, zeroForOne)) revert PoolOffOracle();
        }
        uint256 paid;
        (paid, out) = _poolSwap(REWARD_POOL, zeroForOne, int256(amountIn), amountIn, limit);
        uint256 base = amountIn;
        if (open) {
            base = paid;
            minOut = minOut * paid / amountIn;
        }
        uint256 floor = base * p * 1e6 * (10_000 - REWARD_BOUND_BP) / (pu * unit * 10_000);
        if (out < (minOut < floor ? floor : minOut)) revert SwapShort();
        uint256 valueIn = paid * p / unit;
        uint256 valueOut = out * pu / 1e6;
        uint256 loss = valueIn > valueOut ? valueIn - valueOut : 0;
        // the key's sale is charged to the 24-hour loss budget of the equity before it
        if (!open) _charge(loss, equity);
        emit RewardSwapped(paid, out, loss);
    }

    function _withdrawReward(uint256 amount) internal {
        uint256 hfBefore = _health();
        IAavePool(POOL).withdraw(REWARD, amount, address(this));
        if (_health() < hfBefore) revert HealthFell();
    }

    /// The reward reserve switched off as the leg's collateral when it is on (`_offAsCollateral`).
    function _collateralOff() internal {
        if (_rewardCollateralOn()) _offAsCollateral(REWARD);
    }

    function _rewardCollateralOn() internal view returns (bool) {
        uint256 id = IAavePool(POOL).getReserveData(REWARD).id;
        return (IAavePool(POOL).getUserConfiguration(address(this)) >> (id * 2)) & 2 != 0;
    }

    /// The reward's USD price in AAVE's base (8 decimals): its feed fresh, the sequencer up.
    function _rewardPrice() internal view returns (uint256) {
        (bool ok, uint256 p,) = PriceSource.latestAt(REWARD_FEED, block.timestamp, REWARD_MAX_AGE);
        if (!ok) revert StalePrice();
        (ok,) = PriceSource.sequencerUp(SEQUENCER, block.timestamp);
        if (!ok) revert StalePrice();
        return p / 1e10;
    }

    /// What a claim may pay the leg that it holds: the reward, idle and supplied, and USDC.
    function _claimable() internal view returns (uint256) {
        return _rewardHeld() + IERC20(USDC).balanceOf(address(this));
    }

    /// What a claim paid, counted as an operation when it is not nothing.
    function _gained(uint256 before) internal returns (uint256 gained) {
        uint256 held = _claimable();
        if (held <= before) return 0;
        gained = held - before;
        ++TransferStore.get().opCount;
    }

    /// This market's rewards path: zero for one without.
    function rewardPins()
        external
        view
        delegated
        returns (
            address[2] memory sources,
            address reward,
            address aReward,
            address pool,
            address feed,
            uint256 maxAge,
            uint256 boundBp
        )
    {
        return (
            [REWARDS_CONTROLLER, MERKL_DISTRIBUTOR], REWARD, A_REWARD, REWARD_POOL, REWARD_FEED, REWARD_MAX_AGE,
            REWARD_BOUND_BP
        );
    }

    // ── the checks of the leg's facts ────────────────────────────────────────────────────────────────

    /// The owner's pool set for `asset`, checked on this chain: 1 to `PoolSets.MAX` pools first, zero
    /// after them, none twice; each a contract answering its fee tier, the receiver's router's factory's
    /// pool for (asset, USDC) at that tier, the fee under the owner's bound `boundBp`; else `BadParams`.
    /// Its size and each pool's fee tier.
    function checkPools(address asset, address[4] calldata pools, uint256 boundBp)
        external
        view
        delegated
        returns (uint256 n, uint24[4] memory fees)
    {
        address factory_ = IRouterFactory(IReceiverPins(RECEIVER).ROUTER()).factory();
        for (uint256 i; i < PoolSets.MAX; ++i) {
            address pool = pools[i];
            if (pool == address(0)) continue;
            if (i != n) revert BadParams();
            for (uint256 j; j < i; ++j) {
                if (pools[j] == pool) revert BadParams();
            }
            (bool ok, bytes memory ret) = pool.staticcall(abi.encodeCall(IPoolFacts.fee, ()));
            if (!ok || ret.length != 32) revert BadParams();
            uint256 fee = abi.decode(ret, (uint256));
            if (
                fee == 0 || fee > type(uint24).max || fee / 100 >= boundBp
                    || IUniswapV3Factory(factory_).getPool(asset, USDC, uint24(fee)) != pool
            ) {
                revert BadParams();
            }
            fees[i] = uint24(fee);
            ++n;
        }
        if (n == 0) revert BadParams();
    }

    /// AAVE's source for a profile's `asset`, as the profile names its kind (the market module's section
    /// check, through the leg), by its fixed facts, never its freshness: a source and a positive price;
    /// the pegged source's two feeds both set or both zero, and set only where the deployment dates a
    /// pegged source; with them, the adapter's `ASSET_TO_PEG()` and `PEG_TO_BASE()` exactly those two, in
    /// that order; without them, a source that answers `latestRoundData()` (rounds of its own). A source
    /// this leg could never date as the profile says would stall every sale. Else `BadProfile`. A view of
    /// any caller.
    function checkSource(address asset, address assetToPeg, address pegToBase) external view delegated {
        address source = IAaveSources(ORACLE).getSourceOfAsset(asset);
        uint256 pa = _price(asset);
        bool pegged = assetToPeg != address(0);
        if (
            source == address(0) || pa == 0 || pegged != (pegToBase != address(0))
                || (pegged && PEG_TO_BASE_MAX_AGE == 0)
        ) revert BadProfile();
        if (pegged) {
            if (
                _component(source, IPeggedSource.ASSET_TO_PEG.selector) != assetToPeg
                    || _component(source, IPeggedSource.PEG_TO_BASE.selector) != pegToBase
            ) revert BadProfile();
        } else if (!_answersRounds(source)) {
            revert BadProfile();
        }
    }

    /// Whether `source` answers `latestRoundData()` under `PEGGED_GETTER_GAS`, with its five words.
    function _answersRounds(address source) internal view returns (bool ok) {
        uint256 gasCap = PEGGED_GETTER_GAS;
        bytes4 selector = LATEST_ROUND_DATA;
        assembly ("memory-safe") {
            mstore(0, selector)
            ok := staticcall(gasCap, source, 0, 4, 0, 0)
            ok := and(ok, iszero(lt(returndatasize(), 0xa0)))
        }
    }

    /// A PEGGED source of AAVE's oracle (an adapter answering `asset / peg × peg / USD` without rounds of
    /// its own), whose answer is `pa` (8 decimals), is live as the profile names it: the adapter's
    /// `ASSET_TO_PEG()` is `assetToPeg` and its `PEG_TO_BASE()` is `pegToBase`, in that order (each getter
    /// under `PEGGED_GETTER_GAS`, its answer one word); the two feeds each fresh under their own age, read
    /// from their own rounds (never the adapter's composed answer): the rate to the peg within the
    /// profile's `sourceMaxAge`, the peg's USD price within `PEG_TO_BASE_MAX_AGE`; and their product AAVE's price
    /// within `PEGGED_TOLERANCE_BP` (an adapter whose answer is not its components' is no source this
    /// read can date). False where the deployment accepts no pegged source, or for zero feeds. A view of
    /// any caller.
    function peggedLive(address source, uint256 pa, address assetToPeg, address pegToBase)
        external
        view
        delegated
        returns (bool)
    {
        if (
            PEG_TO_BASE_MAX_AGE == 0 || assetToPeg == address(0) || pegToBase == address(0)
                || _component(source, IPeggedSource.ASSET_TO_PEG.selector) != assetToPeg
                || _component(source, IPeggedSource.PEG_TO_BASE.selector) != pegToBase
        ) return false;
        (bool ok, uint256 composed,) =
            PriceSource.composedAt(assetToPeg, AaveStore.get().sourceMaxAge, pegToBase, PEG_TO_BASE_MAX_AGE, block.timestamp);
        // AAVE's base has 8 decimals, the product 18
        uint256 aave = pa * 1e10;
        uint256 gap = composed > aave ? composed - aave : aave - composed;
        return ok && gap * 10_000 <= aave * PEGGED_TOLERANCE_BP;
    }

    /// The address a pegged source's getter `selector` answers, under `PEGGED_GETTER_GAS` and copying one
    /// word at most; zero when it fails, answers anything but one word, or a word that is no address.
    function _component(address source, bytes4 selector) internal view returns (address a) {
        uint256 gasCap = PEGGED_GETTER_GAS;
        assembly ("memory-safe") {
            mstore(0, selector)
            let ok := staticcall(gasCap, source, 0, 4, 0, 0x20)
            if and(ok, eq(returndatasize(), 0x20)) {
                let w := mload(0)
                if iszero(shr(160, w)) { a := w }
            }
        }
    }
}
