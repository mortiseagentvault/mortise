// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as Morpho Blue's MarketParams.
struct MarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

/// @notice Same ABI as Morpho Blue's supply and withdraw.
interface IMorphoBlue {
    function supply(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied);

    function withdraw(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsWithdrawn, uint256 sharesWithdrawn);
}

/// @title MorphoBlueAdapter
/// @notice Supplies the loan token of a Morpho Blue market and withdraws it again. The vault is always
/// the position owner and the receiver, and no callback data is ever passed.
/// @dev Action data: abi.encode(Op op, MarketParams params, uint256 assets, uint256 shares).
contract MorphoBlueAdapter is IMortiseAdapter {
    enum Op {
        Supply,
        Withdraw
    }

    address public constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;

    error InvalidAmount();

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(MORPHO, IMorphoBlue.supply.selector);
        r[1] = CallRule(MORPHO, IMorphoBlue.withdraw.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external pure returns (Plan memory) {
        (Op op, MarketParams memory params, uint256 assets, uint256 shares) =
            abi.decode(data, (Op, MarketParams, uint256, uint256));
        return op == Op.Supply ? _supply(vault, params, assets, shares) : _withdraw(vault, params, assets, shares);
    }

    function _supply(address vault, MarketParams memory params, uint256 assets, uint256 shares)
        private
        pure
        returns (Plan memory)
    {
        if (assets == 0 || shares != 0) revert InvalidAmount();
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(params.loanToken, 0, abi.encodeCall(IERC20Approve.approve, (MORPHO, assets)));
        calls[1] = Execution(MORPHO, 0, abi.encodeCall(IMorphoBlue.supply, (params, assets, 0, vault, "")));
        return _plan(params, calls);
    }

    function _withdraw(address vault, MarketParams memory params, uint256 assets, uint256 shares)
        private
        pure
        returns (Plan memory)
    {
        // Morpho itself requires exactly one of assets and shares to be non-zero.
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(MORPHO, 0, abi.encodeCall(IMorphoBlue.withdraw, (params, assets, shares, vault, vault)));
        return _plan(params, calls);
    }

    function _plan(MarketParams memory params, Execution[] memory calls) private pure returns (Plan memory) {
        address[] memory tokens = new address[](1);
        tokens[0] = params.loanToken;
        return Plan({
            // Morpho Blue market id: keccak256 of the five params fields.
            market: keccak256(abi.encode(params)),
            calls: calls,
            tokens: tokens,
            isSwap: false,
            swapIn: address(0),
            swapOut: address(0)
        });
    }
}
