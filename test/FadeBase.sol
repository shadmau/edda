// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {FixedPointMathLib} from "solmate/src/utils/FixedPointMathLib.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

import {FadeHook} from "../src/FadeHook.sol";
import {FadeLiquidity} from "../src/FadeLiquidity.sol";
import {TestRouter} from "./utils/TestRouter.sol";

// base setup for the tests: token (18 dec) vs dollar (6 dec) at 149.73
// two pools, one sells currency0, one buys it
abstract contract FadeBase is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint160 internal constant HOOK_FLAGS =
        uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG);

    address internal constant OWNER = address(0xA11CE);
    address internal constant KEEPER = address(0xBEE9);
    address internal constant UPDATER0 = address(0x1000);
    address internal constant UPDATER1 = address(0x1001);
    address internal constant TAKER = address(0x7A4E);
    address internal constant STRANGER = address(0x5712);
    address internal constant EMERGENCY = address(0xE11E);

    uint256 internal constant ONE = 1e18;
    int256 internal constant MID_ZERO = 8192;
    // ~5 % in ticks
    int24 internal constant PARK_TICKS = 513;

    IPoolManager internal manager;
    FadeHook internal hook;
    FadeLiquidity internal liq;
    TestRouter internal router;
    MockERC20 internal token;
    MockERC20 internal usd;

    Currency internal c0;
    Currency internal c1;
    // base price as a fraction, currency1 per currency0 (raw units)
    uint256 internal num;
    uint256 internal den;
    uint160 internal sqrtBase;
    int24 internal baseTick;

    // sell pool: currency0 for sale (tick spacing 1), buy pool: we buy currency0 (spacing 2)
    PoolKey internal sellKey;
    PoolKey internal buyKey;
    uint32 internal constant SELL_POOL = 0;
    uint32 internal constant BUY_POOL = 1;
    int24 internal sellLower;
    int24 internal buyUpper;
    // ~1000 dollars per side
    uint128 internal inv0;
    uint128 internal inv1;

    function _tokenIsCurrency0() internal pure virtual returns (bool);

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        manager = new PoolManager(address(this));
        router = new TestRouter(manager);

        token = new MockERC20("Token", "TKN", 18);
        usd = new MockERC20("Dollar", "USD", 6);
        while ((address(token) < address(usd)) != _tokenIsCurrency0()) {
            usd = new MockERC20("Dollar", "USD", 6);
        }
        if (_tokenIsCurrency0()) {
            (c0, c1) = (Currency.wrap(address(token)), Currency.wrap(address(usd)));
            (num, den) = (149_730_000, 1e18);
            (inv0, inv1) = (6.68e18, 1000e6);
        } else {
            (c0, c1) = (Currency.wrap(address(usd)), Currency.wrap(address(token)));
            (num, den) = (1e18, 149_730_000);
            (inv0, inv1) = (1000e6, 6.68e18);
        }
        sqrtBase = uint160(FixedPointMathLib.sqrt(FullMath.mulDiv(num, 1 << 192, den)));
        baseTick = TickMath.getTickAtSqrtPrice(sqrtBase);

        hook = FadeHook(address(uint160(0x4444) << 144 | HOOK_FLAGS));
        // hook constructor asks its deployer for the params, here that's this test
        deployCodeTo("FadeHook.sol:FadeHook", address(hook));
        liq = new FadeLiquidity(manager, hook, OWNER);

        vm.startPrank(OWNER);
        hook.setLiquidityManager(address(liq), true);
        hook.setParams(0, hook.MAX_FEE(), 5, UPDATER0);
        hook.setFeed(c0, c1, _feed(sqrtBase));
        liq.setKeeper(KEEPER, true);
        liq.setEmergency(EMERGENCY);

        sellKey = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 1, IHooks(address(hook)));
        buyKey = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 2, IHooks(address(hook)));
        sellLower = baseTick - PARK_TICKS;
        buyUpper = ((baseTick + PARK_TICKS) / 2) * 2;
        liq.addPool(sellKey, TickMath.getSqrtPriceAtTick(sellLower));
        liq.addPool(buyKey, TickMath.getSqrtPriceAtTick(buyUpper));
        vm.stopPrank();

        _mint(c0, address(liq), uint256(inv0) * 10);
        _mint(c1, address(liq), uint256(inv1) * 10);
        _mint(c0, TAKER, uint256(inv0) * 1000);
        _mint(c1, TAKER, uint256(inv1) * 1000);
        _mint(c0, STRANGER, uint256(inv0) * 1000);
        _mint(c1, STRANGER, uint256(inv1) * 1000);
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(i == 0 ? TAKER : STRANGER);
            token.approve(address(router), type(uint256).max);
            usd.approve(address(router), type(uint256).max);
            vm.stopPrank();
        }

        _setQuote(0, 39);
        _place();
    }

    // IFadeDeployer callback
    function parameters() external view returns (IPoolManager, address) {
        return (manager, OWNER);
    }

    function _feed(uint160 sqrtBaseX96) internal pure returns (FadeHook.Feed memory) {
        return FadeHook.Feed({sqrtBaseX96: sqrtBaseX96, word: 0, shift: 0});
    }

    function _mint(Currency currency, address to, uint256 amount) internal {
        MockERC20(Currency.unwrap(currency)).mint(to, amount);
    }

    function _balance(Currency currency, address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(currency)).balanceOf(who);
    }

    function _word0(int256 midOffset, uint256 spreadSteps) internal pure returns (uint256) {
        return uint256(MID_ZERO + midOffset) | (spreadSteps << 14);
    }

    function _update(address updater, bytes memory payload) internal returns (bool ok) {
        vm.prank(updater);
        (ok,) = address(hook).call(payload);
    }

    // mid = base * (1 + midOffset * 0.1 bp), half spread = spreadSteps * 0.1 bp
    function _setQuote(int256 midOffset, uint256 spreadSteps) internal {
        assertTrue(_update(UPDATER0, abi.encodePacked(uint8(0), bytes32(_word0(midOffset, spreadSteps)))));
    }

    // default single-tick positions, pool price just inside the range
    function _place() internal {
        FadeLiquidity.Move[] memory moves = new FadeLiquidity.Move[](2);
        moves[0] = _sellMove(inv0);
        moves[1] = _buyMove(inv1);
        vm.prank(KEEPER);
        liq.rebalance(moves);
    }

    function _sellMove(uint128 amount0) internal view returns (FadeLiquidity.Move memory) {
        return FadeLiquidity.Move({
            pool: SELL_POOL, tickLower: sellLower, tickUpper: sellLower + 1, amount0: amount0, amount1: 0
        });
    }

    function _buyMove(uint128 amount1) internal view returns (FadeLiquidity.Move memory) {
        return FadeLiquidity.Move({
            pool: BUY_POOL, tickLower: buyUpper - 2, tickUpper: buyUpper, amount0: 0, amount1: amount1
        });
    }

    function _targets() internal view returns (uint256 bid, uint256 ask) {
        (, bid, ask,) = hook.targets(c0, c1);
    }

    function _swap(address who, PoolKey memory key, bool zeroForOne, int256 amountSpecified, uint160 limit)
        internal
        returns (BalanceDelta delta)
    {
        vm.prank(who);
        delta = router.swap(key, SwapParams(zeroForOne, amountSpecified, limit));
    }

    // buy currency0 with exact currency1 in
    function _buy0(PoolKey memory key, uint256 amount1In) internal returns (uint256 paid1, uint256 got0) {
        BalanceDelta delta = _swap(TAKER, key, false, -int256(amount1In), TickMath.MAX_SQRT_PRICE - 1);
        return (uint256(uint128(-delta.amount1())), uint256(uint128(delta.amount0())));
    }

    // sell exact currency0
    function _sell0(PoolKey memory key, uint256 amount0In) internal returns (uint256 paid0, uint256 got1) {
        BalanceDelta delta = _swap(TAKER, key, true, -int256(amount0In), TickMath.MIN_SQRT_PRICE + 1);
        return (uint256(uint128(-delta.amount0())), uint256(uint128(delta.amount1())));
    }

    // executed price relative to the base price (1e18 = base)
    function _rel(uint256 amount1, uint256 amount0) internal view returns (uint256) {
        return FullMath.mulDiv(amount1 * den, ONE, amount0 * num);
    }

    // bought currency0: price paid must be >= ask
    function _assertAtOrAboveAsk(uint256 paid1, uint256 got0, uint256 ask) internal view {
        if (got0 == 0) return;
        assertGe(paid1 * den * ONE, ask * got0 * num, "bought below ask");
    }

    // sold currency0: price received must be <= bid
    function _assertAtOrBelowBid(uint256 paid0, uint256 got1, uint256 bid) internal view {
        if (got1 == 0) return;
        assertLe(got1 * den * ONE, bid * paid0 * num, "sold above bid");
    }

    function _sqrtPrice(PoolKey memory key) internal view returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,) = manager.getSlot0(key.toId());
    }
}
