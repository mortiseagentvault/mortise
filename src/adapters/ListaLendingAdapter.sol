// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as Lista Moolah's MarketParams (identical to Morpho Blue's).
struct MoolahMarketParams {
    address loanToken;
    address collateralToken;
    address oracle;
    address irm;
    uint256 lltv;
}

/// @notice Same ABI as Lista Moolah's supply and withdraw.
interface IMoolah {
    function supply(
        MoolahMarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied);

    function withdraw(
        MoolahMarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsWithdrawn, uint256 sharesWithdrawn);
}

interface IGateMarketsLista {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title ListaLendingAdapter
/// @notice Supplies the loan token of a Lista Lending (Moolah, a Morpho Blue fork) market and withdraws it again.
/// The vault is always the position owner and the receiver, and no callback data is ever passed. Markets with a
/// supplier whitelist reject the vault unless Lista listed it.
/// @dev Action data: abi.encode(Op op, MoolahMarketParams params, uint256 assets, uint256 shares). The market id
/// must be listed with setMarket: open markets never add one, since a market can be created around an oracle of
/// the creator's choosing.
contract ListaLendingAdapter is IMortiseAdapter {
    enum Op {
        Supply,
        Withdraw
    }

    address public constant MOOLAH = 0xE4153Eb04417bE05b8d6B2222E4Cdd8AE674ee76;

    address public immutable GATE;

    error InvalidAmount();
    error ZeroAddress();
    error NotListed(bytes32 market);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(MOOLAH, IMoolah.supply.selector);
        r[1] = CallRule(MOOLAH, IMoolah.withdraw.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory) {
        (Op op, MoolahMarketParams memory params, uint256 assets, uint256 shares) =
            abi.decode(data, (Op, MoolahMarketParams, uint256, uint256));
        bytes32 id = keccak256(abi.encode(params));
        if (!IGateMarketsLista(GATE).isMarket(vault, address(this), id)) revert NotListed(id);
        return op == Op.Supply ? _supply(vault, params, assets, shares) : _withdraw(vault, params, assets, shares);
    }

    function _supply(address vault, MoolahMarketParams memory params, uint256 assets, uint256 shares)
        private
        pure
        returns (Plan memory)
    {
        if (assets == 0 || shares != 0) revert InvalidAmount();
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(params.loanToken, 0, abi.encodeCall(IERC20Approve.approve, (MOOLAH, assets)));
        calls[1] = Execution(MOOLAH, 0, abi.encodeCall(IMoolah.supply, (params, assets, 0, vault, "")));
        return _plan(params, calls);
    }

    function _withdraw(address vault, MoolahMarketParams memory params, uint256 assets, uint256 shares)
        private
        pure
        returns (Plan memory)
    {
        // Moolah itself requires exactly one of assets and shares to be non-zero.
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(MOOLAH, 0, abi.encodeCall(IMoolah.withdraw, (params, assets, shares, vault, vault)));
        return _plan(params, calls);
    }

    function _plan(MoolahMarketParams memory params, Execution[] memory calls) private pure returns (Plan memory) {
        address[] memory tokens = new address[](1);
        tokens[0] = params.loanToken;
        return Plan({
            // Moolah market id: keccak256 of the five params fields, as in Morpho Blue.
            market: keccak256(abi.encode(params)),
            calls: calls,
            tokens: tokens,
            isSwap: false,
            swapIn: address(0),
            swapOut: address(0)
        });
    }
}
