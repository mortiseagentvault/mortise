// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as the Aero SwapRouter ExactInputSingleParams.
struct AeroExactInputSingleParams {
    address tokenIn;
    address tokenOut;
    int24 tickSpacing;
    address recipient;
    uint256 deadline;
    uint256 amountIn;
    uint256 amountOutMinimum;
    uint160 sqrtPriceLimitX96;
}

/// @notice Action data of AeroSlipstreamAdapter; address(0) is ETH.
struct AeroSwap {
    address tokenIn;
    address tokenOut;
    int24 tickSpacing;
    uint128 amountIn;
    uint128 amountOutMinimum;
}

interface IAeroSwapRouter {
    function exactInputSingle(AeroExactInputSingleParams calldata params) external payable returns (uint256);
    function multicall(bytes[] calldata data) external payable returns (bytes[] memory);
    function refundETH() external payable;
    function unwrapWETH9(uint256 amountMinimum, address recipient) external payable;
}

interface IAeroClFactory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IMinRateAero {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title AeroSlipstreamAdapter
/// @notice Exact-input single-pool swaps on Aero concentrated liquidity pools through the Aero SwapRouter. The
/// output always goes to the vault, the input approval is exact and spent in the same call, ETH the pool does not
/// take is refunded, and the minimum output is never below the floor the vault set in the Gate.
/// @dev Action data: abi.encode(AeroSwap). The market is the pool address from the Aero CL factory.
contract AeroSlipstreamAdapter is IMortiseAdapter {
    address public constant SWAP_ROUTER = 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;
    address public constant CL_FACTORY = 0xc63d7338c178e805c544B8f897066bD3BBcBE136;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error NoPool();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(SWAP_ROUTER, IAeroSwapRouter.exactInputSingle.selector);
        r[1] = CallRule(SWAP_ROUTER, IAeroSwapRouter.multicall.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        AeroSwap memory s = abi.decode(data, (AeroSwap));
        if (s.amountIn == 0) revert ZeroAmount();
        address poolIn = s.tokenIn == address(0) ? WETH : s.tokenIn;
        address poolOut = s.tokenOut == address(0) ? WETH : s.tokenOut;
        if (poolIn == poolOut) revert SameToken();
        address pool = IAeroClFactory(CL_FACTORY).getPool(poolIn, poolOut, s.tickSpacing);
        if (pool == address(0)) revert NoPool();
        uint128 minOut = _minOut(vault, s.tokenIn, s.tokenOut, s.amountIn, s.amountOutMinimum);

        p.market = bytes32(uint256(uint160(pool)));
        p.calls = _calls(vault, s, poolIn, poolOut, minOut);
        p.tokens = new address[](2);
        p.tokens[0] = s.tokenIn;
        p.tokens[1] = s.tokenOut;
        p.isSwap = true;
        p.swapIn = s.tokenIn;
        p.swapOut = s.tokenOut;
    }

    /// @dev The Gate's floor is the minimum tokenOut per 1e36 raw units of tokenIn.
    function _minOut(address vault, address tokenIn, address tokenOut, uint128 amountIn, uint128 amountOutMinimum)
        private
        view
        returns (uint128)
    {
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, IMinRateAero(GATE).minRate(vault, tokenIn, tokenOut), 1e36);
        return floor > amountOutMinimum ? SafeCastLib.toUint128(floor) : amountOutMinimum;
    }

    /// @dev ERC-20 in: an exact approve, then the swap (WETH in: refundETH, then the swap). ETH in: the router
    /// wraps the call value and refundETH returns what the pool did not take. ETH out: the router receives WETH
    /// and unwraps at least minOut to the vault. ETH and WETH share no pool, so ETH is never on both sides.
    function _calls(address vault, AeroSwap memory s, address poolIn, address poolOut, uint128 minOut)
        private
        view
        returns (Execution[] memory calls)
    {
        bool ethIn = s.tokenIn == address(0);
        bool ethOut = s.tokenOut == address(0);
        bytes memory swap = abi.encodeCall(
            IAeroSwapRouter.exactInputSingle,
            (AeroExactInputSingleParams(
                    poolIn,
                    poolOut,
                    s.tickSpacing,
                    ethOut ? SWAP_ROUTER : vault,
                    block.timestamp,
                    s.amountIn,
                    ethOut ? 0 : minOut,
                    0
                ))
        );
        bytes[] memory steps = new bytes[](2);
        if (ethIn || ethOut) {
            steps[0] = swap;
            steps[1] = ethIn
                ? abi.encodeCall(IAeroSwapRouter.refundETH, ())
                : abi.encodeCall(IAeroSwapRouter.unwrapWETH9, (uint256(minOut), vault));
            swap = abi.encodeCall(IAeroSwapRouter.multicall, (steps));
        } else if (s.tokenIn == WETH) {
            // The router pays a WETH input from its own ETH when it holds enough, which would leave the vault's
            // approval unspent. refundETH first empties it to the vault.
            steps[0] = abi.encodeCall(IAeroSwapRouter.refundETH, ());
            steps[1] = swap;
            swap = abi.encodeCall(IAeroSwapRouter.multicall, (steps));
        }
        if (ethIn) {
            calls = new Execution[](1);
            calls[0] = Execution(SWAP_ROUTER, s.amountIn, swap);
            return calls;
        }
        calls = new Execution[](2);
        calls[0] = Execution(s.tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (SWAP_ROUTER, s.amountIn)));
        calls[1] = Execution(SWAP_ROUTER, 0, swap);
    }
}
