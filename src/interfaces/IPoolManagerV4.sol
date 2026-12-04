// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Same ABI as Uniswap v4 PoolKey; address(0) is native ETH.
struct PoolKeyV4 {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// @notice Same ABI as Uniswap v4 SwapParams.
struct SwapParamsV4 {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

/// @notice The Uniswap v4 PoolManager calls the Mortise fee contracts use.
interface IPoolManagerV4 {
    function unlock(bytes calldata data) external returns (bytes memory);
    /// @return delta amount0 in the upper 128 bits, amount1 in the lower; negative is owed to the pool.
    function swap(PoolKeyV4 memory key, SwapParamsV4 memory params, bytes calldata hookData)
        external
        returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

/// @dev Price limits one step inside Uniswap v4's TickMath bounds, so a swap is never stopped by price.
uint160 constant MIN_SQRT_PRICE_LIMIT = 4295128740;
uint160 constant MAX_SQRT_PRICE_LIMIT = 1461446703485210103287273052203988822378723970341;

/// @dev Splits a v4 BalanceDelta into its two signed amounts (sign-extended halves, as v4's BalanceDelta does).
function deltaAmounts(int256 delta) pure returns (int256 amount0, int256 amount1) {
    assembly {
        amount0 := sar(128, delta)
        amount1 := signextend(15, delta)
    }
}
