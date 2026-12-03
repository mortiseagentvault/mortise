// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as the Pendle router v4 structs (pendle-core-v2-public, IPAllActionTypeV3 and IPLimitRouter).
struct PendleSwapData {
    uint8 swapType;
    address extRouter;
    bytes extCalldata;
    bool needScale;
}

struct PendleTokenInput {
    address tokenIn;
    uint256 netTokenIn;
    address tokenMintSy;
    address pendleSwap;
    PendleSwapData swapData;
}

struct PendleTokenOutput {
    address tokenOut;
    uint256 minTokenOut;
    address tokenRedeemSy;
    address pendleSwap;
    PendleSwapData swapData;
}

struct PendleOrder {
    uint256 salt;
    uint256 expiry;
    uint256 nonce;
    uint8 orderType;
    address token;
    address YT;
    address maker;
    address receiver;
    uint256 makingAmount;
    uint256 lnImpliedRate;
    uint256 failSafeRate;
    bytes permit;
}

struct PendleFillOrderParams {
    PendleOrder order;
    bytes signature;
    uint256 makingAmount;
}

struct PendleLimitOrderData {
    address limitRouter;
    uint256 epsSkipMarket;
    PendleFillOrderParams[] normalFills;
    PendleFillOrderParams[] flashFills;
    bytes optData;
}

interface IPendleRouter {
    function swapExactTokenForPtSimple(
        address receiver,
        address market,
        uint256 minPtOut,
        PendleTokenInput calldata input
    ) external payable returns (uint256, uint256, uint256);
    function swapExactPtForToken(
        address receiver,
        address market,
        uint256 exactPtIn,
        PendleTokenOutput calldata output,
        PendleLimitOrderData calldata limit
    ) external returns (uint256, uint256, uint256);
    function redeemPyToToken(address receiver, address YT, uint256 netPyIn, PendleTokenOutput calldata output)
        external
        returns (uint256, uint256);
}

interface IPendleMarket {
    function readTokens() external view returns (address sy, address pt, address yt);
    function isExpired() external view returns (bool);
}

interface IPendleMarketFactory {
    function isValidMarket(address market) external view returns (bool);
}

interface IGatePendle {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title PendleAdapter
/// @notice Fixed yield on Pendle: buys a market's PT with a token, sells it back before maturity, and redeems it
/// after maturity. Only markets of the official Pendle market factory, no aggregator swaps and no limit orders, the
/// PT and the tokens always go to the vault, approvals are exact, and every trade keeps the Gate's floor.
/// @dev Action data: abi.encode(Op op, address market, address token, uint256 amountIn, uint256 minOut): token is
/// what is paid in (Buy) or received (Sell, Redeem) and must be one the market's SY accepts directly. amountIn is
/// the token for Buy and the PT for Sell and Redeem. The market is the Pendle market address and must be listed
/// with setMarket: open markets never add one, since anyone can create a market on the official factory around an
/// SY of their own that keeps what it is paid.
contract PendleAdapter is IMortiseAdapter {
    enum Op {
        Buy,
        Sell,
        Redeem
    }

    address public constant ROUTER = 0x888888888889758F76e7103c6CbF23ABbF58F946;
    address public constant MARKET_FACTORY = 0x544BF81c855AE84c1e8b65d5E38770898D01EeE2;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotPendleMarket(address market);
    error NotListed(address market);
    error Expired(address market);
    error NotExpired(address market);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](4);
        r[0] = CallRule(ROUTER, IPendleRouter.swapExactTokenForPtSimple.selector);
        r[1] = CallRule(ROUTER, IPendleRouter.swapExactPtForToken.selector);
        r[2] = CallRule(ROUTER, IPendleRouter.redeemPyToToken.selector);
        // Any token the market's SY takes, and the PT; the market check below keeps them to real markets.
        r[3] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, address market, address token, uint256 amountIn, uint256 minOut) =
            abi.decode(data, (Op, address, address, uint256, uint256));
        if (market == address(0) || token == address(0)) revert ZeroAddress();
        if (amountIn == 0) revert ZeroAmount();
        if (!IPendleMarketFactory(MARKET_FACTORY).isValidMarket(market)) revert NotPendleMarket(market);
        if (!IGatePendle(GATE).isMarket(vault, address(this), bytes32(uint256(uint160(market))))) {
            revert NotListed(market);
        }
        // The SY is not needed: tokens go in and out of it through the router.
        // forge-lint: disable-next-line(unused-return)
        (, address pt, address yt) = IPendleMarket(market).readTokens();
        bool expired = IPendleMarket(market).isExpired();

        p.market = bytes32(uint256(uint160(market)));
        p.calls = new Execution[](2);
        if (op == Op.Buy) {
            if (expired) revert Expired(market);
            p.swapIn = token;
            p.swapOut = pt;
            minOut = _withFloor(vault, token, pt, amountIn, minOut);
            p.calls[0] = Execution(token, 0, abi.encodeCall(IERC20Approve.approve, (ROUTER, amountIn)));
            p.calls[1] = Execution(
                ROUTER,
                0,
                abi.encodeCall(
                    IPendleRouter.swapExactTokenForPtSimple,
                    (vault, market, minOut, PendleTokenInput(token, amountIn, token, address(0), _noSwap()))
                )
            );
        } else {
            p.swapIn = pt;
            p.swapOut = token;
            minOut = _withFloor(vault, pt, token, amountIn, minOut);
            PendleTokenOutput memory out = PendleTokenOutput(token, minOut, token, address(0), _noSwap());
            p.calls[0] = Execution(pt, 0, abi.encodeCall(IERC20Approve.approve, (ROUTER, amountIn)));
            if (op == Op.Sell) {
                if (expired) revert Expired(market);
                PendleLimitOrderData memory none;
                p.calls[1] = Execution(
                    ROUTER, 0, abi.encodeCall(IPendleRouter.swapExactPtForToken, (vault, market, amountIn, out, none))
                );
            } else {
                // After expiry the PT alone redeems; before it, redeeming would also need the YT.
                if (!expired) revert NotExpired(market);
                p.calls[1] =
                    Execution(ROUTER, 0, abi.encodeCall(IPendleRouter.redeemPyToToken, (vault, yt, amountIn, out)));
            }
        }
        p.tokens = new address[](2);
        p.tokens[0] = p.swapIn;
        p.tokens[1] = p.swapOut;
        p.isSwap = true;
    }

    /// @dev No aggregator: the token goes straight into or out of the SY.
    function _noSwap() private pure returns (PendleSwapData memory) {
        return PendleSwapData(0, address(0), "", false);
    }

    /// @dev The Gate's floor is the minimum tokenOut per 1e36 raw units of tokenIn.
    function _withFloor(address vault, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        private
        view
        returns (uint256)
    {
        uint256 floor = FixedPointMathLib.mulDivUp(amountIn, IGatePendle(GATE).minRate(vault, tokenIn, tokenOut), 1e36);
        return floor > minOut ? floor : minOut;
    }
}
