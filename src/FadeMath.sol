// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Fixed-point helpers shared by the hook and the liquidity contract.
library FadeMath {
    uint256 internal constant ONE = 1e18;

    /// @dev Fees are in hundredths of a bip (see Uniswap v4).
    uint256 internal constant PIPS = 1e6;
    /// @dev Cap on the sqrt ratio so that squaring cannot overflow.
    uint256 private constant Q_MAX = 1 << 127;

    /// @notice price(sqrtP) / price(sqrtBase), scaled by 1e18. `sqrtBase` must be non-zero.
    function ratio(uint160 sqrtP, uint160 sqrtBase, bool roundUp) internal pure returns (uint256 r) {
        unchecked {
            uint256 num = uint256(sqrtP) * ONE;
            uint256 q = num / sqrtBase;
            if (roundUp && num % sqrtBase != 0) q++;
            if (q > Q_MAX) q = Q_MAX;
            uint256 sq = q * q;
            r = sq / ONE;
            if (roundUp && sq % ONE != 0) r++;
        }
    }
}
