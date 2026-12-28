// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";
import {MortiseCreditPool} from "../MortiseCreditPool.sol";

/// @title CreditAdapter
/// @notice Lets a vault's agent buy private credit from one MortiseCreditPool and give back what it did not spend.
/// The vault is the note's owner, so a closing or an escape pays the vault and nobody else.
/// @dev Action data: abi.encode(Op op, bytes args), with args abi.encode(uint64 amount, bytes32 start) for Deposit,
/// abi.encode(uint256 index, uint64 payout, bytes signature) for Close and abi.encode(uint256 index,
/// MortiseCreditPool.State state, bytes signature) for Escape. The market is the pool's address. The agent's cap on
/// the token bounds what it deposits; within a deposit, the agent alone decides what it is spent on.
/// An escape needs the note's latest state, so an agent hands each one to the vault's owner: a root can then escape
/// by calling the pool itself, with the agent revoked or the Gate paused.
contract CreditAdapter is IMortiseAdapter {
    enum Op {
        Deposit,
        Close,
        Escape
    }

    MortiseCreditPool public immutable POOL;
    address public immutable TOKEN;

    constructor(MortiseCreditPool pool) {
        POOL = pool;
        TOKEN = pool.TOKEN();
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](4);
        r[0] = CallRule(TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(address(POOL), MortiseCreditPool.deposit.selector);
        r[2] = CallRule(address(POOL), MortiseCreditPool.close.selector);
        r[3] = CallRule(address(POOL), MortiseCreditPool.escape.selector);
    }

    function plan(address, bytes calldata data) external view returns (Plan memory p) {
        (Op op, bytes memory args) = abi.decode(data, (Op, bytes));
        p.market = bytes32(uint256(uint160(address(POOL))));
        p.tokens = new address[](1);
        p.tokens[0] = TOKEN;
        if (op == Op.Deposit) {
            (uint64 amount, bytes32 start) = abi.decode(args, (uint64, bytes32));
            p.calls = new Execution[](2);
            p.calls[0] = Execution(TOKEN, 0, abi.encodeCall(IERC20Approve.approve, (address(POOL), amount)));
            p.calls[1] = Execution(address(POOL), 0, abi.encodeCall(MortiseCreditPool.deposit, (amount, start)));
        } else if (op == Op.Close) {
            (uint256 index, uint64 payout, bytes memory signature) = abi.decode(args, (uint256, uint64, bytes));
            p.calls = new Execution[](1);
            p.calls[0] =
                Execution(address(POOL), 0, abi.encodeCall(MortiseCreditPool.close, (index, payout, signature)));
        } else {
            (uint256 index, MortiseCreditPool.State memory state, bytes memory signature) =
                abi.decode(args, (uint256, MortiseCreditPool.State, bytes));
            p.calls = new Execution[](1);
            p.calls[0] =
                Execution(address(POOL), 0, abi.encodeCall(MortiseCreditPool.escape, (index, state, signature)));
        }
    }
}
