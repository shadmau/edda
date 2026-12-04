// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";

import {FadeLiquidity} from "../src/FadeLiquidity.sol";
import {FadeBase} from "./FadeBase.sol";

// liquidity manager: place, refill, shift between pools, emergency pull
contract FadeLiquidityTest is FadeBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }

    function _one(FadeLiquidity.Move memory move) private pure returns (FadeLiquidity.Move[] memory moves) {
        moves = new FadeLiquidity.Move[](1);
        moves[0] = move;
    }

    function _activeLiquidity(PoolKey memory key) private view returns (uint128 liquidity) {
        (,, liquidity) = liq.activeRange(key.toId());
    }

    function test_access() public {
        vm.prank(STRANGER);
        vm.expectRevert(FadeLiquidity.NotKeeper.selector);
        liq.rebalance(_one(_sellMove(inv0)));

        vm.startPrank(KEEPER);
        vm.expectRevert(FadeLiquidity.NotOwner.selector);
        liq.withdraw(c0, KEEPER, 1);
        vm.expectRevert(FadeLiquidity.NotOwner.selector);
        liq.modifyPermanent(SELL_POOL, -887272, 887272, 1e6);
        vm.expectRevert(FadeLiquidity.NotOwner.selector);
        liq.setKeeper(KEEPER, true);
        vm.expectRevert(FadeLiquidity.NotOwner.selector);
        liq.setEmergency(KEEPER);
        vm.expectRevert(FadeLiquidity.NotOwner.selector);
        liq.addPool(sellKey, 0);
        vm.stopPrank();

        vm.expectRevert();
        liq.unlockCallback("");
    }

    function test_addPool_checksHookAndDuplicates() public {
        vm.startPrank(OWNER);
        vm.expectRevert(FadeLiquidity.PoolExists.selector);
        liq.addPool(sellKey, 0);
        PoolKey memory foreign = PoolKey(c0, c1, 3000, 60, IHooks(address(0)));
        vm.expectRevert(FadeLiquidity.WrongHook.selector);
        liq.addPool(foreign, 0);
        vm.stopPrank();
        assertEq(liq.poolCount(), 2);
    }

    function test_withdraw_onlyOwner() public {
        uint256 before = _balance(c1, OWNER);
        vm.prank(OWNER);
        liq.withdraw(c1, OWNER, 5e6);
        assertEq(_balance(c1, OWNER), before + 5e6);
    }

    // a keeper can't put funds where the fee cap no longer covers them
    function test_rebalance_refusesRangeOutsideTheProtectedZone() public {
        FadeLiquidity.Move memory move = _sellMove(inv0);
        move.tickLower = baseTick - 2500; // ~22 % below the ask
        move.tickUpper = move.tickLower + 1;
        vm.prank(KEEPER);
        vm.expectRevert();
        liq.rebalance(_one(move));

        move = _buyMove(inv1);
        move.tickUpper = ((baseTick + 2500) / 2) * 2;
        move.tickLower = move.tickUpper - 2;
        vm.prank(KEEPER);
        vm.expectRevert();
        liq.rebalance(_one(move));

        // 19 % is still fine
        move = _sellMove(inv0);
        move.tickLower = baseTick - 2100;
        move.tickUpper = move.tickLower + 1;
        vm.prank(KEEPER);
        liq.rebalance(_one(move));
    }

    // after a fill: pull everything (incl. fees), reset the price, refill. nothing lost
    function test_rebalance_refillsAfterAFill() public {
        uint256 free0 = _balance(c0, address(liq));
        uint256 free1 = _balance(c1, address(liq));
        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 2);

        vm.prank(KEEPER);
        liq.rebalance(_one(_sellMove(inv0)));

        // all the taker paid (input + fee) is free balance now
        assertApproxEqAbs(_balance(c1, address(liq)), free1 + paid1, 2);
        // position is full again, the sold tokens came from the free balance
        assertApproxEqAbs(_balance(c0, address(liq)), free0 - got0, 2);
        assertEq(_sqrtPrice(sellKey), TickMath.getSqrtPriceAtTick(sellLower) + 1);
        assertGt(_activeLiquidity(sellKey), 0);

        (, uint256 ask) = _targets();
        (paid1, got0) = _buy0(sellKey, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask);
    }

    // proceeds of one pool fund the other in the same call
    function test_rebalance_shiftsProceedsBetweenPools() public {
        (uint256 paid1,) = _buy0(sellKey, inv1 / 2);
        vm.startPrank(OWNER);
        liq.withdraw(c1, OWNER, _balance(c1, address(liq)));
        vm.stopPrank();
        assertEq(_balance(c1, address(liq)), 0);

        FadeLiquidity.Move[] memory moves = new FadeLiquidity.Move[](2);
        moves[0] = _sellMove(inv0);
        moves[1] = _buyMove(inv1 + uint128(paid1) - 10);
        uint128 before = _activeLiquidity(buyKey);
        vm.prank(KEEPER);
        liq.rebalance(moves);
        assertGt(_activeLiquidity(buyKey), before * 14 / 10, "buy side grew by the proceeds");
        assertLt(_balance(c1, address(liq)), 20);
    }

    function test_rebalance_zeroAmountsOnlyRemove() public {
        uint256 free0 = _balance(c0, address(liq));
        FadeLiquidity.Move memory move = _sellMove(0);
        vm.prank(KEEPER);
        liq.rebalance(_one(move));
        assertEq(_activeLiquidity(sellKey), 0);
        assertApproxEqAbs(_balance(c0, address(liq)), free0 + inv0, 10);
    }

    // total value of the contract (free balance + positions) in currency1 at the base price
    // pulls everything in a snapshot to measure it
    function _totalValue(PoolKey memory key, uint32 pool, uint128 permanentLiquidity) private returns (uint256 value) {
        uint256 snapshot = vm.snapshotState();
        FadeLiquidity.Move[] memory moves = new FadeLiquidity.Move[](1);
        moves[0] = FadeLiquidity.Move(pool, 0, 0, 0, 0);
        vm.startPrank(OWNER);
        liq.rebalance(moves);
        if (permanentLiquidity != 0) {
            int24 spacing = key.tickSpacing;
            liq.modifyPermanent(
                pool,
                TickMath.minUsableTick(spacing),
                TickMath.maxUsableTick(spacing),
                -int256(uint256(permanentLiquidity))
            );
        }
        vm.stopPrank();
        value = _balance(c1, address(liq)) + FullMath.mulDiv(_balance(c0, address(liq)), num, den);
        vm.revertToState(snapshot);
    }

    // refill with a small permanent full-range position in the pool
    function test_rebalance_refillsWithPermanentPosition() public {
        uint128 permanent = 8.17e11; // ~10 dollars per side
        vm.prank(OWNER);
        liq.modifyPermanent(SELL_POOL, -887272, 887272, int256(uint256(permanent)));
        uint256 valueBefore = _totalValue(sellKey, SELL_POOL, permanent);

        (, uint256 ask) = _targets();
        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask);

        vm.prank(KEEPER);
        liq.rebalance(_one(_sellMove(inv0)));
        assertEq(_sqrtPrice(sellKey), TickMath.getSqrtPriceAtTick(sellLower) + 1, "price back inside the edge");
        assertGt(_activeLiquidity(sellKey), 0);
        // sold above the base price, so the holdings are worth more than before
        assertGt(_totalValue(sellKey, SELL_POOL, permanent), valueBefore);

        (paid1, got0) = _buy0(sellKey, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask);
        assertLe(_rel(paid1, got0), ask * 100_012 / 100_000);
    }

    // range starts on a tick-bitmap word boundary, price comes from above
    // exactly on the edge the pool would not count the position as active
    function test_rebalance_rangeOnAWordBoundaryCountsAsActive() public {
        // nearest 256-tick word boundary (tick spacing 1) below the current range
        int24 x = sellLower - 1;
        int24 lower = x - (((x % 256) + 256) % 256);
        vm.prank(KEEPER);
        liq.rebalance(_one(FadeLiquidity.Move(SELL_POOL, lower, lower + 1, inv0, 0)));
        (, int24 tick,,) = manager.getSlot0(sellKey.toId());
        assertEq(tick, lower);
        (,, uint128 liquidity) = liq.activeRange(sellKey.toId());
        assertGt(liquidity, 0);
        assertEq(manager.getLiquidity(sellKey.toId()), liquidity);
    }

    // only the emergency wallet can pull, at any time
    function test_pull_onlyTheEmergencyWallet() public {
        uint32[] memory all = new uint32[](2);
        (all[0], all[1]) = (SELL_POOL, BUY_POOL);
        address[3] memory others = [STRANGER, KEEPER, OWNER];
        for (uint256 i; i < 3; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(FadeLiquidity.NotEmergency.selector);
            liq.pull(all);
        }
        vm.prank(EMERGENCY);
        liq.pull(all);
        assertEq(_activeLiquidity(sellKey), 0);
        assertEq(_activeLiquidity(buyKey), 0);

        // owner can take the role away again
        vm.prank(OWNER);
        liq.setEmergency(address(0));
        _place();
        vm.prank(EMERGENCY);
        vm.expectRevert(FadeLiquidity.NotEmergency.selector);
        liq.pull(all);
    }

    // pull moves the active positions back into the contract, nothing goes to the caller
    function test_pull_bringsEverythingHome() public {
        uint256 free0 = _balance(c0, address(liq));
        uint256 free1 = _balance(c1, address(liq));
        uint32[] memory all = new uint32[](2);
        (all[0], all[1]) = (SELL_POOL, BUY_POOL);

        vm.prank(EMERGENCY);
        liq.pull(all);
        assertEq(_activeLiquidity(sellKey), 0);
        assertEq(_activeLiquidity(buyKey), 0);
        assertApproxEqAbs(_balance(c0, address(liq)), free0 + inv0, 10);
        assertApproxEqAbs(_balance(c1, address(liq)), free1 + inv1, 10);
        assertEq(_balance(c0, EMERGENCY) + _balance(c1, EMERGENCY), 0);

        // nothing left: a second call is a no-op
        vm.prank(EMERGENCY);
        liq.pull(all);
        assertApproxEqAbs(_balance(c0, address(liq)), free0 + inv0, 10);
    }

    // permanent position stays through a pull, the pool still quotes (at a bad price)
    function test_pull_keepsThePermanentPosition() public {
        vm.prank(OWNER);
        liq.modifyPermanent(SELL_POOL, -887272, 887272, 1e9);
        assertGt(manager.getLiquidity(sellKey.toId()), 1e9, "active and permanent liquidity");

        uint32[] memory pools = new uint32[](1);
        pools[0] = SELL_POOL;
        vm.prank(EMERGENCY);
        liq.pull(pools);
        assertEq(_activeLiquidity(sellKey), 0);
        assertEq(manager.getLiquidity(sellKey.toId()), 1e9, "only the permanent position is left");

        // limit close by so the swap doesn't walk the whole empty range
        (, uint256 ask) = _targets();
        BalanceDelta delta = _swap(TAKER, sellKey, false, -100, TickMath.getSqrtPriceAtTick(sellLower + 100));
        uint256 got0 = uint256(uint128(delta.amount0()));
        assertGt(got0, 0);
        _assertAtOrAboveAsk(uint256(uint128(-delta.amount1())), got0, ask);

        vm.prank(OWNER);
        liq.modifyPermanent(SELL_POOL, -887272, 887272, -1e9);
        assertEq(manager.getLiquidity(sellKey.toId()), 0);
    }

    // native ETH as currency0: place, fill, refill, withdraw
    function test_nativeEth_pool() public {
        Currency eth = Currency.wrap(address(0));
        Currency tkn = Currency.wrap(address(token));
        // 20 tokens per ETH
        uint160 base = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(20e18, 1 << 192, 1e18)));
        int24 lower = TickMath.getTickAtSqrtPrice(base) - PARK_TICKS;
        PoolKey memory key = PoolKey(eth, tkn, LPFeeLibrary.DYNAMIC_FEE_FLAG, 1, IHooks(address(hook)));

        vm.startPrank(OWNER);
        hook.setFeed(eth, tkn, _feed(base));
        uint32 pool = uint32(liq.addPool(key, TickMath.getSqrtPriceAtTick(lower)));
        vm.stopPrank();
        vm.deal(address(liq), 10 ether);

        FadeLiquidity.Move memory move =
            FadeLiquidity.Move({pool: pool, tickLower: lower, tickUpper: lower + 1, amount0: 1 ether, amount1: 0});
        vm.prank(KEEPER);
        liq.rebalance(_one(move));
        assertApproxEqAbs(address(liq).balance, 9 ether, 2);

        // taker buys ETH with tokens
        (,, uint256 ask,) = hook.targets(eth, tkn);
        uint256 ethBefore = TAKER.balance;
        BalanceDelta delta = _swap(TAKER, key, false, -10e18, TickMath.MAX_SQRT_PRICE - 1);
        uint256 gotEth = uint256(uint128(delta.amount0()));
        assertEq(TAKER.balance, ethBefore + gotEth);
        // paid / got >= ask * 20
        assertGe(uint256(10e18) * ONE, ask * gotEth * 20);
        assertLe(uint256(10e18) * ONE, ask * gotEth * 20 * 100_012 / 100_000);

        // taker sells ETH into the same pool (msg.value)
        vm.deal(TAKER, 1 ether);
        vm.prank(TAKER);
        router.swap{value: 0.1 ether}(key, SwapParams(true, -0.1 ether, TickMath.MIN_SQRT_PRICE + 1));

        vm.prank(KEEPER);
        liq.rebalance(_one(move));
        assertGt(_activeLiquidity(key), 0);

        uint256 ownerBefore = OWNER.balance;
        vm.prank(OWNER);
        liq.withdraw(eth, OWNER, 1 ether);
        assertEq(OWNER.balance, ownerBefore + 1 ether);
    }
}
