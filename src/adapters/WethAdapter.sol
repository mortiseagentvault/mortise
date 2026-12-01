// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";

interface IWeth {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title WethAdapter
/// @notice Wraps the vault's ETH into WETH and unwraps it back, so ETH can be sent or bridged as an ERC-20.
/// @dev Action data: abi.encode(bool wrap, uint256 amount). The market is the WETH address.
contract WethAdapter is IMortiseAdapter {
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    error ZeroAmount();

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(WETH, IWeth.deposit.selector);
        r[1] = CallRule(WETH, IWeth.withdraw.selector);
    }

    function plan(address, bytes calldata data) external pure returns (Plan memory p) {
        (bool wrap, uint256 amount) = abi.decode(data, (bool, uint256));
        if (amount == 0) revert ZeroAmount();
        p.market = bytes32(uint256(uint160(WETH)));
        p.calls = new Execution[](1);
        p.calls[0] = wrap
            ? Execution(WETH, amount, abi.encodeCall(IWeth.deposit, ()))
            : Execution(WETH, 0, abi.encodeCall(IWeth.withdraw, (amount)));
        p.tokens = new address[](2);
        p.tokens[0] = address(0);
        p.tokens[1] = WETH;
    }
}
