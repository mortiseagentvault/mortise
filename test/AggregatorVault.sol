// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SwapVault} from "./SwapVault.sol";
import {V2TestExecutor} from "./V2TestExecutor.sol";

/// @notice Base for aggregator adapter tests. The route inside an aggregator call is chosen off-chain by the
/// agent, so a test executor that trades on the real Uniswap v2 WETH/USDG pair stands in for it.
abstract contract AggregatorVault is SwapVault {
    address internal constant V2_WETH_USDG = 0x8803c117ccae7B5146297876c2A25DF135141C4d;
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    V2TestExecutor internal executor;
    address internal thief;

    /// @dev Aggregators need a priced pair, and their market is the pair in each direction.
    function _setUpAggregator(address adapter) internal {
        executor = new V2TestExecutor(V2_WETH_USDG);
        thief = makeAddr("thief");
        _setUpSwapAgent();
        _allow(adapter, _pair(ETH, USDG));
        _allow(adapter, _pair(USDG, ETH));
    }

    function _pair(address tokenIn, address tokenOut) internal pure returns (bytes32) {
        return keccak256(abi.encode(tokenIn, tokenOut));
    }
}
