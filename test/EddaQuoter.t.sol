// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {IV4Quoter} from "v4-periphery/src/interfaces/IV4Quoter.sol";
import {V4Quoter} from "v4-periphery/src/lens/V4Quoter.sol";

import {EddaBase} from "./EddaBase.sol";

// Uniswap's quoter must return what the swap then delivers
contract EddaQuoterTest is EddaBase {
    V4Quoter internal quoter;

    function _tokenIsCurrency0() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        quoter = new V4Quoter(manager);
    }

    function test_quoter_matchesTheSwap() public {
        (uint256 quotedOut, uint256 gasEstimate) =
            quoter.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(sellKey, false, inv1 / 2, ""));
        emit log_named_uint("quoter gas estimate, buy inside the tick", gasEstimate);
        (, uint256 got0) = _buy0(sellKey, inv1 / 2);
        assertEq(quotedOut, got0);

        (quotedOut,) = quoter.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(buyKey, true, inv0 / 2, ""));
        (, uint256 got1) = _sell0(buyKey, inv0 / 2);
        assertEq(quotedOut, got1);

        (uint256 quotedIn,) =
            quoter.quoteExactOutputSingle(IV4Quoter.QuoteExactSingleParams(sellKey, false, inv0 / 8, ""));
        BalanceDelta delta = _swap(TAKER, sellKey, false, int256(uint256(inv0 / 8)), TickMath.MAX_SQRT_PRICE - 1);
        assertEq(quotedIn, uint256(uint128(-delta.amount1())));
    }

    function test_quoter_staleQuote() public {
        (uint256 fresh,) = quoter.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(sellKey, false, inv1 / 2, ""));
        vm.warp(vm.getBlockTimestamp() + 60);
        (uint256 stale,) = quoter.quoteExactInputSingle(IV4Quoter.QuoteExactSingleParams(sellKey, false, inv1 / 2, ""));
        assertLt(stale, fresh * 96 / 100, "stale quote is clearly worse, not a revert");
        assertGt(stale, 0);
    }
}
