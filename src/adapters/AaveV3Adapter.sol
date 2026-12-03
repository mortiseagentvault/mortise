// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice The Aave v3 Pool calls this adapter emits, and the aToken lookup of Pool revision 3.2 and later.
interface IAaveV3Pool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function getReserveAToken(address asset) external view returns (address);
}

/// @title AaveV3Adapter
/// @notice Supplies an asset to one Aave v3 pool, fixed at deployment (Kaskad on Robinhood Chain; one adapter per
/// Aave v3 deployment), and withdraws it again. The vault always holds the aToken, and withdrawals always pay the
/// vault.
/// @dev Action data: abi.encode(Op op, address asset, uint256 amount); type(uint256).max withdraws the whole
/// position. The market is the asset address. The aToken is not a declared token: a withdrawal only ever pays the
/// vault, so it needs no cap, and the aToken is still checked to exist before supplying.
contract AaveV3Adapter is IMortiseAdapter {
    enum Op {
        Supply,
        Withdraw
    }

    address public immutable POOL;

    error ZeroAddress();
    error ZeroAmount();
    error NoReserve(address asset);

    constructor(address pool) {
        if (pool == address(0)) revert ZeroAddress();
        POOL = pool;
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(POOL, IAaveV3Pool.supply.selector);
        r[2] = CallRule(POOL, IAaveV3Pool.withdraw.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, address asset, uint256 amount) = abi.decode(data, (Op, address, uint256));
        if (asset == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        address pool = POOL;
        p.market = bytes32(uint256(uint160(asset)));
        address aToken = IAaveV3Pool(pool).getReserveAToken(asset);
        if (aToken == address(0)) revert NoReserve(asset);
        if (op == Op.Supply) {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(asset, 0, abi.encodeCall(IERC20Approve.approve, (pool, amount)));
            p.calls[1] = Execution(pool, 0, abi.encodeCall(IAaveV3Pool.supply, (asset, amount, vault, 0)));
        } else {
            p.calls = new Execution[](1);
            p.calls[0] = Execution(pool, 0, abi.encodeCall(IAaveV3Pool.withdraw, (asset, amount, vault)));
        }
        p.tokens = new address[](1);
        p.tokens[0] = asset;
    }
}
