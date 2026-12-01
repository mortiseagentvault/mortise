// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

interface ISpokePool {
    function deposit(
        bytes32 depositor,
        bytes32 recipient,
        bytes32 inputToken,
        bytes32 outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        bytes32 exclusiveRelayer,
        uint32 quoteTimestamp,
        uint32 fillDeadline,
        uint32 exclusivityParameter,
        bytes calldata message
    ) external payable;
}

interface IGateMarkets {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title AcrossAdapter
/// @notice Bridges an ERC-20 out of the vault through Across to a route the owner listed: destination chain,
/// recipient, input token, output token and the lowest output per input.
/// @dev Action data: abi.encode(Bridge). The market is keccak256(abi.encode(destinationChainId, recipient,
/// inputToken, outputToken, minRate)) and must be listed with setMarket: open markets never add a route. The
/// vault is always the depositor, so only it can change a deposit and refunds of expired deposits come back to
/// it. No exclusive relayer and no message. The SpokePool is an upgradeable proxy run by the Across team.
contract AcrossAdapter is IMortiseAdapter {
    address public constant SPOKE_POOL = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;

    /// @notice recipient and outputToken are bytes32 so non-EVM destinations fit. minRate is the lowest raw
    /// outputAmount per 1e36 raw inputAmount the owner accepts for this route, the unit of the Gate's floors.
    struct Bridge {
        uint256 destinationChainId;
        bytes32 recipient;
        address inputToken;
        bytes32 outputToken;
        uint256 minRate;
        uint256 inputAmount;
        uint256 outputAmount;
        uint32 quoteTimestamp;
        uint32 fillDeadline;
    }

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(bytes32 market);
    error OutputTooLow(uint256 outputAmount, uint256 minimum);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(SPOKE_POOL, ISpokePool.deposit.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        Bridge memory b = abi.decode(data, (Bridge));
        if (b.inputToken == address(0) || b.recipient == bytes32(0) || b.outputToken == bytes32(0)) {
            revert ZeroAddress();
        }
        if (b.inputAmount == 0 || b.minRate == 0) revert ZeroAmount();
        p.market = routeOf(b.destinationChainId, b.recipient, b.inputToken, b.outputToken, b.minRate);
        if (!IGateMarkets(GATE).isMarket(vault, address(this), p.market)) revert NotListed(p.market);
        // outputAmount >= inputAmount * minRate / 1e36, rounded up. Amounts too large for the products revert.
        uint256 scaled = b.inputAmount * b.minRate;
        if (b.outputAmount * 1e36 < scaled) revert OutputTooLow(b.outputAmount, (scaled - 1) / 1e36 + 1);

        p.calls = new Execution[](2);
        p.calls[0] = Execution(b.inputToken, 0, abi.encodeCall(IERC20Approve.approve, (SPOKE_POOL, b.inputAmount)));
        p.calls[1] = Execution(SPOKE_POOL, 0, _deposit(vault, b));
        p.tokens = new address[](1);
        p.tokens[0] = b.inputToken;
    }

    /// @notice The market the owner lists to open a route.
    function routeOf(
        uint256 destinationChainId,
        bytes32 recipient,
        address inputToken,
        bytes32 outputToken,
        uint256 minRate
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(destinationChainId, recipient, inputToken, outputToken, minRate));
    }

    function _deposit(address vault, Bridge memory b) private pure returns (bytes memory) {
        return abi.encodeCall(
            ISpokePool.deposit,
            (
                bytes32(uint256(uint160(vault))),
                b.recipient,
                bytes32(uint256(uint160(b.inputToken))),
                b.outputToken,
                b.inputAmount,
                b.outputAmount,
                b.destinationChainId,
                bytes32(0),
                b.quoteTimestamp,
                b.fillDeadline,
                0,
                ""
            )
        );
    }
}
