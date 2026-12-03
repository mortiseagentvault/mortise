// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Beefy Cowcentrated Liquidity Manager (BeefyVaultConcLiq): two tokens in, CLM shares out.
interface IBeefyClm {
    function wants() external view returns (address token0, address token1);
    function deposit(uint256 amount0, uint256 amount1, uint256 minShares) external;
    function withdraw(uint256 shares, uint256 minAmount0, uint256 minAmount1) external;
}

/// @notice Beefy single-token vault (BeefyVaultV7): want in, mooToken shares out.
interface IBeefyVault {
    function want() external view returns (address);
    function deposit(uint256 amount) external;
    function withdraw(uint256 shares) external;
}

interface IGateMarketsBeefy {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title BeefyAdapter
/// @notice Beefy on Robinhood Chain: a Cowcentrated Liquidity Manager (two tokens in, CLM shares out) and the
/// Beefy vault that compounds CLM shares or any other want token (mooToken shares out). Shares and withdrawn
/// tokens always go to the vault, since Beefy pays msg.sender.
/// @dev Action data: abi.encode(Op op, address target, uint256 a, uint256 b, uint256 c):
/// ClmDeposit (amount0, amount1, minShares), ClmWithdraw (shares, minAmount0, minAmount1), VaultDeposit (amount),
/// VaultWithdraw (shares). The market is the target address and must be listed with setMarket: open markets never
/// add a target, since a fake vault would keep what it is approved. The CLM takes only the ratio it needs, so the
/// approvals are reset to zero after a deposit. Share tokens are declared tokens, so withdrawals are charged to the
/// actor's cap on the shares.
contract BeefyAdapter is IMortiseAdapter {
    enum Op {
        ClmDeposit,
        ClmWithdraw,
        VaultDeposit,
        VaultWithdraw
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
        r = new CallRule[](5);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(ANY_TOKEN, IBeefyClm.deposit.selector);
        r[2] = CallRule(ANY_TOKEN, IBeefyClm.withdraw.selector);
        r[3] = CallRule(ANY_TOKEN, IBeefyVault.deposit.selector);
        r[4] = CallRule(ANY_TOKEN, IBeefyVault.withdraw.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, address target, uint256 a, uint256 b, uint256 c) =
            abi.decode(data, (Op, address, uint256, uint256, uint256));
        if (target == address(0)) revert ZeroAddress();
        p.market = bytes32(uint256(uint160(target)));
        if (!IGateMarketsBeefy(GATE).isMarket(vault, address(this), p.market)) revert NotListed(target);
        if (op == Op.ClmDeposit || op == Op.ClmWithdraw) return _clm(p, op, target, a, b, c);
        if (a == 0) revert ZeroAmount();
        address want = IBeefyVault(target).want();
        if (op == Op.VaultDeposit) {
            p.calls = new Execution[](3);
            p.calls[0] = Execution(want, 0, abi.encodeCall(IERC20Approve.approve, (target, a)));
            p.calls[1] = Execution(target, 0, abi.encodeCall(IBeefyVault.deposit, (a)));
            p.calls[2] = Execution(want, 0, abi.encodeCall(IERC20Approve.approve, (target, 0)));
        } else {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(target, 0, abi.encodeCall(IBeefyVault.withdraw, (a)));
        }
        p.tokens = new address[](2);
        p.tokens[0] = want;
        p.tokens[1] = target;
    }

    function _clm(Plan memory p, Op op, address clm, uint256 a, uint256 b, uint256 c)
        private
        view
        returns (Plan memory)
    {
        (address token0, address token1) = IBeefyClm(clm).wants();
        if (op == Op.ClmDeposit) {
            if (a == 0 && b == 0) revert ZeroAmount();
            p.calls = new Execution[](5);
            p.calls[0] = Execution(token0, 0, abi.encodeCall(IERC20Approve.approve, (clm, a)));
            p.calls[1] = Execution(token1, 0, abi.encodeCall(IERC20Approve.approve, (clm, b)));
            p.calls[2] = Execution(clm, 0, abi.encodeCall(IBeefyClm.deposit, (a, b, c)));
            p.calls[3] = Execution(token0, 0, abi.encodeCall(IERC20Approve.approve, (clm, 0)));
            p.calls[4] = Execution(token1, 0, abi.encodeCall(IERC20Approve.approve, (clm, 0)));
        } else {
            if (a == 0) revert ZeroAmount();
            p.calls = new Execution[](1);
            p.calls[0] = Execution(clm, 0, abi.encodeCall(IBeefyClm.withdraw, (a, b, c)));
        }
        p.tokens = new address[](3);
        p.tokens[0] = token0;
        p.tokens[1] = token1;
        p.tokens[2] = clm;
        return p;
    }
}
