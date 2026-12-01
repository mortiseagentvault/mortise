// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as PonsV2LaunchFactory.getLaunchedToken's return value.
struct PonsLaunch {
    address token;
    address curve;
    address deployer;
    address creatorFeeRecipient;
    address pairToken;
    uint256 graduationThreshold;
    uint24 poolFee;
    int24 tickSpacing;
    uint16 creatorTaxBps;
    bool buybackEnabled;
    uint8 phase;
    uint256 sweptQuote;
    uint256 sweptTokens;
    uint256 sweptAt;
    bool exists;
}

interface IPonsV2Factory {
    function getLaunchedToken(address token) external view returns (PonsLaunch memory);
}

/// @notice Same ABI as PonsV2BondingCurve's buy and sell.
interface IPonsV2Curve {
    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient) external payable returns (uint256);
    function sell(uint256 tokensIn, uint256 minQuoteOut, address recipient) external returns (uint256);
}

/// @title PonsV2Trader
/// @notice A fixed entry point for Pons V2 bonding curves, which live at one address per token. It looks up the
/// curve in the Pons V2 factory, pays it, and sends what it buys or sells straight to the caller. It holds
/// nothing between calls: a curve refund is passed back to the caller in the same call.
contract PonsV2Trader is ReentrancyGuardTransient {
    address public constant FACTORY = 0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e;

    error NotLaunched(address token);
    error WrongValue();

    receive() external payable {}

    /// @notice Buys `token` on its curve for `quoteIn` of the launch's pair token (ETH when the pair is
    /// address(0)); the tokens go to the caller.
    function buy(address token, uint256 quoteIn, uint256 minTokensOut)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        PonsLaunch memory l = _launch(token);
        if (l.pairToken == address(0)) {
            if (msg.value != quoteIn) revert WrongValue();
            // The curve comes from the Pons V2 factory, not from the caller.
            // forge-lint: disable-next-line(arbitrary-send-eth)
            tokensOut = IPonsV2Curve(l.curve).buy{value: quoteIn}(quoteIn, minTokensOut, msg.sender);
            uint256 refund = address(this).balance;
            if (refund != 0) SafeTransferLib.safeTransferETH(msg.sender, refund);
        } else {
            if (msg.value != 0) revert WrongValue();
            SafeTransferLib.safeTransferFrom(l.pairToken, msg.sender, address(this), quoteIn);
            SafeTransferLib.safeApprove(l.pairToken, l.curve, quoteIn);
            tokensOut = IPonsV2Curve(l.curve).buy(quoteIn, minTokensOut, msg.sender);
            SafeTransferLib.safeApprove(l.pairToken, l.curve, 0);
            uint256 refund = SafeTransferLib.balanceOf(l.pairToken, address(this));
            if (refund != 0) SafeTransferLib.safeTransfer(l.pairToken, msg.sender, refund);
        }
    }

    /// @notice Sells `tokensIn` of `token` on its curve; the pair token (or ETH) goes to the caller, and any tokens
    /// the curve did not take are returned to it.
    function sell(address token, uint256 tokensIn, uint256 minQuoteOut)
        external
        nonReentrant
        returns (uint256 quoteOut)
    {
        PonsLaunch memory l = _launch(token);
        SafeTransferLib.safeTransferFrom(token, msg.sender, address(this), tokensIn);
        SafeTransferLib.safeApprove(token, l.curve, tokensIn);
        quoteOut = IPonsV2Curve(l.curve).sell(tokensIn, minQuoteOut, msg.sender);
        SafeTransferLib.safeApprove(token, l.curve, 0);
        uint256 unsold = SafeTransferLib.balanceOf(token, address(this));
        if (unsold != 0) SafeTransferLib.safeTransfer(token, msg.sender, unsold);
    }

    function _launch(address token) private view returns (PonsLaunch memory l) {
        l = IPonsV2Factory(FACTORY).getLaunchedToken(token);
        if (!l.exists || l.token != token || l.curve == address(0)) revert NotLaunched(token);
    }

    /// @dev Robinhood Chain supports TSTORE (checked 29 Nov 2026), so the guard uses transient storage.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}

interface IMinRatePons {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title PonsV2Adapter
/// @notice Buys and sells Pons V2 tokens on their bonding curve through PonsV2Trader. Only tokens the Pons V2
/// factory launched are accepted, the output always goes to the vault, the input approval is exact and spent
/// in the same call, and the minimum output is never below the floor the vault set in the Gate. After a
/// token graduates its curve refuses trades; it is then traded on Uniswap v4 with UniswapV4Adapter.
/// @dev Action data: abi.encode(bool isBuy, address token, uint256 amountIn, uint256 minOut). The market is
/// the token's curve address.
contract PonsV2Adapter is IMortiseAdapter {
    address public immutable GATE;
    address public immutable TRADER;

    error ZeroAddress();
    error ZeroAmount();

    constructor(address gate, address trader) {
        if (gate == address(0) || trader == address(0)) revert ZeroAddress();
        GATE = gate;
        TRADER = trader;
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(TRADER, PonsV2Trader.buy.selector);
        r[1] = CallRule(TRADER, PonsV2Trader.sell.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (bool isBuy, address token, uint256 amountIn, uint256 minOut) =
            abi.decode(data, (bool, address, uint256, uint256));
        if (amountIn == 0) revert ZeroAmount();
        PonsLaunch memory l = IPonsV2Factory(PonsV2Trader(payable(TRADER)).FACTORY()).getLaunchedToken(token);
        if (!l.exists || l.token != token || l.curve == address(0)) revert PonsV2Trader.NotLaunched(token);

        address tokenIn = isBuy ? l.pairToken : token;
        address tokenOut = isBuy ? token : l.pairToken;
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, IMinRatePons(GATE).minRate(vault, tokenIn, tokenOut), 1e36);
        if (floor > minOut) minOut = floor;

        bytes memory call = isBuy
            ? abi.encodeCall(PonsV2Trader.buy, (token, amountIn, minOut))
            : abi.encodeCall(PonsV2Trader.sell, (token, amountIn, minOut));
        if (tokenIn == address(0)) {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(TRADER, amountIn, call);
        } else {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (TRADER, amountIn)));
            p.calls[1] = Execution(TRADER, 0, call);
        }
        p.market = bytes32(uint256(uint160(l.curve)));
        p.tokens = new address[](2);
        p.tokens[0] = tokenIn;
        p.tokens[1] = tokenOut;
        p.isSwap = true;
        p.swapIn = tokenIn;
        p.swapOut = tokenOut;
    }
}
