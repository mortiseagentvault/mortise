// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as LayerZero OFT v2 SendParam and MessagingFee.
struct OftSendParam {
    uint32 dstEid;
    bytes32 to;
    uint256 amountLD;
    uint256 minAmountLD;
    bytes extraOptions;
    bytes composeMsg;
    bytes oftCmd;
}

struct OftMessagingFee {
    uint256 nativeFee;
    uint256 lzTokenFee;
}

interface IOft {
    function token() external view returns (address);
    function approvalRequired() external view returns (bool);
    function decimalConversionRate() external view returns (uint256);
    function quoteSend(OftSendParam calldata sendParam, bool payInLzToken)
        external
        view
        returns (OftMessagingFee memory);
    function send(OftSendParam calldata sendParam, OftMessagingFee calldata fee, address refundAddress)
        external
        payable
        returns (bytes32, uint64, uint256, uint256);
}

interface IGateMarketsOft {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title LayerZeroOftAdapter
/// @notice Sends one OFT (fixed at deployment; one adapter per OFT) from the vault through LayerZero to a route the
/// owner listed: destination endpoint id, recipient, the lowest amount received per amount sent and the highest
/// messaging fee per send. The fee is paid in ETH from the vault and any excess is refunded to it. No compose
/// message, no extra options, no OFT command. The OFT's owner controls its peers and messaging configuration, the
/// same issuer trust the token already carries.
/// @dev Action data: abi.encode(uint32 dstEid, bytes32 to, uint256 minRate, uint256 maxFee, uint256 amountLD,
/// uint256 minAmountLD). The market is routeOf(dstEid, to, minRate, maxFee) and must be listed with setMarket: open
/// markets never add a route.
/// minRate is the lowest raw amount received per 1e36 raw amount sent. The amount must carry no dust below the
/// OFT's shared decimals, so an approval is always spent in full. The token and ETH are declared tokens: the send
/// is charged to the actor's caps on both. Funds that leave the chain are outside the Gate.
contract LayerZeroOftAdapter is IMortiseAdapter {
    address internal constant ETH = address(0);

    address public immutable GATE;
    address public immutable OFT;
    address public immutable TOKEN;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(bytes32 market);
    error Dust(uint256 amountLD, uint256 conversionRate);
    error FeeTooHigh(uint256 fee, uint256 maxFee);

    constructor(address gate, address oft) {
        if (gate == address(0) || oft == address(0)) revert ZeroAddress();
        GATE = gate;
        OFT = oft;
        TOKEN = IOft(oft).token();
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(OFT, IOft.send.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (OftSendParam memory sp, uint256 maxFee, bytes32 market) = _sendParam(data);
        p.market = market;
        if (!IGateMarketsOft(GATE).isMarket(vault, address(this), market)) revert NotListed(market);
        uint256 fee = IOft(OFT).quoteSend(sp, false).nativeFee;
        if (fee > maxFee) revert FeeTooHigh(fee, maxFee);
        bytes memory send = abi.encodeCall(IOft.send, (sp, OftMessagingFee(fee, 0), vault));
        if (IOft(OFT).approvalRequired()) {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(TOKEN, 0, abi.encodeCall(IERC20Approve.approve, (OFT, sp.amountLD)));
            p.calls[1] = Execution(OFT, fee, send);
        } else {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(OFT, fee, send);
        }
        p.tokens = new address[](2);
        p.tokens[0] = TOKEN;
        p.tokens[1] = ETH;
    }

    function _sendParam(bytes calldata data)
        private
        view
        returns (OftSendParam memory sp, uint256 maxFee, bytes32 market)
    {
        (uint32 dstEid, bytes32 to, uint256 minRate, uint256 fee, uint256 amountLD, uint256 minAmountLD) =
            abi.decode(data, (uint32, bytes32, uint256, uint256, uint256, uint256));
        if (to == bytes32(0)) revert ZeroAddress();
        if (amountLD == 0 || minRate == 0) revert ZeroAmount();
        uint256 rate = IOft(OFT).decimalConversionRate();
        if (amountLD % rate != 0) revert Dust(amountLD, rate);
        // At least amountLD * minRate / 1e36, rounded up. Amounts too large for the product revert.
        uint256 floor = (amountLD * minRate + 1e36 - 1) / 1e36;
        sp = OftSendParam(dstEid, to, amountLD, floor > minAmountLD ? floor : minAmountLD, "", "", "");
        maxFee = fee;
        market = routeOf(dstEid, to, minRate, fee);
    }

    /// @notice The market the owner lists to open a route.
    function routeOf(uint32 dstEid, bytes32 to, uint256 minRate, uint256 maxFee) public pure returns (bytes32) {
        return keccak256(abi.encode(dstEid, to, minRate, maxFee));
    }
}
