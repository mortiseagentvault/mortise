// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";
import {OneInchSwapDescription, IOneInchRouter, IMinRateOneInch} from "./OneInchAdapter.sol";

/// @title OneInchAdapterV2
/// @notice Swaps through the 1inch AggregationRouterV6 with swap() calldata from the 1inch Swap API. In swap() the
/// router pays the output, at least minReturnAmount, from its own balance after the executor runs, so tokens that reach
/// the vault from anywhere else during the call do not count as output. The adapter reads the calldata before the vault
/// signs anything: the output must go to the vault, the router must take exactly the declared amount, Permit2 and
/// partial fills are refused, and the pair must have a floor in the Gate, which minReturnAmount must reach. The unoswap
/// family is not accepted: there the router trusts the pools named in the calldata to pay, so a pool of the agent's own
/// could pay nothing. A single-pool Uniswap V2 trade goes through the Uniswap V2 adapter instead.
/// @dev Action data: abi.encode(address tokenOut, uint256 ethIn, bytes routerCalldata), as for OneInchAdapter.
/// tokenOut is the token the vault receives (address(0) for ETH) and must match the description; ethIn is the ETH
/// sent with the call, the amount for an ETH input and 0 for an ERC-20 input. The market is
/// keccak256(abi.encode(tokenIn, tokenOut)) with address(0) for ETH, so the vault lists the pairs it lets the agent
/// trade here.
contract OneInchAdapterV2 is IMortiseAdapter {
    address public constant ROUTER = 0x5A705DE8982235a7fa45bB83dCaCf03a211389C7;
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    // SwapDescription flags of AggregationRouterV6.
    uint256 private constant PARTIAL_FILL = 1 << 0;
    uint256 private constant REQUIRES_EXTRA_ETH = 1 << 1;
    uint256 private constant USE_PERMIT2 = 1 << 2;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error BadLayout();
    error NotSwap(bytes4 selector);
    error WrongReceiver(address receiver);
    error WrongTokenOut(address declared, address inCalldata);
    error WrongEthAmount(uint256 declared, uint256 needed);
    error UnsupportedFlags(uint256 flags);
    error UnpricedPair(address tokenIn, address tokenOut);
    error MinReturnBelowFloor(uint256 minReturn, uint256 floor);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(ROUTER, IOneInchRouter.swap.selector);
        r[1] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        if (data.length < 128) revert BadLayout();
        (address tokenOut, uint256 ethIn) = abi.decode(data[:64], (address, uint256));
        bytes calldata call = _routerCall(data);
        // Only the first four bytes, the selector, are wanted here.
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 sel = bytes4(call);
        if (sel != IOneInchRouter.swap.selector) revert NotSwap(sel);
        (, OneInchSwapDescription memory d,) = abi.decode(call[4:], (address, OneInchSwapDescription, bytes));
        if (d.flags & (PARTIAL_FILL | REQUIRES_EXTRA_ETH | USE_PERMIT2) != 0) revert UnsupportedFlags(d.flags);
        address tokenIn = d.srcToken == NATIVE ? address(0) : d.srcToken;
        address dst = d.dstToken == NATIVE ? address(0) : d.dstToken;
        if (dst != tokenOut) revert WrongTokenOut(tokenOut, dst);
        // A zero dstReceiver makes the router pay the caller, which is the vault.
        address receiver = d.dstReceiver == address(0) ? vault : d.dstReceiver;
        if (receiver != vault) revert WrongReceiver(receiver);
        if (d.amount == 0) revert ZeroAmount();
        uint256 needed = tokenIn == address(0) ? d.amount : 0;
        if (ethIn != needed) revert WrongEthAmount(ethIn, needed);
        if (tokenIn == tokenOut) revert SameToken();
        _checkFloor(vault, tokenIn, tokenOut, d.amount, d.minReturnAmount);

        p.market = keccak256(abi.encode(tokenIn, tokenOut));
        if (tokenIn == address(0)) {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(ROUTER, d.amount, call);
        } else {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (ROUTER, d.amount)));
            p.calls[1] = Execution(ROUTER, 0, call);
        }
        p.tokens = new address[](2);
        p.tokens[0] = tokenIn;
        p.tokens[1] = tokenOut;
        p.isSwap = true;
        p.swapIn = tokenIn;
        p.swapOut = tokenOut;
    }

    /// @dev The bytes argument of abi.encode(address, uint256, bytes): offset word 0x60, then length, then data.
    function _routerCall(bytes calldata data) private pure returns (bytes calldata call) {
        if (uint256(bytes32(data[64:96])) != 0x60) revert BadLayout();
        uint256 len = uint256(bytes32(data[96:128]));
        call = data[128:128 + len];
    }

    /// @dev The route is picked off-chain, so an unpriced pair would let any route through. The router enforces
    /// minReturnAmount on its own payout, and the Gate checks the floor again on the balances the vault ends with.
    function _checkFloor(address vault, address tokenIn, address tokenOut, uint256 amountIn, uint256 minReturn)
        private
        view
    {
        uint256 rate = IMinRateOneInch(GATE).minRate(vault, tokenIn, tokenOut);
        if (rate == 0) revert UnpricedPair(tokenIn, tokenOut);
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, rate, 1e36);
        if (minReturn < floor) revert MinReturnBelowFloor(minReturn, floor);
    }
}
