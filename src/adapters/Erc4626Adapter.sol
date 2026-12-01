// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

interface IERC4626 {
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
}

interface IGateMarkets {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title Erc4626Adapter
/// @notice Deposits into and withdraws from an ERC-4626 vault the owner listed, such as a Morpho vault. Shares
/// are always minted to the vault, and assets always come back to it.
/// @dev Action data: abi.encode(Op op, address target, uint256 amount): assets for Deposit and Withdraw, shares
/// for Redeem. The market is the target's address and must be listed with setMarket: open markets never add a
/// vault, since a vault made to keep deposits would take whatever its cap allows. The share token is a declared
/// token, so a withdrawal or redemption is charged to the actor's cap on the shares.
contract Erc4626Adapter is IMortiseAdapter {
    enum Op {
        Deposit,
        Withdraw,
        Redeem
    }

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(address target);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](4);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(ANY_TOKEN, IERC4626.deposit.selector);
        r[2] = CallRule(ANY_TOKEN, IERC4626.withdraw.selector);
        r[3] = CallRule(ANY_TOKEN, IERC4626.redeem.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, address target, uint256 amount) = abi.decode(data, (Op, address, uint256));
        if (target == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        p.market = bytes32(uint256(uint160(target)));
        if (!IGateMarkets(GATE).isMarket(vault, address(this), p.market)) revert NotListed(target);
        address asset = IERC4626(target).asset();
        if (op == Op.Deposit) {
            p.calls = new Execution[](3);
            p.calls[0] = Execution(asset, 0, abi.encodeCall(IERC20Approve.approve, (target, amount)));
            p.calls[1] = Execution(target, 0, abi.encodeCall(IERC4626.deposit, (amount, vault)));
            p.calls[2] = Execution(asset, 0, abi.encodeCall(IERC20Approve.approve, (target, 0)));
        } else {
            p.calls = new Execution[](1);
            p.calls[0] = op == Op.Withdraw
                ? Execution(target, 0, abi.encodeCall(IERC4626.withdraw, (amount, vault, vault)))
                : Execution(target, 0, abi.encodeCall(IERC4626.redeem, (amount, vault, vault)));
        }
        p.tokens = new address[](2);
        p.tokens[0] = asset;
        p.tokens[1] = target;
    }
}
