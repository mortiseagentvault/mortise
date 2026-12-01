// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as the Flap Portal's ExactInputParams and swapExactInput.
struct FlapExactInput {
    address inputToken;
    address outputToken;
    uint256 inputAmount;
    uint256 minOutputAmount;
    bytes permitData;
}

interface IFlapPortal {
    function swapExactInput(FlapExactInput calldata params) external payable returns (uint256);
}

interface IMinRateFlap {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title FlapAdapter
/// @notice Buys and sells Flap tokens through the Flap Portal, on the bonding curve or, after graduation, on
/// the DEX the Portal routes to. The Portal pays the caller, so the output always goes to the vault; the input
/// approval is exact and spent in the same call, and the minimum output is never below the Gate's floor.
/// @dev The Portal is an upgradeable proxy run by the Flap team, so trades through it trust that team; the
/// Gate's caps, floors and approval checks bound each trade. Action data: abi.encode(address tokenIn,
/// address tokenOut, uint256 amountIn, uint256 minOut); address(0) is ETH. The market is the hash of the
/// pair, lower address first.
contract FlapAdapter is IMortiseAdapter {
    address public constant PORTAL = 0x26605f322f7fF986f381bB9A6e3f5DAb0bEaEb09;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(PORTAL, IFlapPortal.swapExactInput.selector);
        r[1] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut) =
            abi.decode(data, (address, address, uint256, uint256));
        if (amountIn == 0) revert ZeroAmount();
        if (tokenIn == tokenOut) revert SameToken();
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, IMinRateFlap(GATE).minRate(vault, tokenIn, tokenOut), 1e18);
        if (floor > minOut) minOut = floor;

        bytes memory swap =
            abi.encodeCall(IFlapPortal.swapExactInput, (FlapExactInput(tokenIn, tokenOut, amountIn, minOut, "")));
        if (tokenIn == address(0)) {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(PORTAL, amountIn, swap);
        } else {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (PORTAL, amountIn)));
            p.calls[1] = Execution(PORTAL, 0, swap);
        }
        p.market =
            tokenIn < tokenOut ? keccak256(abi.encode(tokenIn, tokenOut)) : keccak256(abi.encode(tokenOut, tokenIn));
        p.tokens = new address[](2);
        p.tokens[0] = tokenIn;
        p.tokens[1] = tokenOut;
        p.isSwap = true;
        p.swapIn = tokenIn;
        p.swapOut = tokenOut;
    }
}
