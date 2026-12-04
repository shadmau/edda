// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Position} from "v4-core/src/libraries/Position.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {SafeCallback} from "v4-periphery/src/base/SafeCallback.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";

import {FadeHook} from "./FadeHook.sol";
import {FadeMath} from "./FadeMath.sol";

/// @title FadeLiquidity
/// @notice Holds the funds and the v4 positions for the pools quoted by FadeHook.
/// @dev Per pool one active position and an optional permanent one that `pull` leaves in place.
///      - owner: withdraws funds, adds pools, sets keepers and permanent positions.
///      - keeper: moves funds between this contract and active positions; cannot withdraw.
///      - emergency: pulls active positions back into this contract.
contract FadeLiquidity is SafeCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    struct Move {
        /// @dev Index into `pools`.
        uint32 pool;
        int24 tickLower;
        int24 tickUpper;
        /// @dev Most the new position may take. Both zero: only remove.
        uint128 amount0;
        uint128 amount1;
    }

    struct Range {
        int24 tickLower;
        int24 tickUpper;
        bool set;
    }

    bytes32 private constant ACTIVE_SALT = bytes32(0);
    bytes32 private constant PERMANENT_SALT = bytes32(uint256(1));

    uint8 private constant OP_REBALANCE = 0;
    uint8 private constant OP_PULL = 1;
    uint8 private constant OP_PERMANENT = 2;

    FadeHook public immutable hook;

    address public owner;
    address public pendingOwner;
    mapping(address => bool) public keepers;

    PoolKey[] public pools;
    mapping(PoolId => uint256) private _poolIndexPlusOne;
    mapping(PoolId => Range) private _active;

    address public emergency;

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event KeeperSet(address indexed keeper, bool allowed);
    event PoolAdded(uint256 indexed index, PoolId indexed id);
    event ActiveSet(PoolId indexed id, int24 tickLower, int24 tickUpper, uint128 liquidity);
    event Pulled(address indexed caller, uint256 positions);
    event EmergencySet(address emergency);
    event Withdrawn(Currency indexed currency, address indexed to, uint256 amount);

    error NotOwner();
    error NotKeeper();
    error WrongHook();
    error PoolExists();
    error NotEmergency();
    error UnsafeRange();
    error NoFeed();

    constructor(IPoolManager poolManager_, FadeHook hook_, address owner_) SafeCallback(poolManager_) {
        hook = hook_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (!keepers[msg.sender] && msg.sender != owner) revert NotKeeper();
        _;
    }

    receive() external payable {}

    /// @notice Also creates the pool if `sqrtPriceX96` is non-zero.
    function addPool(PoolKey calldata key, uint160 sqrtPriceX96) external onlyOwner returns (uint256 index) {
        if (address(key.hooks) != address(hook)) revert WrongHook();
        PoolId id = key.toId();
        if (_poolIndexPlusOne[id] != 0) revert PoolExists();
        if (sqrtPriceX96 != 0) poolManager.initialize(key, sqrtPriceX96);
        pools.push(key);
        index = pools.length - 1;
        _poolIndexPlusOne[id] = index + 1;
        emit PoolAdded(index, id);
    }

    function poolCount() external view returns (uint256) {
        return pools.length;
    }

    function activeRange(PoolId id) external view returns (int24 tickLower, int24 tickUpper, uint128 liquidity) {
        Range memory range = _active[id];
        if (!range.set) return (0, 0, 0);
        return (range.tickLower, range.tickUpper, _liquidity(id, range.tickLower, range.tickUpper, ACTIVE_SALT));
    }

    /// @notice Per move: remove the active position, move the pool price to the new range, add the new one.
    function rebalance(Move[] calldata moves) external onlyKeeper {
        poolManager.unlock(abi.encode(OP_REBALANCE, abi.encode(moves)));
    }

    function pull(uint32[] calldata poolIndexes) external {
        if (msg.sender != emergency) revert NotEmergency();
        uint256 pulled = abi.decode(poolManager.unlock(abi.encode(OP_PULL, abi.encode(poolIndexes))), (uint256));
        emit Pulled(msg.sender, pulled);
    }

    /// @notice Adds to or removes from the pool's permanent position.
    function modifyPermanent(uint32 pool, int24 tickLower, int24 tickUpper, int256 liquidityDelta) external onlyOwner {
        poolManager.unlock(abi.encode(OP_PERMANENT, abi.encode(pool, tickLower, tickUpper, liquidityDelta)));
    }

    function withdraw(Currency currency, address to, uint256 amount) external onlyOwner {
        currency.transfer(to, amount);
        emit Withdrawn(currency, to, amount);
    }

    function setKeeper(address keeper, bool allowed) external onlyOwner {
        keepers[keeper] = allowed;
        emit KeeperSet(keeper, allowed);
    }

    /// @notice address(0): nobody can pull.
    function setEmergency(address emergency_) external onlyOwner {
        emergency = emergency_;
        emit EmergencySet(emergency_);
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

    function _unlockCallback(bytes calldata data) internal override returns (bytes memory) {
        (uint8 op, bytes memory args) = abi.decode(data, (uint8, bytes));

        if (op == OP_REBALANCE) {
            Move[] memory moves = abi.decode(args, (Move[]));
            for (uint256 i; i < moves.length; ++i) {
                _move(moves[i]);
            }
            for (uint256 i; i < moves.length; ++i) {
                PoolKey memory key = pools[moves[i].pool];
                _settle(key.currency0);
                _settle(key.currency1);
            }
            return "";
        }

        if (op == OP_PULL) {
            uint32[] memory indexes = abi.decode(args, (uint32[]));
            uint256 pulled;
            for (uint256 i; i < indexes.length; ++i) {
                PoolKey memory key = pools[indexes[i]];
                if (_removeActive(key) != 0) ++pulled;
                _settle(key.currency0);
                _settle(key.currency1);
            }
            return abi.encode(pulled);
        }

        // OP_PERMANENT
        (uint32 pool, int24 tickLower, int24 tickUpper, int256 liquidityDelta) =
            abi.decode(args, (uint32, int24, int24, int256));
        PoolKey memory permanentKey = pools[pool];
        poolManager.modifyLiquidity(
            permanentKey,
            ModifyLiquidityParams({
                tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityDelta, salt: PERMANENT_SALT
            }),
            ""
        );
        _settle(permanentKey.currency0);
        _settle(permanentKey.currency1);
        return "";
    }

    function _move(Move memory move) private {
        PoolKey memory key = pools[move.pool];
        PoolId id = key.toId();
        _removeActive(key);
        if (move.amount0 == 0 && move.amount1 == 0) return;

        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(move.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(move.tickUpper);
        _checkSafe(key, sqrtLower, sqrtUpper);

        // Put the pool price just inside the range, otherwise the position would not count as active.
        // The target lies on a range that passed `_checkSafe`, so the keeper cannot pick the price.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
        uint160 target = sqrtPriceX96;
        if (move.amount1 == 0) target = sqrtLower + 1;
        else if (move.amount0 == 0) target = sqrtUpper - 1;
        else if (sqrtPriceX96 <= sqrtLower) target = sqrtLower + 1;
        else if (sqrtPriceX96 >= sqrtUpper) target = sqrtUpper - 1;
        if (target != sqrtPriceX96) {
            poolManager.swap(
                key,
                SwapParams({
                    zeroForOne: target < sqrtPriceX96,
                    amountSpecified: -int256(uint256(type(uint128).max)),
                    sqrtPriceLimitX96: target
                }),
                ""
            );
            (sqrtPriceX96,,,) = poolManager.getSlot0(id);
        }

        uint160 sizing = move.amount1 == 0 ? sqrtLower : move.amount0 == 0 ? sqrtUpper : sqrtPriceX96;
        uint128 liquidity =
            LiquidityAmounts.getLiquidityForAmounts(sizing, sqrtLower, sqrtUpper, move.amount0, move.amount1);
        if (liquidity == 0) return;
        poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: move.tickLower,
                tickUpper: move.tickUpper,
                liquidityDelta: int256(uint256(liquidity)),
                salt: ACTIVE_SALT
            }),
            ""
        );
        _active[id] = Range({tickLower: move.tickLower, tickUpper: move.tickUpper, set: true});
        emit ActiveSet(id, move.tickLower, move.tickUpper, liquidity);
    }

    /// @dev Removes the active position and collects its fees.
    function _removeActive(PoolKey memory key) private returns (uint128 liquidity) {
        PoolId id = key.toId();
        Range memory range = _active[id];
        if (!range.set) return 0;
        liquidity = _liquidity(id, range.tickLower, range.tickUpper, ACTIVE_SALT);
        // A zero delta still collects the fees.
        poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: range.tickLower,
                tickUpper: range.tickUpper,
                liquidityDelta: -int256(uint256(liquidity)),
                salt: ACTIVE_SALT
            }),
            ""
        );
        delete _active[id];
        emit ActiveSet(id, range.tickLower, range.tickUpper, 0);
    }

    /// @dev Only ranges at most MAX_FEE below the ask and above the bid: beyond that the fee cap gives no cover.
    function _checkSafe(PoolKey memory key, uint160 sqrtLower, uint160 sqrtUpper) private view {
        (uint160 sqrtBaseX96, uint256 bid, uint256 ask,) = hook.targets(key.currency0, key.currency1);
        if (sqrtBaseX96 == 0) revert NoFeed();
        uint256 keep = FadeMath.PIPS - hook.MAX_FEE();
        if (FadeMath.ratio(sqrtLower, sqrtBaseX96, false) * FadeMath.PIPS < ask * keep) revert UnsafeRange();
        if (FadeMath.ratio(sqrtUpper, sqrtBaseX96, true) * keep > bid * FadeMath.PIPS) revert UnsafeRange();
    }

    /// @dev Pays or takes what is open with the PoolManager in `currency`.
    function _settle(Currency currency) private {
        int256 delta = poolManager.currencyDelta(address(this), currency);
        if (delta < 0) {
            uint256 amount = uint256(-delta);
            if (currency.isAddressZero()) {
                poolManager.settle{value: amount}();
            } else {
                poolManager.sync(currency);
                currency.transfer(address(poolManager), amount);
                poolManager.settle();
            }
        } else if (delta > 0) {
            poolManager.take(currency, address(this), uint256(delta));
        }
    }

    function _liquidity(PoolId id, int24 tickLower, int24 tickUpper, bytes32 salt) private view returns (uint128) {
        return
            poolManager.getPositionLiquidity(
                id, Position.calculatePositionKey(address(this), tickLower, tickUpper, salt)
            );
    }
}
