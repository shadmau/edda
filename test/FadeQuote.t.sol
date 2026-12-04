// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {SqrtPriceMath} from "v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {FadeHook} from "../src/FadeHook.sol";
import {FadeBase} from "./FadeBase.sol";
import {TestRouter} from "./utils/TestRouter.sol";

// fee rule against real swaps, run for both token orders
abstract contract QuoteTests is FadeBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    // tick width + rounding: how far above the ask a fill can land
    uint256 private constant SELL_SLACK = 100_012;
    uint256 private constant BUY_SLACK = 99_978;

    function test_buy_paysTheAsk() public {
        (, uint256 ask) = _targets();
        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 2);
        assertEq(paid1, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask);
        assertLe(_rel(paid1, got0), ask * SELL_SLACK / 100_000, "quote wider than the tick");
    }

    function test_sell_getsTheBid() public {
        (uint256 bid,) = _targets();
        (uint256 paid0, uint256 got1) = _sell0(buyKey, inv0 / 2);
        assertEq(paid0, inv0 / 2);
        _assertAtOrBelowBid(paid0, got1, bid);
        assertGe(_rel(got1, paid0), bid * BUY_SLACK / 100_000, "quote wider than the tick");
    }

    function test_exactOutput_paysTheAsk() public {
        (, uint256 ask) = _targets();
        BalanceDelta delta = _swap(TAKER, sellKey, false, int256(uint256(inv0 / 4)), TickMath.MAX_SQRT_PRICE - 1);
        uint256 got0 = uint256(uint128(delta.amount0()));
        uint256 paid1 = uint256(uint128(-delta.amount1()));
        assertEq(got0, inv0 / 4);
        _assertAtOrAboveAsk(paid1, got0, ask);
        assertLe(_rel(paid1, got0), ask * SELL_SLACK / 100_000);
    }

    // the other direction isn't blocked, it just quotes badly
    function test_otherDirection_isFarFromTheTarget() public {
        (uint256 bid, uint256 ask) = _targets();
        _buy0(sellKey, inv1 / 2);
        (uint256 paid0, uint256 got1) = _sell0(sellKey, inv0 / 10);
        _assertAtOrBelowBid(paid0, got1, bid);
        assertLt(_rel(got1, paid0), bid * 96 / 100);

        _sell0(buyKey, inv0 / 2);
        (uint256 paid1, uint256 got0) = _buy0(buyKey, inv1 / 10);
        _assertAtOrAboveAsk(paid1, got0, ask);
        assertGt(_rel(paid1, got0), ask * 104 / 100);
    }

    // one storage word moves the quote, liquidity and pool price stay put
    function test_update_movesTheQuoteWithoutMovingLiquidity() public {
        (, uint256 ask0) = _targets();
        uint24 fee0 = hook.getFee(sellKey, false);
        uint160 price0 = _sqrtPrice(sellKey);
        (,, uint128 liquidity0) = liq.activeRange(sellKey.toId());

        _setQuote(100, 39); // mid up by 10 bp
        (, uint256 ask1) = _targets();
        assertApproxEqRel(ask1, ask0 * 1001 / 1000, 1e12);
        assertGt(hook.getFee(sellKey, false), fee0);
        assertEq(_sqrtPrice(sellKey), price0);
        (,, uint128 liquidity1) = liq.activeRange(sellKey.toId());
        assertEq(liquidity1, liquidity0);

        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask1);
        assertLe(_rel(paid1, got0), ask1 * SELL_SLACK / 100_000);
    }

    // pool price sits inside both ranges, so the positions count as active liquidity
    function test_placedPositions_countAsActiveLiquidity() public view {
        PoolKey[2] memory keys = [sellKey, buyKey];
        for (uint256 i; i < 2; ++i) {
            (int24 lower, int24 upper, uint128 liquidity) = liq.activeRange(PoolIdLibrary.toId(keys[i]));
            (uint160 sqrtPriceX96, int24 tick,,) = manager.getSlot0(PoolIdLibrary.toId(keys[i]));
            assertGe(tick, lower);
            assertLt(tick, upper);
            assertGt(liquidity, 0);
            assertEq(manager.getLiquidity(PoolIdLibrary.toId(keys[i])), liquidity);
            // sell pool holds currency0, buy pool currency1, the other side is dust
            uint256 dust = i == 0
                ? SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(lower), sqrtPriceX96, liquidity, true)
                : SqrtPriceMath.getAmount0Delta(sqrtPriceX96, TickMath.getSqrtPriceAtTick(upper), liquidity, true);
            assertLe(dust, 1, "one wei at most");
        }
    }

    // pricing from stored pool state (price + stored LP fee) must also land near the quote
    function test_storedFee_matchesTheQuoteForStateReaders() public view {
        (uint256 bid, uint256 ask) = _targets();
        (,,, uint24 sellPoolFee) = manager.getSlot0(PoolIdLibrary.toId(sellKey));
        (,,, uint24 buyPoolFee) = manager.getSlot0(PoolIdLibrary.toId(buyKey));
        assertEq(sellPoolFee, hook.getFee(sellKey, false));
        assertEq(buyPoolFee, hook.getFee(buyKey, true));

        // first-unit price the way a state reader computes it, relative to base (1e18)
        uint256 poolSell = _rel(uint256(_sqrtPrice(sellKey)) ** 2 >> 96, 1 << 96);
        uint256 readerAsk = poolSell * 1e6 / (1e6 - sellPoolFee);
        uint256 poolBuy = _rel(uint256(_sqrtPrice(buyKey)) ** 2 >> 96, 1 << 96);
        uint256 readerBid = poolBuy * (1e6 - buyPoolFee) / 1e6;
        assertApproxEqRel(readerAsk, ask, 0.0001e18, "within 1 bp of the ask");
        assertApproxEqRel(readerBid, bid, 0.0001e18, "within 1 bp of the bid");
    }

    // buying more than the tick holds: no revert, the rest just isn't filled
    function test_emptyTick_endsTheQuote() public {
        (, uint256 ask) = _targets();
        uint160 limit = TickMath.getSqrtPriceAtTick(sellLower + 50);
        BalanceDelta delta = _swap(TAKER, sellKey, false, -int256(uint256(inv1) * 3), limit);
        uint256 paid1 = uint256(uint128(-delta.amount1()));
        uint256 got0 = uint256(uint128(delta.amount0()));
        assertLt(paid1, uint256(inv1) * 3, "only part of the order is filled");
        assertApproxEqRel(got0, inv0, 1e12, "the whole tick is sold");
        _assertAtOrAboveAsk(paid1, got0, ask);

        delta = _swap(TAKER, sellKey, false, -int256(uint256(inv1)), TickMath.getSqrtPriceAtTick(sellLower + 60));
        assertEq(delta.amount0(), 0);
        assertEq(delta.amount1(), 0);
    }

    function test_staleQuote_chargesTheStaleFee() public {
        assertLt(hook.getFee(sellKey, false), 60_000);
        (,,, bool live) = hook.targets(c0, c1);
        assertTrue(live);

        vm.warp(vm.getBlockTimestamp() + 6);
        (,,, live) = hook.targets(c0, c1);
        assertFalse(live);
        assertEq(hook.getFee(sellKey, false), hook.MAX_FEE());
        assertEq(hook.getFee(buyKey, true), hook.MAX_FEE());

        // still tradable, at a bad price
        (, uint256 ask) = _targets();
        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 10);
        assertGt(got0, 0);
        assertGt(_rel(paid1, got0), ask * 110 / 100);

        _setQuote(0, 39);
        assertLt(hook.getFee(sellKey, false), 60_000);
    }

    // after a key rotation only words the new updater wrote after the switch count
    function test_rotation_oldKeyCannotTouchTheQuote() public {
        // new key wrote before the switch, those words must not count
        assertTrue(_update(UPDATER1, abi.encodePacked(uint8(0), bytes32(_word0(-2000, 0)))));
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(OWNER);
        hook.setParams(0, 200_000, 5, UPDATER1);
        assertEq(hook.getFee(sellKey, false), hook.MAX_FEE(), "stale until the new updater writes");

        assertTrue(_update(UPDATER1, abi.encodePacked(uint8(0), bytes32(_word0(0, 39)))));
        uint24 fee = hook.getFee(sellKey, false);
        assertLt(fee, 60_000);

        // old key keeps writing: no effect, no rebase
        vm.warp(vm.getBlockTimestamp() + 1);
        assertTrue(_update(UPDATER0, abi.encodePacked(uint8(0), bytes32(_word0(-2000, 0)))));
        assertEq(hook.getFee(sellKey, false), fee);
        vm.prank(UPDATER0);
        vm.expectRevert(FadeHook.NotUpdater.selector);
        hook.rebase(new bytes32[](0), new uint160[](0), "");
    }

    // anyone can push the pool price through empty ticks for free
    // that only makes the quote worse, until the keeper puts the price back
    function test_slidingThePoolPrice_onlyWorsensTheQuote() public {
        (uint256 bid, uint256 ask) = _targets();
        uint24 buyFee = hook.getFee(sellKey, false);
        uint24 sellFee = hook.getFee(buyKey, true);

        uint160 before = _sqrtPrice(sellKey);
        _swap(STRANGER, sellKey, true, -1000, TickMath.getSqrtPriceAtTick(sellLower - 3000));
        assertLt(_sqrtPrice(sellKey), before, "price slid down");
        assertEq(hook.getFee(sellKey, false), hook.MAX_FEE());

        before = _sqrtPrice(buyKey);
        _swap(STRANGER, buyKey, false, -1000, TickMath.getSqrtPriceAtTick(buyUpper + 3000));
        assertGt(_sqrtPrice(buyKey), before, "price slid up");
        assertEq(hook.getFee(buyKey, true), hook.MAX_FEE());

        uint256 snapshot = vm.snapshotState();
        (uint256 paid1, uint256 got0) = _buy0(sellKey, inv1 / 2);
        assertGt(_rel(paid1, got0), ask * 110 / 100, "a buyer pays far more than the ask");
        (uint256 paid0, uint256 got1) = _sell0(buyKey, inv0 / 2);
        assertLt(_rel(got1, paid0), bid * 90 / 100, "a seller gets far less than the bid");
        vm.revertToState(snapshot);

        // keeper puts the price back, quote is as before
        _place();
        assertEq(hook.getFee(sellKey, false), buyFee);
        assertEq(hook.getFee(buyKey, true), sellFee);
        (paid1, got0) = _buy0(sellKey, inv1 / 2);
        _assertAtOrAboveAsk(paid1, got0, ask);
        assertLe(_rel(paid1, got0), ask * SELL_SLACK / 100_000);
        (paid0, got1) = _sell0(buyKey, inv0 / 2);
        _assertAtOrBelowBid(paid0, got1, bid);
        assertGe(_rel(got1, paid0), bid * BUY_SLACK / 100_000);
    }

    // fee floor applies to that caller only and never lowers the fee
    function test_callerFee_floorsTheFeeOfThatCallerOnly() public {
        uint256 snapshot = vm.snapshotState();
        (, uint256 baseline) = _buy0(sellKey, inv1 / 2);
        vm.revertToState(snapshot);

        // a floor below the computed fee changes nothing
        uint24 fee = hook.getFee(sellKey, false);
        vm.prank(OWNER);
        hook.setCallerFee(address(router), fee - 1);
        snapshot = vm.snapshotState();
        (, uint256 got0) = _buy0(sellKey, inv1 / 2);
        assertEq(got0, baseline, "floor below the fee");
        vm.revertToState(snapshot);

        // at the cap this router pays 20 %, another contract still gets the quote
        uint24 max = hook.MAX_FEE();
        vm.prank(OWNER);
        hook.setCallerFee(address(router), max);
        snapshot = vm.snapshotState();
        (, got0) = _buy0(sellKey, inv1 / 2);
        assertLt(got0, baseline * 90 / 100, "floor at the cap");
        vm.revertToState(snapshot);

        TestRouter other = new TestRouter(manager);
        vm.startPrank(TAKER);
        token.approve(address(other), type(uint256).max);
        usd.approve(address(other), type(uint256).max);
        BalanceDelta delta =
            other.swap(sellKey, SwapParams(false, -int256(uint256(inv1 / 2)), TickMath.MAX_SQRT_PRICE - 1));
        vm.stopPrank();
        assertEq(uint256(uint128(delta.amount0())), baseline, "other caller");
    }

    // fee doesn't read tx context: same caller + same state = same fee, whoever signed, any gas price
    // a floor on the signer does nothing
    function testFuzz_swap_ignoresOriginAndGasPrice(address origin, uint64 gasPrice) public {
        address signer = address(0x5161E5);
        uint24 max = hook.MAX_FEE();
        vm.prank(OWNER);
        hook.setCallerFee(signer, max);
        SwapParams memory p = SwapParams(false, -int256(uint256(inv1 / 2)), TickMath.MAX_SQRT_PRICE - 1);

        uint256 snapshot = vm.snapshotState();
        vm.prank(TAKER, signer);
        BalanceDelta a = router.swap(sellKey, p);
        vm.revertToState(snapshot);

        vm.txGasPrice(gasPrice);
        vm.prank(TAKER, origin);
        BalanceDelta b = router.swap(sellKey, p);
        assertEq(BalanceDelta.unwrap(a), BalanceDelta.unwrap(b));
    }

    function test_pairWithoutFeed_chargesTheMaximum() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        (Currency a, Currency b) = address(other) < address(usd)
            ? (Currency.wrap(address(other)), Currency.wrap(address(usd)))
            : (Currency.wrap(address(usd)), Currency.wrap(address(other)));
        PoolKey memory key = PoolKey(a, b, LPFeeLibrary.DYNAMIC_FEE_FLAG, 1, IHooks(address(hook)));
        vm.prank(OWNER);
        manager.initialize(key, sqrtBase);
        assertEq(hook.getFee(key, true), hook.MAX_FEE());
        assertEq(hook.getFee(key, false), hook.MAX_FEE());
    }

    // example: price 149.73, half spread 3.9 bp, buy for 500 dollars
    function test_example_buyTokenFor500Dollars() public {
        uint256 gotToken;
        uint256 expected;
        if (_tokenIsCurrency0()) {
            (, gotToken) = _buy0(sellKey, 500e6);
            // 500 / (149.73 * 1.00039)
            expected = uint256(500e18) * 1e7 / (14_973 * 100_039);
            assertGe(gotToken, expected * 99_988 / 100_000);
        } else {
            (, gotToken) = _sell0(buyKey, 500e6);
            // 500 * (1 / 149.73) * (1 - 0.00039)
            expected = uint256(500e18) * 100 * 99_961 / (14_973 * 100_000);
            assertGe(gotToken, expected * 99_978 / 100_000);
        }
        assertLe(gotToken, expected, "never better than our quote");
    }
}

contract QuoteTokenIsCurrency0Test is QuoteTests {
    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }
}

contract QuoteDollarIsCurrency0Test is QuoteTests {
    function _tokenIsCurrency0() internal pure override returns (bool) {
        return false;
    }
}
