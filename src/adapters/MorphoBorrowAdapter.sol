// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";
import {MarketParams} from "./MorphoBlueAdapter.sol";

/// @notice Same ABI as Morpho Blue's collateral, borrow and repay functions and its position and market views.
interface IMorphoBorrow {
    function supplyCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, bytes memory data)
        external;

    function withdrawCollateral(MarketParams memory marketParams, uint256 assets, address onBehalf, address receiver)
        external;

    function borrow(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed);

    function repay(
        MarketParams memory marketParams,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory data
    ) external returns (uint256 assetsRepaid, uint256 sharesRepaid);

    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral);

    function market(bytes32 id)
        external
        view
        returns (
            uint128 totalSupplyAssets,
            uint128 totalSupplyShares,
            uint128 totalBorrowAssets,
            uint128 totalBorrowShares,
            uint128 lastUpdate,
            uint128 fee
        );
}

/// @notice Morpho Blue oracles: the price of one collateral unit in loan units, scaled by 1e36.
interface IMorphoOracle {
    function price() external view returns (uint256);
}

interface IGateMarketsBorrow {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

interface IERC20BalanceOf {
    function balanceOf(address who) external view returns (uint256);
}

/// @title MorphoBorrowAdapter
/// @notice Borrows on Morpho Blue against collateral the vault supplies, under a loan-to-value ceiling the owner
/// sets per market, below the market's own liquidation LLTV. The vault is always the borrower and the receiver,
/// and no callback data is ever passed. A borrow or a collateral withdrawal ends with a check of the vault's
/// position after it ran, interest included, so it reverts above the ceiling.
/// @dev Action data: abi.encode(Op op, MarketParams params, uint256 amount, uint256 maxLtv). The market is
/// marketOf(params, maxLtv) and must be listed with setMarket: open markets never add one, since the ceiling is
/// part of it. maxLtv is a WAD fraction (0.5e18 is 50%) and must be below the market's LLTV. Repay with amount
/// type(uint256).max repays the whole debt by shares, approving the vault's loan-token balance and resetting the
/// approval to zero in the same batch. The ceiling bounds the position when it changes; a price move or interest
/// can still take it to the LLTV and liquidation, a loss outside the caps, which the owner accepts by listing the
/// market. A listed ceiling serves every actor with access to this adapter. Borrowing is not charged to caps: the
/// ceiling and the collateral bound the debt. Repaying is charged to the loan token's cap, and unlisting a ceiling
/// also stops actors repaying under it; the root can always repay. Markets whose collateral and loan token are
/// the same are not supported.
contract MorphoBorrowAdapter is IMortiseAdapter {
    enum Op {
        SupplyCollateral,
        WithdrawCollateral,
        Borrow,
        Repay
    }

    address public constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    uint256 private constant ORACLE_PRICE_SCALE = 1e36;
    // Morpho Blue's virtual shares and assets, which its share math adds to the totals.
    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error BadCeiling(uint256 maxLtv, uint256 lltv);
    error NotListed(bytes32 market);
    error NoDebt();
    error LtvAboveCeiling(uint256 ltv, uint256 maxLtv);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice The market the owner lists to let an actor borrow on `params` up to `maxLtv`.
    function marketOf(MarketParams memory params, uint256 maxLtv) public pure returns (bytes32) {
        return keccak256(abi.encode(keccak256(abi.encode(params)), maxLtv));
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](6);
        r[0] = CallRule(MORPHO, IMorphoBorrow.supplyCollateral.selector);
        r[1] = CallRule(MORPHO, IMorphoBorrow.withdrawCollateral.selector);
        r[2] = CallRule(MORPHO, IMorphoBorrow.borrow.selector);
        r[3] = CallRule(MORPHO, IMorphoBorrow.repay.selector);
        r[4] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[5] = CallRule(address(this), this.checkLtv.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, MarketParams memory params, uint256 amount, uint256 maxLtv) =
            abi.decode(data, (Op, MarketParams, uint256, uint256));
        if (amount == 0) revert ZeroAmount();
        if (maxLtv == 0 || maxLtv >= params.lltv) revert BadCeiling(maxLtv, params.lltv);
        p.market = marketOf(params, maxLtv);
        if (!IGateMarketsBorrow(GATE).isMarket(vault, address(this), p.market)) revert NotListed(p.market);

        Execution memory check = Execution(address(this), 0, abi.encodeCall(this.checkLtv, (params, vault, maxLtv)));
        if (op == Op.SupplyCollateral) {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(params.collateralToken, 0, abi.encodeCall(IERC20Approve.approve, (MORPHO, amount)));
            p.calls[1] =
                Execution(MORPHO, 0, abi.encodeCall(IMorphoBorrow.supplyCollateral, (params, amount, vault, "")));
        } else if (op == Op.WithdrawCollateral) {
            p.calls = new Execution[](2);
            p.calls[0] =
                Execution(MORPHO, 0, abi.encodeCall(IMorphoBorrow.withdrawCollateral, (params, amount, vault, vault)));
            p.calls[1] = check;
        } else if (op == Op.Borrow) {
            p.calls = new Execution[](2);
            p.calls[0] = Execution(MORPHO, 0, abi.encodeCall(IMorphoBorrow.borrow, (params, amount, 0, vault, vault)));
            p.calls[1] = check;
        } else {
            p.calls = _repay(vault, params, amount);
        }
        p.tokens = new address[](2);
        p.tokens[0] = params.collateralToken;
        p.tokens[1] = params.loanToken;
    }

    /// @dev By assets, or the whole debt by shares: shares do not grow with interest, the assets they cost do,
    /// so the approval covers the balance and is reset afterwards.
    function _repay(address vault, MarketParams memory params, uint256 amount)
        private
        view
        returns (Execution[] memory calls)
    {
        if (amount != type(uint256).max) {
            calls = new Execution[](2);
            calls[0] = Execution(params.loanToken, 0, abi.encodeCall(IERC20Approve.approve, (MORPHO, amount)));
            calls[1] = Execution(MORPHO, 0, abi.encodeCall(IMorphoBorrow.repay, (params, amount, 0, vault, "")));
            return calls;
        }
        // Only the borrow shares matter here.
        // forge-lint: disable-next-line(unused-return)
        (, uint128 shares,) = IMorphoBorrow(MORPHO).position(keccak256(abi.encode(params)), vault);
        if (shares == 0) revert NoDebt();
        uint256 balance = IERC20BalanceOf(params.loanToken).balanceOf(vault);
        calls = new Execution[](3);
        calls[0] = Execution(params.loanToken, 0, abi.encodeCall(IERC20Approve.approve, (MORPHO, balance)));
        calls[1] = Execution(MORPHO, 0, abi.encodeCall(IMorphoBorrow.repay, (params, 0, shares, vault, "")));
        calls[2] = Execution(params.loanToken, 0, abi.encodeCall(IERC20Approve.approve, (MORPHO, 0)));
    }

    /// @notice Reverts unless `vault`'s position on `params` is at or below `maxLtv`. Called by the vault as the
    /// last call of a borrow or a collateral withdrawal, after Morpho has accrued interest.
    function checkLtv(MarketParams calldata params, address vault, uint256 maxLtv) external view {
        uint256 ltv = ltvOf(params, vault);
        if (ltv > maxLtv) revert LtvAboveCeiling(ltv, maxLtv);
    }

    /// @notice The loan-to-value of `vault`'s position as a WAD fraction, rounded up; type(uint256).max for debt
    /// without collateral value. Uses the market's stored totals, so it is exact right after Morpho accrued.
    function ltvOf(MarketParams calldata params, address vault) public view returns (uint256) {
        bytes32 id = keccak256(abi.encode(params));
        // The supply side of the position and of the market plays no part in its LTV.
        // forge-lint: disable-next-line(unused-return)
        (, uint128 shares, uint128 collateral) = IMorphoBorrow(MORPHO).position(id, vault);
        if (shares == 0) return 0;
        // forge-lint: disable-next-line(unused-return)
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = IMorphoBorrow(MORPHO).market(id);
        uint256 borrowed = FixedPointMathLib.mulDivUp(
            shares, uint256(totalBorrowAssets) + VIRTUAL_ASSETS, uint256(totalBorrowShares) + VIRTUAL_SHARES
        );
        uint256 value = FixedPointMathLib.mulDiv(collateral, IMorphoOracle(params.oracle).price(), ORACLE_PRICE_SCALE);
        if (value == 0) return type(uint256).max;
        return FixedPointMathLib.mulDivUp(borrowed, 1e18, value);
    }
}
