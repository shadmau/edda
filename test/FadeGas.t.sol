// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "v4-core/src/libraries/TransientStateLibrary.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {FadeLiquidity} from "../src/FadeLiquidity.sol";
import {FadeBase} from "./FadeBase.sol";

struct Shift {
    PoolKey key;
    int24 lower;
    int24 upper;
    int24 by;
    int256 liquidity;
}

// LP contract for pools without a hook: removes each position and re-adds it `by` ticks higher, one unlock
contract NoHookMover is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;

    IPoolManager internal immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function run(Shift[] calldata s) external {
        manager.unlock(abi.encode(s));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(manager));
        Shift[] memory s = abi.decode(raw, (Shift[]));
        for (uint256 i; i < s.length; ++i) {
            if (s[i].by != 0) {
                manager.modifyLiquidity(s[i].key, ModifyLiquidityParams(s[i].lower, s[i].upper, -s[i].liquidity, 0), "");
            }
            manager.modifyLiquidity(
                s[i].key, ModifyLiquidityParams(s[i].lower + s[i].by, s[i].upper + s[i].by, s[i].liquidity, 0), ""
            );
        }
        for (uint256 i; i < s.length; ++i) {
            _settle(s[i].key.currency0);
            _settle(s[i].key.currency1);
        }
        return "";
    }

    function _settle(Currency c) private {
        int256 delta = manager.currencyDelta(address(this), c);
        if (delta < 0) {
            manager.sync(c);
            MockERC20(Currency.unwrap(c)).transfer(address(manager), uint256(-delta));
            manager.settle();
        } else if (delta > 0) {
            manager.take(c, address(this), uint256(delta));
        }
    }
}

// gas numbers are whole transactions
contract FadeGasTest is FadeBase {
    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }

    function test_gas_swapAndRebalance() public {
        vm.prank(TAKER);
        router.swap(sellKey, SwapParams(false, -int256(uint256(inv1 / 2)), TickMath.MAX_SQRT_PRICE - 1));
        emit log_named_uint("swap inside the tick (test router), transaction gas", vm.lastFrameGas().gasTotalUsed);

        FadeLiquidity.Move[] memory moves = new FadeLiquidity.Move[](1);
        moves[0] = _sellMove(inv0);
        vm.prank(KEEPER);
        liq.rebalance(moves);
        emit log_named_uint("rebalance one pool (remove, reset price, add)", vm.lastFrameGas().gasTotalUsed);

        moves = new FadeLiquidity.Move[](2);
        moves[0] = _sellMove(inv0);
        moves[1] = _buyMove(inv1);
        vm.prank(KEEPER);
        liq.rebalance(moves);
        emit log_named_uint("rebalance two pools", vm.lastFrameGas().gasTotalUsed);
    }

    // the same requote without a hook: 9 pools, one position each, removed and re-added in one tx
    // compare with test_update_gas (one word = 9 pairs)
    function test_gas_requoteWithoutHook() public {
        NoHookMover mover = new NoHookMover(manager);
        usd.mint(address(mover), 1e30);
        Shift[] memory s = new Shift[](9);
        for (uint256 i; i < 9; ++i) {
            address t = address(new MockERC20("Token", "TKN", 18));
            bool usdIs0 = address(usd) < t;
            (address a, address b) = usdIs0 ? (address(usd), t) : (t, address(usd));
            PoolKey memory key = PoolKey(Currency.wrap(a), Currency.wrap(b), 500, 10, IHooks(address(0)));
            manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
            // dollar-only position: above the price if the dollar is currency0, below otherwise
            int24 lower = usdIs0 ? int24(100) : int24(-200);
            s[i] = Shift(key, lower, lower + 10, 0, 1e15);
        }
        mover.run(s); // place
        for (uint256 i; i < 9; ++i) {
            s[i].by = 10;
        }
        mover.run(s); // first move, warms up the slots
        for (uint256 i; i < 9; ++i) {
            (s[i].lower, s[i].upper) = (s[i].lower + 10, s[i].upper + 10);
        }
        mover.run(s);
        uint256 gasUsed = vm.lastFrameGas().gasTotalUsed;
        emit log_named_uint("no hook: move 9 positions, transaction gas", gasUsed);
        assertGt(gasUsed, 1_000_000);
    }
}
