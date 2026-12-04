// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {FadeMath} from "./FadeMath.sol";

/// @notice The deployer hands the hook its chain-specific parameters through this callback.
interface IFadeDeployer {
    function parameters() external view returns (IPoolManager poolManager, address owner);
}

/// @title FadeHook
/// @notice Low-gas quoting hook for pools with a single liquidity provider. The operator posts a bid and an
///         ask on-chain; `beforeSwap` returns the LP fee that makes the pool price after fee equal to that quote.
/// @dev Fee override only, no delta flags; the fee is capped at `MAX_FEE`.
///      Liquidity stays in v4 positions. The pool price is where it is parked, not the quote.
///      Example: pool price 100, bid 99.5. A seller pays a 0.5 % fee and receives 99.5.
///      Liquidity to sell sits below the ask and liquidity to buy sits above the bid.
///      A new quote is one storage write for up to 9 pairs, about 27k gas per transaction, so the quote
///      can stay on the market price. Without the hook it would mean removing and re-adding liquidity in
///      every pool, roughly 1.2M gas for 9 pairs.
///
///      Prices live in packed 256-bit words. Every address writes only into its own bank of 256 words;
///      the hook reads the bank of `params.updater`. An update is raw calldata, `[1 byte word index]
///      [32 byte word]` repeated. The top 32 bits of a word hold the time it was written. Word 0 is the
///      heartbeat: once it is older than `maxAge`, every pool is stale.
contract FadeHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @dev Price words, 256 per writing address.
    mapping(address writer => uint256[256]) private _banks;

    address public owner;
    address public pendingOwner;

    struct Params {
        uint24 minFee;
        /// @dev Lowest fee while the quote is stale.
        uint24 staleFee;
        /// @dev Seconds after the last write of word 0 before the quote is stale.
        uint16 maxAge;
        /// @dev Address whose bank is read. address(0) switches quoting off.
        address updater;
        /// @dev Words written before this time do not count. Set when the updater changes.
        uint32 since;
    }

    Params public params;

    /// @notice A pair's quote is a 24-bit field at bit `shift` of price word `word`.
    /// @dev Bits 0..13: mid = base * (1 + (index - 8192) * 0.1 bp). Bits 14..23: half spread in 0.1 bp.
    ///      bid = mid * (1 - half spread), ask = mid * (1 + half spread), in currency1 per currency0.
    struct Feed {
        uint160 sqrtBaseX96;
        uint8 word;
        uint8 shift;
    }

    mapping(bytes32 pairKey => Feed) private _feeds;

    /// @notice Contracts allowed to add liquidity and to create pools on this hook.
    mapping(address => bool) public liquidityManagers;

    /// @notice Fee floor, in pips, for swaps that `caller` sends to the PoolManager; 0 = none.
    /// @dev Never a discount. Fee to reduce toxic flow.
    mapping(address caller => uint24 fee) public callerFee;

    /// @notice Fee cap, fixed at 20 %.
    uint24 public constant MAX_FEE = 200_000;

    uint256 private constant DATA_BITS = 224;
    uint256 private constant DATA_MASK = (1 << DATA_BITS) - 1;
    /// @dev 0.1 bp in 1e18 fixed point.
    uint256 private constant STEP = 1e13;
    /// @dev Mid at index 0.
    uint256 private constant MID_FLOOR = FadeMath.ONE - 8192 * STEP;
    bytes32 private constant ACTIVE_SALT = bytes32(0);

    IPoolManager public immutable poolManager;

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ParamsSet(uint24 minFee, uint24 staleFee, uint16 maxAge, address updater, uint32 since);
    event FeedSet(Currency indexed currency0, Currency indexed currency1, Feed feed);
    event Rebased(bytes32 indexed pairKey, uint160 sqrtBaseX96);
    event LiquidityManagerSet(address indexed manager, bool allowed);
    event CallerFeeSet(address indexed caller, uint24 fee);

    error NotPoolManager();
    error NotOwner();
    error NotUpdater();
    error NotAllowed();
    error PoolFeeNotDynamic();
    error BadUpdate();
    error BadParams();
    error BadFeed();

    /// @dev No constructor arguments, so the CREATE2 address is the same on every chain.
    constructor() {
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
        (IPoolManager poolManager_, address owner_) = IFadeDeployer(msg.sender).parameters();
        poolManager = poolManager_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        // No updater yet: the quote starts stale.
        params = Params({minFee: 0, staleFee: MAX_FEE, maxAge: 5, updater: address(0), since: uint32(block.timestamp)});
        emit ParamsSet(0, MAX_FEE, 5, address(0), uint32(block.timestamp));
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
        permissions.beforeSwap = true;
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Price update into the caller's own bank: `[1 byte word index][32 byte word]`, repeated.
    /// @dev The caller leaves the top 34 bits of every word zero, so the first four bytes of the calldata
    ///      (`index, 0, 0, 0`) never match a function selector of this contract.
    fallback() external {
        _writeWords(msg.data, msg.sender);
    }

    /// @notice Moves base prices and rewrites price words together: a new base changes what an index means.
    function rebase(bytes32[] calldata pairKeys, uint160[] calldata sqrtBasesX96, bytes calldata words) external {
        if (msg.sender != params.updater) revert NotUpdater();
        if (pairKeys.length != sqrtBasesX96.length) revert BadFeed();
        for (uint256 i; i < pairKeys.length; ++i) {
            Feed storage feed = _feeds[pairKeys[i]];
            if (feed.sqrtBaseX96 == 0 || !_validBase(sqrtBasesX96[i])) revert BadFeed();
            feed.sqrtBaseX96 = sqrtBasesX96[i];
            emit Rebased(pairKeys[i], sqrtBasesX96[i]);
        }
        _writeWords(words, msg.sender);
    }

    function _writeWords(bytes calldata data, address writer) private {
        if (data.length % 33 != 0) revert BadUpdate();
        uint256 mask = DATA_MASK;
        uint256[256] storage bank = _banks[writer];
        assembly ("memory-safe") {
            let header := shl(224, timestamp())
            let end := add(data.offset, data.length)
            for { let p := data.offset } lt(p, end) { p := add(p, 33) } {
                // index < 256: always inside the writer's own bank
                sstore(add(bank.slot, byte(0, calldataload(p))), or(header, and(calldataload(add(p, 1)), mask)))
            }
        }
    }

    function beforeInitialize(address sender, PoolKey calldata key, uint160)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != owner && !liquidityManagers[sender]) revert NotAllowed();
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert PoolFeeNotDynamic();
        return IHooks.beforeInitialize.selector;
    }

    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata p, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (!liquidityManagers[sender]) revert NotAllowed();
        if (p.salt == ACTIVE_SALT) {
            PoolId id = key.toId();
            // Swaps use the fee from beforeSwap. The fee stored in the pool is only what a reader of the
            // pool state sees: keep it at what a swap in the position's direction pays now.
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
            bool sellersOnly = uint256(sqrtPriceX96) * 2
                > uint256(TickMath.getSqrtPriceAtTick(p.tickLower)) + TickMath.getSqrtPriceAtTick(p.tickUpper);
            poolManager.updateDynamicLPFee(key, _fee(key, sellersOnly));
        }
        return IHooks.beforeAddLiquidity.selector;
    }

    /// @dev Reads only the pool price, the block time and this contract's storage.
    ///      No external calls besides the PoolManager, no tx.origin, gas price or hookData.
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata p, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint24 fee = _fee(key, p.zeroForOne);
        uint24 floor = callerFee[sender];
        if (floor > fee) fee = floor;
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    /// @notice LP fee of a swap in this direction right now, before any `callerFee`.
    function getFee(PoolKey calldata key, bool zeroForOne) external view returns (uint24) {
        return _fee(key, zeroForOne);
    }

    /// @notice Bid and ask of a pair as multiples of its base price, scaled by 1e18.
    function targets(Currency currency0, Currency currency1)
        external
        view
        returns (uint160 sqrtBaseX96, uint256 bid, uint256 ask, bool live)
    {
        Feed memory feed = _feeds[pairKey(currency0, currency1)];
        sqrtBaseX96 = feed.sqrtBaseX96;
        if (sqrtBaseX96 != 0) (bid, ask, live) = _targets(feed, params);
    }

    /// @dev Must not revert.
    function _fee(PoolKey calldata key, bool zeroForOne) private view returns (uint24) {
        Feed memory feed = _feeds[pairKey(key.currency0, key.currency1)];
        if (feed.sqrtBaseX96 == 0) return MAX_FEE;
        Params memory p = params;
        (uint256 bid, uint256 ask, bool live) = _targets(feed, p);

        // One fee for the whole swap, set from the pool price where it starts.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        uint256 needed;
        if (zeroForOne) {
            // Taker sells currency0: gets at most `bid`.
            uint256 r = FadeMath.ratio(sqrtPriceX96, feed.sqrtBaseX96, true);
            if (r > bid) needed = _divUp((r - bid) * FadeMath.PIPS, r);
        } else {
            // Taker buys currency0: pays at least `ask`.
            uint256 r = FadeMath.ratio(sqrtPriceX96, feed.sqrtBaseX96, false);
            if (r < ask) needed = _divUp((ask - r) * FadeMath.PIPS, ask);
        }

        uint256 fee = needed > p.minFee ? needed : p.minFee;
        if (!live && fee < p.staleFee) fee = p.staleFee;
        if (fee > MAX_FEE) fee = MAX_FEE;
        return uint24(fee);
    }

    function _targets(Feed memory feed, Params memory p) private view returns (uint256 bid, uint256 ask, bool live) {
        uint256[256] storage bank = _banks[p.updater];
        uint256 hot = bank[0];
        uint256 word = feed.word == 0 ? hot : bank[feed.word];
        uint256 beat = hot >> 224;
        live = beat >= p.since && (word >> 224) >= p.since && block.timestamp - beat <= p.maxAge;

        uint256 field = word >> feed.shift;
        uint256 mid = MID_FLOOR + (field & 0x3fff) * STEP;
        uint256 half = ((field >> 14) & 0x3ff) * STEP;
        // Ask rounds up, bid rounds down: both towards a higher fee.
        ask = _divUp(mid * (FadeMath.ONE + half), FadeMath.ONE);
        bid = mid * (FadeMath.ONE - half) / FadeMath.ONE;
    }

    function _divUp(uint256 a, uint256 b) private pure returns (uint256) {
        unchecked {
            return a == 0 ? 0 : (a - 1) / b + 1;
        }
    }

    /// @notice A new `updater` takes over at once; the quote is stale until it has written.
    function setParams(uint24 minFee, uint24 staleFee, uint16 maxAge, address updater) external onlyOwner {
        if (minFee > MAX_FEE || staleFee > MAX_FEE) revert BadParams();
        Params memory p = params;
        uint32 since = updater == p.updater ? p.since : uint32(block.timestamp);
        params = Params({minFee: minFee, staleFee: staleFee, maxAge: maxAge, updater: updater, since: since});
        emit ParamsSet(minFee, staleFee, maxAge, updater, since);
    }

    /// @notice Sets the feed of a pair. `sqrtBaseX96 == 0` removes it.
    function setFeed(Currency currency0, Currency currency1, Feed calldata feed) external onlyOwner {
        if (!(currency0 < currency1)) revert BadFeed();
        if (feed.sqrtBaseX96 != 0 && (!_validBase(feed.sqrtBaseX96) || feed.shift > DATA_BITS - 24)) revert BadFeed();
        _feeds[pairKey(currency0, currency1)] = feed;
        emit FeedSet(currency0, currency1, feed);
    }

    function setLiquidityManager(address manager, bool allowed) external onlyOwner {
        liquidityManagers[manager] = allowed;
        emit LiquidityManagerSet(manager, allowed);
    }

    /// @notice Sets the fee floor for swaps from `caller`; 0 removes it.
    function setCallerFee(address caller, uint24 fee) external onlyOwner {
        if (fee > MAX_FEE) revert BadParams();
        callerFee[caller] = fee;
        emit CallerFeeSet(caller, fee);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function _validBase(uint160 sqrtBaseX96) private pure returns (bool) {
        return sqrtBaseX96 >= TickMath.MIN_SQRT_PRICE && sqrtBaseX96 < TickMath.MAX_SQRT_PRICE;
    }

    function pairKey(Currency currency0, Currency currency1) public pure returns (bytes32) {
        return keccak256(abi.encode(currency0, currency1));
    }

    function getWord(address writer, uint8 index) external view returns (uint256) {
        return _banks[writer][index];
    }

    function getFeed(Currency currency0, Currency currency1) external view returns (Feed memory) {
        return _feeds[pairKey(currency0, currency1)];
    }
}
