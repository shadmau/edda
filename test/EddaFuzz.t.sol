// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";

import {EddaHook} from "../src/EddaHook.sol";
import {EddaLiquidity} from "../src/EddaLiquidity.sol";
import {EddaBase} from "./EddaBase.sol";

// fuzz tests of the fee rule, checked on what the PoolManager actually moved
abstract contract FuzzTests is EddaBase {
    struct Scenario {
        uint256 spacingIndex;
        int256 mid1;
        uint256 spread1;
        uint256 park;
        bool sellSide;
        uint256 preTrade;
        int256 mid2;
        uint256 spread2;
        int256 slide;
        uint256 slideAmount;
        bool zeroForOne;
        bool exactIn;
        uint256 amount;
        bool permanent;
    }

    // LP profit over all swaps of a run, each valued at the mid at that time (currency1 * den * 1e18)
    int256 private _pnl;
    bool private _strict;

    // swap as `who`. strict: the taker must not get better than the current quote
    function _checkedSwap(address who, PoolKey memory key, bool zeroForOne, int256 amountSpecified, uint160 limit)
        internal
    {
        (uint256 bid, uint256 ask) = _targets();
        uint256 mid = (bid + ask) / 2;
        uint160 price = _sqrtPrice(key);
        if (zeroForOne ? limit >= price : limit <= price) return; // PoolManager would reject the limit
        BalanceDelta delta = _swap(who, key, zeroForOne, amountSpecified, limit);
        if (zeroForOne) {
            assertLe(delta.amount0(), 0);
            assertGe(delta.amount1(), 0);
            uint256 paid0 = uint256(uint128(-delta.amount0()));
            uint256 got1 = uint256(uint128(delta.amount1()));
            if (_strict) _assertAtOrBelowBid(paid0, got1, bid);
            _pnl += int256(paid0 * num * mid) - int256(got1 * den * ONE);
        } else {
            assertLe(delta.amount1(), 0);
            assertGe(delta.amount0(), 0);
            uint256 paid1 = uint256(uint128(-delta.amount1()));
            uint256 got0 = uint256(uint128(delta.amount0()));
            if (_strict) _assertAtOrAboveAsk(paid1, got0, ask);
            _pnl += int256(paid1 * den * ONE) - int256(got0 * num * mid);
        }
    }

    // any quote, tick spacing, parking distance, earlier fills, moved pool price, any swap:
    // the taker never gets better than the quote
    function testFuzz_takerNeverBeatsTheQuote(
        uint8 spacingIndex,
        int16 mid1,
        uint16 spread1,
        uint16 park,
        bool sellSide,
        uint64 preTrade,
        int16 mid2,
        uint16 spread2,
        int16 slide,
        bool zeroForOne,
        bool exactIn,
        uint64 amount
    ) public {
        Scenario memory s;
        s.spacingIndex = spacingIndex % 3;
        s.mid1 = bound(int256(mid1), -300, 300);
        s.spread1 = bound(uint256(spread1), 0, 500);
        // parked up to ~7 % away, quote then moves up to 2 %: still inside what the fee cap covers
        s.park = bound(uint256(park), 2, 700);
        s.sellSide = sellSide;
        s.preTrade = preTrade;
        s.mid2 = bound(int256(mid2), -2000, 2000);
        s.spread2 = bound(uint256(spread2), 0, 500);
        s.slide = bound(int256(slide), -4000, 4000);
        s.slideAmount = 1000;
        s.zeroForOne = zeroForOne;
        s.exactIn = exactIn;
        s.amount = amount;
        _strict = true;
        _run(s);
    }

    // with a small permanent full-range position: over the whole run the LP never ends up worse off vs the mid
    function testFuzz_withPermanentPosition_neverWorseOff(
        uint8 spacingIndex,
        int16 mid1,
        uint16 spread1,
        uint16 park,
        bool sellSide,
        uint64 preTrade,
        int16 slide,
        uint64 slideAmount,
        bool zeroForOne,
        bool exactIn,
        uint64 amount
    ) public {
        Scenario memory s;
        s.spacingIndex = spacingIndex % 3;
        s.mid1 = bound(int256(mid1), -300, 300);
        s.spread1 = bound(uint256(spread1), 0, 500);
        s.park = bound(uint256(park), 2, 700);
        s.sellSide = sellSide;
        s.preTrade = preTrade;
        (s.mid2, s.spread2) = (s.mid1, s.spread1); // quote stays put
        s.slide = bound(int256(slide), -4000, 4000);
        s.slideAmount = slideAmount;
        s.zeroForOne = zeroForOne;
        s.exactIn = exactIn;
        s.amount = amount;
        s.permanent = true;
        _run(s);
        assertGe(_pnl, 0, "worse off against the mid");
    }

    function _floor(int24 tick, int24 spacing) private pure returns (int24) {
        int24 down = (tick / spacing) * spacing;
        return (tick < 0 && tick % spacing != 0) ? down - spacing : down;
    }

    function _run(Scenario memory s) private {
        // start from empty pools
        EddaLiquidity.Move[] memory moves = new EddaLiquidity.Move[](2);
        moves[0] = _sellMove(0);
        moves[1] = _buyMove(0);
        vm.prank(KEEPER);
        liq.rebalance(moves);

        _setQuote(s.mid1, s.spread1);

        int24 spacing = [int24(1), 10, 60][s.spacingIndex];
        PoolKey memory key = sellKey;
        key.tickSpacing = spacing;
        uint32 pool = SELL_POOL;
        EddaLiquidity.Move[] memory one = new EddaLiquidity.Move[](1);
        int24 edge;
        if (s.sellSide) {
            edge = _floor(baseTick - int24(int256(s.park)), spacing);
            one[0] = EddaLiquidity.Move(0, edge, edge + spacing, inv0, 0);
        } else {
            edge = _floor(baseTick + int24(int256(s.park)), spacing) + spacing;
            one[0] = EddaLiquidity.Move(0, edge - spacing, edge, 0, inv1);
        }
        if (spacing != 1) {
            vm.prank(OWNER);
            pool = uint32(liq.addPool(key, TickMath.getSqrtPriceAtTick(edge)));
        }
        one[0].pool = pool;
        if (s.permanent) {
            // ~10 dollars per side
            vm.prank(OWNER);
            liq.modifyPermanent(
                pool, TickMath.minUsableTick(spacing), TickMath.maxUsableTick(spacing), int256(uint256(8.17e11))
            );
        }
        vm.prank(KEEPER);
        liq.rebalance(one);

        // an earlier fill, from nothing up to more than the whole position
        if (s.sellSide) {
            uint256 pre = bound(s.preTrade, 0, uint256(inv1) * 3 / 2);
            if (pre != 0) _checkedSwap(TAKER, key, false, -int256(pre), TickMath.getSqrtPriceAtTick(baseTick + 3000));
        } else {
            uint256 pre = bound(s.preTrade, 0, uint256(inv0) * 3 / 2);
            if (pre != 0) _checkedSwap(TAKER, key, true, -int256(pre), TickMath.getSqrtPriceAtTick(baseTick - 3000));
        }

        // quote moves, then someone moves the pool price
        _setQuote(s.mid2, s.spread2);
        uint160 target = TickMath.getSqrtPriceAtTick(baseTick + int24(s.slide));
        bool down = target < _sqrtPrice(key);
        uint256 slideCap = down ? uint256(inv0) / 10 : uint256(inv1) / 10;
        _checkedSwap(STRANGER, key, down, -int256(bound(s.slideAmount, 1, slideCap)), target);

        // the swap under test
        uint256 cap = (s.zeroForOne == s.exactIn) ? uint256(inv0) * 3 : uint256(inv1) * 3;
        int256 specified = int256(bound(s.amount, 1, cap));
        _checkedSwap(
            TAKER,
            key,
            s.zeroForOne,
            s.exactIn ? -specified : specified,
            TickMath.getSqrtPriceAtTick(s.zeroForOne ? baseTick - 6000 : baseTick + 6000)
        );
    }

    // the swap path never reverts, whatever is in the price words and wherever the pool price is
    function testFuzz_feeNeverReverts(
        uint256 word0,
        uint256 wordN,
        uint8 wordIndex,
        uint8 shift,
        uint160 sqrtPrice,
        uint32 age,
        bool placed
    ) public {
        EddaHook.Feed memory feed = EddaHook.Feed(sqrtBase, wordIndex, uint8(bound(shift, 0, 198)));
        vm.prank(OWNER);
        hook.setFeed(c0, c1, feed);
        assertTrue(_update(UPDATER0, abi.encodePacked(uint8(0), bytes32(word0), wordIndex, bytes32(wordN))));

        PoolKey memory key = placed ? sellKey : PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 7, IHooks(address(hook)));
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        if (!placed) {
            vm.prank(OWNER);
            manager.initialize(key, sqrtPrice);
        }
        vm.warp(vm.getBlockTimestamp() + bound(age, 0, 1000));

        assertLe(hook.getFee(key, true), hook.MAX_FEE());
        assertLe(hook.getFee(key, false), hook.MAX_FEE());
        hook.targets(c0, c1);

        // real swap through the PoolManager, a few ticks
        uint160 price = _sqrtPrice(key);
        int24 tick = TickMath.getTickAtSqrtPrice(price);
        if (tick > TickMath.MIN_TICK + 20) _swap(TAKER, key, true, -1000, TickMath.getSqrtPriceAtTick(tick - 10));
        price = _sqrtPrice(key);
        tick = TickMath.getTickAtSqrtPrice(price);
        if (tick < TickMath.MAX_TICK - 20) _swap(TAKER, key, false, -1000, TickMath.getSqrtPriceAtTick(tick + 10));
    }
}

contract FuzzTokenIsCurrency0Test is FuzzTests {
    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }
}

contract FuzzDollarIsCurrency0Test is FuzzTests {
    function _tokenIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
