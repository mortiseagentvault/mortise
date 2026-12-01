// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IGateMarkets {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title TransferAdapter
/// @notice Sends an ERC-20 from the vault to a recipient the owner listed for that token.
/// @dev Action data: abi.encode(address token, address to, uint256 amount). The market is
/// keccak256(abi.encode(token, to)), and it must be listed with setMarket: open markets never add a recipient.
/// For ETH, wrap it first with WethAdapter.
contract TransferAdapter is IMortiseAdapter {
    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(address token, address to);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](1);
        r[0] = CallRule(ANY_TOKEN, IERC20Transfer.transfer.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (address token, address to, uint256 amount) = abi.decode(data, (address, address, uint256));
        if (token == address(0) || to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        p.market = marketOf(token, to);
        if (!IGateMarkets(GATE).isMarket(vault, address(this), p.market)) revert NotListed(token, to);
        p.calls = new Execution[](1);
        p.calls[0] = Execution(token, 0, abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
        p.tokens = new address[](1);
        p.tokens[0] = token;
    }

    /// @notice The market the owner lists to let `token` go to `to`.
    function marketOf(address token, address to) public pure returns (bytes32) {
        return keccak256(abi.encode(token, to));
    }
}
