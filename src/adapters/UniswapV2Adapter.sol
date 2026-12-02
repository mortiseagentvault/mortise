// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve, IPermit2Approve} from "../interfaces/IApprovals.sol";

interface IUniversalRouterV2 {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address);
}

interface IMinRateV2 {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @notice Action data of UniswapV2Adapter; address(0) is ETH.
struct V2Swap {
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 amountOutMinimum;
}

/// @title UniswapV2Adapter
/// @notice Exact-input swaps on one Uniswap v2 pair through the Universal Router. ETH is wrapped and
/// unwrapped inside the router, the output always goes to the vault, the input approval is exact and spent
/// in the same call, and the minimum output is never below the floor the vault set in the Gate.
/// @dev Action data: abi.encode(V2Swap). The market is the pair address from the official factory.
contract UniswapV2Adapter is IMortiseAdapter {
    address public constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant FACTORY = 0x8bcEaA40B9AcdfAedF85AdF4FF01F5Ad6517937f;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    bytes1 private constant V2_SWAP_EXACT_IN = 0x08;
    bytes1 private constant WRAP_ETH = 0x0b;
    bytes1 private constant UNWRAP_WETH = 0x0c;
    address private constant ADDRESS_THIS = address(2);

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error NoPair();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(UNIVERSAL_ROUTER, IUniversalRouterV2.execute.selector);
        r[1] = CallRule(PERMIT2, IPermit2Approve.approve.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        V2Swap memory w = abi.decode(data, (V2Swap));
        if (w.amountIn == 0) revert ZeroAmount();
        address pair = IUniswapV2Factory(FACTORY).getPair(_weth(w.tokenIn), _weth(w.tokenOut));
        if (_weth(w.tokenIn) == _weth(w.tokenOut)) revert SameToken();
        if (pair == address(0)) revert NoPair();

        uint256 floor =
            FixedPointMathLib.mulDivUp(w.amountIn, IMinRateV2(GATE).minRate(vault, w.tokenIn, w.tokenOut), 1e36);
        uint256 minOut = floor > w.amountOutMinimum ? floor : w.amountOutMinimum;

        p.market = bytes32(uint256(uint160(pair)));
        p.calls = _calls(w.tokenIn, w.amountIn, _swapCall(vault, w, minOut));
        p.tokens = new address[](2);
        p.tokens[0] = w.tokenIn;
        p.tokens[1] = w.tokenOut;
        p.isSwap = true;
        p.swapIn = w.tokenIn;
        p.swapOut = w.tokenOut;
    }

    function _weth(address token) private pure returns (address) {
        return token == address(0) ? WETH : token;
    }

    /// @dev ETH in: WRAP_ETH into the router, swap paid by the router. ERC-20 in: swap paid by the vault
    /// through Permit2. ETH out: swap into the router, then UNWRAP_WETH of at least minOut to the vault.
    function _swapCall(address vault, V2Swap memory w, uint256 minOut) private view returns (bytes memory) {
        bool ethIn = w.tokenIn == address(0);
        bool ethOut = w.tokenOut == address(0);
        uint256 n = 1 + (ethIn ? 1 : 0) + (ethOut ? 1 : 0);
        bytes memory commands = new bytes(n);
        bytes[] memory inputs = new bytes[](n);
        address[] memory path = new address[](2);
        path[0] = _weth(w.tokenIn);
        path[1] = _weth(w.tokenOut);
        uint256 i = 0;
        if (ethIn) {
            commands[i] = WRAP_ETH;
            inputs[i++] = abi.encode(ADDRESS_THIS, w.amountIn);
        }
        commands[i] = V2_SWAP_EXACT_IN;
        // Universal Router 2.1 takes per-hop slippage limits last; none are set here, the floor covers the swap.
        inputs[i++] =
            abi.encode(ethOut ? ADDRESS_THIS : vault, w.amountIn, ethOut ? 0 : minOut, path, !ethIn, new uint256[](0));
        if (ethOut) {
            commands[i] = UNWRAP_WETH;
            inputs[i] = abi.encode(vault, minOut);
        }
        return abi.encodeCall(IUniversalRouterV2.execute, (commands, inputs, block.timestamp));
    }

    function _calls(address tokenIn, uint256 amountIn, bytes memory swap)
        private
        pure
        returns (Execution[] memory calls)
    {
        if (tokenIn == address(0)) {
            calls = new Execution[](1);
            calls[0] = Execution(UNIVERSAL_ROUTER, amountIn, swap);
            return calls;
        }
        calls = new Execution[](3);
        calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, amountIn)));
        calls[1] = Execution(
            PERMIT2,
            0,
            abi.encodeCall(IPermit2Approve.approve, (tokenIn, UNIVERSAL_ROUTER, SafeCastLib.toUint160(amountIn), 0))
        );
        calls[2] = Execution(UNIVERSAL_ROUTER, 0, swap);
    }
}
