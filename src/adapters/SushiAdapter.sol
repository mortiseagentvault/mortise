// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

interface IRedSnwapper {
    function snwap(
        address tokenIn,
        uint256 amountIn,
        address recipient,
        address tokenOut,
        uint256 amountOutMin,
        address executor,
        bytes calldata executorData
    ) external payable returns (uint256 amountOut);
}

interface IMinRateSushi {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title SushiAdapter
/// @notice Swaps through Sushi's RedSnwapper, the contract the Sushi Swap API routes through on Robinhood Chain,
/// with calldata from that API. The adapter reads the calldata before the vault signs anything: only snwap() is
/// accepted, the output must go to the vault, the amount must be explicit, and the pair must have a floor in the
/// Gate. The executor and the route are chosen off-chain, so the floor, not the route, is what bounds the price.
/// @dev Action data: the RedSnwapper calldata itself. The market is keccak256(abi.encode(tokenIn, tokenOut)) with
/// address(0) for ETH, so the vault lists the pairs it lets the agent trade here.
contract SushiAdapter is IMortiseAdapter {
    address public constant RED_SNWAPPER = 0x8E6fD69A77e88ee20Ba4B4fBd59DfCDA3EC0E98A;
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error NotSnwap(bytes4 selector);
    error WrongReceiver(address receiver);
    error UnpricedPair(address tokenIn, address tokenOut);
    error MinReturnBelowFloor(uint256 minReturn, uint256 floor);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(RED_SNWAPPER, IRedSnwapper.snwap.selector);
        r[1] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        // Only the first four bytes, the selector, are wanted here.
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 selector = bytes4(data);
        if (selector != IRedSnwapper.snwap.selector) revert NotSnwap(selector);
        (address srcToken, uint256 amountIn, address recipient, address dstToken, uint256 amountOutMin,,) =
            abi.decode(data[4:], (address, uint256, address, address, uint256, address, bytes));
        if (recipient != vault) revert WrongReceiver(recipient);
        // A zero amount makes RedSnwapper spend its own balance instead of the vault's.
        if (amountIn == 0) revert ZeroAmount();
        address tokenIn = srcToken == NATIVE ? address(0) : srcToken;
        address tokenOut = dstToken == NATIVE ? address(0) : dstToken;
        if (tokenIn == tokenOut) revert SameToken();
        _checkFloor(vault, tokenIn, tokenOut, amountIn, amountOutMin);

        p.market = keccak256(abi.encode(tokenIn, tokenOut));
        if (tokenIn == address(0)) {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(RED_SNWAPPER, amountIn, data);
        } else {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (RED_SNWAPPER, amountIn)));
            p.calls[1] = Execution(RED_SNWAPPER, 0, data);
        }
        p.tokens = new address[](2);
        p.tokens[0] = tokenIn;
        p.tokens[1] = tokenOut;
        p.isSwap = true;
        p.swapIn = tokenIn;
        p.swapOut = tokenOut;
    }

    /// @dev The route is picked off-chain, so an unpriced pair would let any route through. The Gate checks the
    /// floor again on the balances the vault actually ends with.
    function _checkFloor(address vault, address tokenIn, address tokenOut, uint256 amountIn, uint256 minReturn)
        private
        view
    {
        uint256 rate = IMinRateSushi(GATE).minRate(vault, tokenIn, tokenOut);
        if (rate == 0) revert UnpricedPair(tokenIn, tokenOut);
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, rate, 1e36);
        if (minReturn < floor) revert MinReturnBelowFloor(minReturn, floor);
    }
}
