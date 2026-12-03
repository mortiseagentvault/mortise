// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as the 1inch AggregationRouterV6 SwapDescription.
struct OneInchSwapDescription {
    address srcToken;
    address dstToken;
    address srcReceiver;
    address dstReceiver;
    uint256 amount;
    uint256 minReturnAmount;
    uint256 flags;
}

/// @notice The AggregationRouterV6 entry points this adapter accepts. Address-typed arguments of the router are
/// uint256 words: the low 160 bits are the address, the high bits carry protocol flags.
interface IOneInchRouter {
    function swap(address executor, OneInchSwapDescription calldata desc, bytes calldata data)
        external
        payable
        returns (uint256 returnAmount, uint256 spentAmount);
    function unoswap(uint256 token, uint256 amount, uint256 minReturn, uint256 dex) external returns (uint256);
    function unoswap2(uint256 token, uint256 amount, uint256 minReturn, uint256 dex, uint256 dex2)
        external
        returns (uint256);
    function unoswap3(uint256 token, uint256 amount, uint256 minReturn, uint256 dex, uint256 dex2, uint256 dex3)
        external
        returns (uint256);
    function unoswapTo(uint256 to, uint256 token, uint256 amount, uint256 minReturn, uint256 dex)
        external
        returns (uint256);
    function unoswapTo2(uint256 to, uint256 token, uint256 amount, uint256 minReturn, uint256 dex, uint256 dex2)
        external
        returns (uint256);
    function unoswapTo3(
        uint256 to,
        uint256 token,
        uint256 amount,
        uint256 minReturn,
        uint256 dex,
        uint256 dex2,
        uint256 dex3
    ) external returns (uint256);
    function ethUnoswap(uint256 minReturn, uint256 dex) external payable returns (uint256);
    function ethUnoswap2(uint256 minReturn, uint256 dex, uint256 dex2) external payable returns (uint256);
    function ethUnoswap3(uint256 minReturn, uint256 dex, uint256 dex2, uint256 dex3) external payable returns (uint256);
    function ethUnoswapTo(uint256 to, uint256 minReturn, uint256 dex) external payable returns (uint256);
    function ethUnoswapTo2(uint256 to, uint256 minReturn, uint256 dex, uint256 dex2) external payable returns (uint256);
    function ethUnoswapTo3(uint256 to, uint256 minReturn, uint256 dex, uint256 dex2, uint256 dex3)
        external
        payable
        returns (uint256);
}

interface IMinRateOneInch {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title OneInchAdapter
/// @notice Swaps through the 1inch AggregationRouterV6 with calldata from the 1inch Swap API: swap() and the
/// unoswap family. The adapter reads the calldata before the vault signs anything: the output must go to the vault,
/// the router must take exactly the declared amount, Permit2 and partial fills are refused, and the pair must have
/// a floor in the Gate. The route is chosen off-chain, so the floor, not the route, is what bounds the price.
/// @dev Action data: abi.encode(address tokenOut, uint256 ethIn, bytes routerCalldata). tokenOut is the token the
/// vault receives (address(0) for ETH): unoswap calldata does not name it, and the Gate's balance check reverts
/// the action if it is wrong. ethIn is the ETH sent with the call, 0 for an ERC-20 input. The market is
/// keccak256(abi.encode(tokenIn, tokenOut)) with address(0) for ETH, so the vault lists the pairs it lets the agent
/// trade here.
contract OneInchAdapter is IMortiseAdapter {
    address public constant ROUTER = 0x5A705DE8982235a7fa45bB83dCaCf03a211389C7;
    address private constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    // SwapDescription flags of AggregationRouterV6.
    uint256 private constant PARTIAL_FILL = 1 << 0;
    uint256 private constant REQUIRES_EXTRA_ETH = 1 << 1;
    uint256 private constant USE_PERMIT2 = 1 << 2;
    // Unoswap dex word (ProtocolLib): protocol in the top 3 bits, then flags. The router on this chain has no
    // Permit2, and its v3 path checks pools against the Ethereum mainnet factory, so no real pool here passes.
    uint256 private constant DEX_PROTOCOL_OFFSET = 253;
    uint256 private constant DEX_PROTOCOL_UNISWAP_V3 = 1;
    uint256 private constant DEX_NOT_WRAP_WETH = 1 << 251;
    uint256 private constant DEX_USE_PERMIT2 = 1 << 250;

    address public immutable GATE;

    /// @dev What the router calldata commits the vault to.
    struct Trade {
        address tokenIn;
        uint256 amountIn;
        uint256 minReturn;
        address receiver;
    }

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
        bytes4[13] memory s = _selectors();
        r = new CallRule[](14);
        for (uint256 i; i < 13; ++i) {
            r[i] = CallRule(ROUTER, s[i]);
        }
        r[13] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        if (data.length < 128) revert BadLayout();
        (address tokenOut, uint256 ethIn) = abi.decode(data[:64], (address, uint256));
        bytes calldata call = _routerCall(data);
        Trade memory t = _trade(call, ethIn, tokenOut);
        // Paths without an explicit receiver pay the caller, which is the vault.
        if (t.receiver == address(0)) t.receiver = vault;
        if (t.receiver != vault) revert WrongReceiver(t.receiver);
        if (t.amountIn == 0) revert ZeroAmount();
        uint256 needed = t.tokenIn == address(0) ? t.amountIn : 0;
        if (ethIn != needed) revert WrongEthAmount(ethIn, needed);
        if (t.tokenIn == tokenOut) revert SameToken();
        _checkFloor(vault, t.tokenIn, tokenOut, t.amountIn, t.minReturn);

        p.market = keccak256(abi.encode(t.tokenIn, tokenOut));
        if (t.tokenIn == address(0)) {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(ROUTER, t.amountIn, call);
        } else {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(t.tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (ROUTER, t.amountIn)));
            p.calls[1] = Execution(ROUTER, 0, call);
        }
        p.tokens = new address[](2);
        p.tokens[0] = t.tokenIn;
        p.tokens[1] = tokenOut;
        p.isSwap = true;
        p.swapIn = t.tokenIn;
        p.swapOut = tokenOut;
    }

    /// @dev The bytes argument of abi.encode(address, uint256, bytes): offset word 0x60, then length, then data.
    function _routerCall(bytes calldata data) private pure returns (bytes calldata call) {
        if (uint256(bytes32(data[64:96])) != 0x60) revert BadLayout();
        uint256 len = uint256(bytes32(data[96:128]));
        call = data[128:128 + len];
    }

    function _trade(bytes calldata call, uint256 ethIn, address tokenOut) private pure returns (Trade memory) {
        // Only the first four bytes, the selector, are wanted here.
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes4 sel = bytes4(call);
        if (sel == IOneInchRouter.swap.selector) return _generic(call, tokenOut);
        // unoswap(token, amount, minReturn, dex...) and unoswapTo(to, token, amount, minReturn, dex...).
        if (sel == IOneInchRouter.unoswap.selector) return _uno(call, false, 1);
        if (sel == IOneInchRouter.unoswap2.selector) return _uno(call, false, 2);
        if (sel == IOneInchRouter.unoswap3.selector) return _uno(call, false, 3);
        if (sel == IOneInchRouter.unoswapTo.selector) return _uno(call, true, 1);
        if (sel == IOneInchRouter.unoswapTo2.selector) return _uno(call, true, 2);
        if (sel == IOneInchRouter.unoswapTo3.selector) return _uno(call, true, 3);
        // ethUnoswap(minReturn, dex...) and ethUnoswapTo(to, minReturn, dex...): the input is the call value.
        if (sel == IOneInchRouter.ethUnoswap.selector) return _ethUno(call, ethIn, false, 1);
        if (sel == IOneInchRouter.ethUnoswap2.selector) return _ethUno(call, ethIn, false, 2);
        if (sel == IOneInchRouter.ethUnoswap3.selector) return _ethUno(call, ethIn, false, 3);
        if (sel == IOneInchRouter.ethUnoswapTo.selector) return _ethUno(call, ethIn, true, 1);
        if (sel == IOneInchRouter.ethUnoswapTo2.selector) return _ethUno(call, ethIn, true, 2);
        if (sel == IOneInchRouter.ethUnoswapTo3.selector) return _ethUno(call, ethIn, true, 3);
        revert NotSwap(sel);
    }

    /// @dev swap(executor, desc, data): the description is a static tuple, read straight from the calldata. A zero
    /// dstReceiver makes the router pay the caller.
    function _generic(bytes calldata call, address tokenOut) private pure returns (Trade memory t) {
        (, OneInchSwapDescription memory d,) = abi.decode(call[4:], (address, OneInchSwapDescription, bytes));
        if (d.flags & (PARTIAL_FILL | REQUIRES_EXTRA_ETH | USE_PERMIT2) != 0) revert UnsupportedFlags(d.flags);
        address dst = d.dstToken == NATIVE ? address(0) : d.dstToken;
        if (dst != tokenOut) revert WrongTokenOut(tokenOut, dst);
        t.tokenIn = d.srcToken == NATIVE ? address(0) : d.srcToken;
        t.amountIn = d.amount;
        t.minReturn = d.minReturnAmount;
        t.receiver = d.dstReceiver; // zero: the router pays the caller
    }

    function _uno(bytes calldata call, bool to, uint256 hops) private pure returns (Trade memory t) {
        uint256 first = to ? 1 : 0;
        // A `to` of zero would burn the output; _nonZero makes it fail the receiver check.
        t.receiver = to ? _nonZero(_addr(_word(call, 0))) : address(0);
        t.tokenIn = _addr(_word(call, first));
        t.amountIn = _word(call, first + 1);
        t.minReturn = _word(call, first + 2);
        _checkDexes(call, first + 3, hops);
    }

    function _ethUno(bytes calldata call, uint256 ethIn, bool to, uint256 hops) private pure returns (Trade memory t) {
        uint256 first = to ? 1 : 0;
        t.receiver = to ? _nonZero(_addr(_word(call, 0))) : address(0);
        t.amountIn = ethIn;
        t.minReturn = _word(call, first);
        _checkDexes(call, first + 1, hops);
    }

    /// @dev Exact length, so no extra words ride along. No hop may pull through Permit2, skip wrapping ETH input
    /// (the router would pay from its own WETH and keep the vault's ETH) or use the v3 path, whose pool tokens are
    /// read from the pool rather than from the calldata.
    function _checkDexes(bytes calldata call, uint256 from, uint256 hops) private pure {
        if (call.length != 4 + 32 * (from + hops)) revert BadLayout();
        for (uint256 i = from; i < from + hops; ++i) {
            uint256 dex = _word(call, i);
            if (
                dex & (DEX_USE_PERMIT2 | DEX_NOT_WRAP_WETH) != 0
                    || dex >> DEX_PROTOCOL_OFFSET == DEX_PROTOCOL_UNISWAP_V3
            ) {
                revert UnsupportedFlags(dex);
            }
        }
    }

    /// @dev Maps a zero `to` to a receiver that can never be the vault.
    function _nonZero(address to) private pure returns (address) {
        return to == address(0) ? address(type(uint160).max) : to;
    }

    function _word(bytes calldata call, uint256 i) private pure returns (uint256) {
        return uint256(bytes32(call[4 + 32 * i:36 + 32 * i]));
    }

    /// @dev The router reads only the low 160 bits of an address word.
    function _addr(uint256 word) private pure returns (address) {
        // Truncating is the point: the high bits are router flags, not part of the address.
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(uint160(word));
    }

    /// @dev The route is picked off-chain, so an unpriced pair would let any route through. The Gate checks the
    /// floor again on the balances the vault actually ends with.
    function _checkFloor(address vault, address tokenIn, address tokenOut, uint256 amountIn, uint256 minReturn)
        private
        view
    {
        uint256 rate = IMinRateOneInch(GATE).minRate(vault, tokenIn, tokenOut);
        if (rate == 0) revert UnpricedPair(tokenIn, tokenOut);
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, rate, 1e36);
        if (minReturn < floor) revert MinReturnBelowFloor(minReturn, floor);
    }

    function _selectors() private pure returns (bytes4[13] memory) {
        return [
            IOneInchRouter.swap.selector,
            IOneInchRouter.unoswap.selector,
            IOneInchRouter.unoswap2.selector,
            IOneInchRouter.unoswap3.selector,
            IOneInchRouter.unoswapTo.selector,
            IOneInchRouter.unoswapTo2.selector,
            IOneInchRouter.unoswapTo3.selector,
            IOneInchRouter.ethUnoswap.selector,
            IOneInchRouter.ethUnoswap2.selector,
            IOneInchRouter.ethUnoswap3.selector,
            IOneInchRouter.ethUnoswapTo.selector,
            IOneInchRouter.ethUnoswapTo2.selector,
            IOneInchRouter.ethUnoswapTo3.selector
        ];
    }
}
