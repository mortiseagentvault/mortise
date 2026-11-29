// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN, ANY_FAMILY_VAULT} from "../interfaces/IMortise.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IFamily {
    function isFamily(address a, address b) external view returns (bool);
}

/// @title FamilyTransferAdapter
/// @notice Moves a token or ETH from a vault to another vault of its family (parent, child or sibling).
/// The recipient is always checked against the Gate's family links; ETH can only reach a family vault
/// because the Gate itself matches the ANY_FAMILY_VAULT rule.
/// @dev Action data: abi.encode(address token, address to, uint256 amount); token address(0) is ETH.
/// The market is the token, so the vault allows each token it lets move inside the family.
contract FamilyTransferAdapter is IMortiseAdapter {
    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotFamily(address to);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(ANY_FAMILY_VAULT, bytes4(0));
        r[1] = CallRule(ANY_TOKEN, IERC20Transfer.transfer.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory) {
        (address token, address to, uint256 amount) = abi.decode(data, (address, address, uint256));
        if (amount == 0) revert ZeroAmount();
        if (to == vault || !IFamily(GATE).isFamily(vault, to)) revert NotFamily(to);

        Execution[] memory calls = new Execution[](1);
        calls[0] = token == address(0)
            ? Execution(to, amount, "")
            : Execution(token, 0, abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        return Plan({
            market: bytes32(uint256(uint160(token))),
            calls: calls,
            tokens: tokens,
            isSwap: false,
            swapIn: address(0),
            swapOut: address(0)
        });
    }
}
