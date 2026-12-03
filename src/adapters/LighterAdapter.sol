// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice The ZkLighter calls this adapter emits. routeType 0 is Perps.
interface IZkLighter {
    function deposit(address to, uint16 assetIndex, uint8 routeType, uint256 amount) external payable;
    function withdraw(uint48 accountIndex, uint16 assetIndex, uint8 routeType, uint64 baseAmount) external;
    function withdrawPendingBalance(address owner, uint16 assetIndex, uint128 baseAmount) external;
    function cancelAllOrders(uint48 accountIndex) external;
}

/// @title LighterAdapter
/// @notice USDG margin for Lighter perps, held in the vault's own Lighter account. Deposits always credit the
/// account of the vault's address, withdrawals are requested by the vault as master account and land in its pending
/// balance on Robinhood Chain, and claims always pay the vault. The agent can also cancel every open order.
/// @dev Action data: abi.encode(Op op, uint48 accountIndex, uint256 amount): Deposit (amount in USDG raw units,
/// at least Lighter's minimum), Withdraw (accountIndex, amount in USDG raw units), Claim (amount), CancelAll
/// (accountIndex). The market is keccak256("lighter.usdg"). Trading happens on Lighter with the account's API
/// keys, outside the Gate. A deposit is charged to the actor's USDG cap, which limits what goes in per period, but
/// what trading can lose is the whole balance on Lighter, built up over every period: the root should withdraw
/// profits regularly. Changing the account's API key needs the vault's root, never the agent. Lighter's contracts
/// are upgradeable by its multisig.
contract LighterAdapter is IMortiseAdapter {
    enum Op {
        Deposit,
        Withdraw,
        Claim,
        CancelAll
    }

    address public constant ZK_LIGHTER = 0x94bAB9693Ba2f6358507eFfcbd372b0660AFfF9d;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    uint16 public constant USDG_INDEX = 3; // QUOTE_ASSET_INDEX, tick size 1
    uint8 private constant PERPS = 0;
    bytes32 public constant MARKET = keccak256("lighter.usdg");

    error ZeroAmount();

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](5);
        r[0] = CallRule(USDG, IERC20Approve.approve.selector);
        r[1] = CallRule(ZK_LIGHTER, IZkLighter.deposit.selector);
        r[2] = CallRule(ZK_LIGHTER, IZkLighter.withdraw.selector);
        r[3] = CallRule(ZK_LIGHTER, IZkLighter.withdrawPendingBalance.selector);
        r[4] = CallRule(ZK_LIGHTER, IZkLighter.cancelAllOrders.selector);
    }

    function plan(address vault, bytes calldata data) external pure returns (Plan memory p) {
        (Op op, uint48 accountIndex, uint256 amount) = abi.decode(data, (Op, uint48, uint256));
        if (amount == 0 && op != Op.CancelAll) revert ZeroAmount();
        p.market = MARKET;
        p.tokens = new address[](1);
        p.tokens[0] = USDG;
        if (op == Op.Deposit) {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(USDG, 0, abi.encodeCall(IERC20Approve.approve, (ZK_LIGHTER, amount)));
            p.calls[1] =
                Execution(ZK_LIGHTER, 0, abi.encodeCall(IZkLighter.deposit, (vault, USDG_INDEX, PERPS, amount)));
            return p;
        }
        p.calls = new Execution[](1);
        if (op == Op.Withdraw) {
            p.calls[0] = Execution(
                ZK_LIGHTER,
                0,
                abi.encodeCall(IZkLighter.withdraw, (accountIndex, USDG_INDEX, PERPS, SafeCastLib.toUint64(amount)))
            );
        } else if (op == Op.Claim) {
            p.calls[0] = Execution(
                ZK_LIGHTER,
                0,
                abi.encodeCall(IZkLighter.withdrawPendingBalance, (vault, USDG_INDEX, SafeCastLib.toUint128(amount)))
            );
        } else {
            p.calls[0] = Execution(ZK_LIGHTER, 0, abi.encodeCall(IZkLighter.cancelAllOrders, (accountIndex)));
        }
    }
}
