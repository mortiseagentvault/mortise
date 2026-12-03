// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as Chainlink CCIP Client.EVMTokenAmount and Client.EVM2AnyMessage.
struct CcipTokenAmount {
    address token;
    uint256 amount;
}

struct CcipMessage {
    bytes receiver;
    bytes data;
    CcipTokenAmount[] tokenAmounts;
    address feeToken;
    bytes extraArgs;
}

interface ICcipRouter {
    function getFee(uint64 destinationChainSelector, CcipMessage calldata message) external view returns (uint256);
    function ccipSend(uint64 destinationChainSelector, CcipMessage calldata message) external payable returns (bytes32);
}

interface IGateMarketsCcip {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title CcipAdapter
/// @notice Sends a token from the vault through Chainlink CCIP to an EVM recipient on a route the owner listed:
/// destination chain selector, recipient, token and the highest fee per send. Token only, no message to the
/// recipient; the fee is paid in ETH from the vault and the vault is the sender of record.
/// @dev Action data: abi.encode(uint64 destinationChainSelector, address receiver, address token, uint256 maxFee,
/// uint256 amount). The market is routeOf(destinationChainSelector, receiver, token, maxFee) and must be listed with
/// setMarket: open markets never add a route. EVM destinations only: the receiver is an EVM address. List only
/// tokens whose pools burn and mint with the same decimals on both sides; lock and release pools depend on
/// liquidity at the destination and may leave a message waiting for manual execution. The token and ETH are
/// declared tokens: the send is charged to the actor's caps on both. Funds that leave the chain are outside the
/// Gate.
contract CcipAdapter is IMortiseAdapter {
    address public constant ROUTER = 0x06fC836cf9839B1cd891C440A0a45242DA6Ae1c9;
    // Client.GENERIC_EXTRA_ARGS_V2_TAG: gas limit 0 (no receiver call), out of order execution allowed.
    bytes4 private constant EXTRA_ARGS_V2 = 0x181dcf10;
    address internal constant ETH = address(0);

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(bytes32 market);
    error FeeTooHigh(uint256 fee, uint256 maxFee);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(ROUTER, ICcipRouter.ccipSend.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (uint64 dest, address receiver, address token, uint256 maxFee, uint256 amount) =
            abi.decode(data, (uint64, address, address, uint256, uint256));
        if (receiver == address(0) || token == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        p.market = routeOf(dest, receiver, token, maxFee);
        if (!IGateMarketsCcip(GATE).isMarket(vault, address(this), p.market)) revert NotListed(p.market);

        CcipTokenAmount[] memory amounts = new CcipTokenAmount[](1);
        amounts[0] = CcipTokenAmount(token, amount);
        CcipMessage memory m =
            CcipMessage(abi.encode(receiver), "", amounts, ETH, abi.encodeWithSelector(EXTRA_ARGS_V2, 0, true));
        uint256 fee = ICcipRouter(ROUTER).getFee(dest, m);
        if (fee > maxFee) revert FeeTooHigh(fee, maxFee);

        p.calls = new Execution[](2);
        p.calls[0] = Execution(token, 0, abi.encodeCall(IERC20Approve.approve, (ROUTER, amount)));
        p.calls[1] = Execution(ROUTER, fee, abi.encodeCall(ICcipRouter.ccipSend, (dest, m)));
        p.tokens = new address[](2);
        p.tokens[0] = token;
        p.tokens[1] = ETH;
    }

    /// @notice The market the owner lists to open a route.
    function routeOf(uint64 destinationChainSelector, address receiver, address token, uint256 maxFee)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(destinationChainSelector, receiver, token, maxFee));
    }
}
