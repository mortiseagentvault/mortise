// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

interface IAeroPositionManager {
    struct MintParams {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
        uint160 sqrtPriceX96;
    }

    struct IncreaseLiquidityParams {
        uint256 tokenId;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct DecreaseLiquidityParams {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function mint(MintParams calldata params) external payable;
    function increaseLiquidity(IncreaseLiquidityParams calldata params) external payable;
    function decreaseLiquidity(DecreaseLiquidityParams calldata params) external payable;
    function collect(CollectParams calldata params) external payable;
    function burn(uint256 tokenId) external payable;
    function ownerOf(uint256 tokenId) external view returns (address);
    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            int24 tickSpacing,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

interface IAeroClFactoryLp {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

/// @notice Aero CL pools have no feeProtocol field in slot0.
interface IAeroClPoolSlot0 {
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            bool unlocked
        );
}

interface IMinRateAeroLp {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title AeroLiquidityAdapter
/// @notice Opens, adds to, takes from, collects and closes Aero concentrated liquidity positions through the
/// Aero NonfungiblePositionManager. Positions are always owned by the vault, and whatever they pay out goes to it.
/// Positions stay unstaked: gauge rewards are not part of this adapter.
/// @dev The LP price band of UniswapV4LiquidityAdapter: opening, adding and taking liquidity need the pool's
/// price inside the floors the vault set in the Gate for both directions of the pair; collecting fees and
/// burning an empty position do not trade, so they skip it. Approvals are reset to zero in the same plan.
/// ERC-20 pairs only; wrap ETH with WethAdapter. Action data: abi.encode(Op op, bytes args), where args is
/// abi.encode(Mint) for Mint, abi.encode(Change) for Increase and Decrease, and abi.encode(uint256 tokenId) for
/// Collect and Burn (Burn collects first). Increase adds up to amount0 and amount1 and ignores liquidity;
/// Decrease takes `liquidity` and collects it in one plan, and ignores amount0 and amount1. Both keep
/// amount0Min and amount1Min. Mint never creates a pool (sqrtPriceX96 is zero). The market is the pool address
/// from the Aero CL factory.
contract AeroLiquidityAdapter is IMortiseAdapter {
    enum Op {
        Mint,
        Increase,
        Decrease,
        Collect,
        Burn
    }

    address public constant POSITION_MANAGER = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
    address public constant FACTORY = 0xc63d7338c178e805c544B8f897066bD3BBcBE136;
    uint256 private constant Q96 = 2 ** 96;

    struct Mint {
        address token0;
        address token1;
        int24 tickSpacing;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0;
        uint256 amount1;
        uint256 amount0Min;
        uint256 amount1Min;
    }

    struct Change {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0;
        uint256 amount1;
        uint256 amount0Min;
        uint256 amount1Min;
    }

    address public immutable GATE;

    error ZeroAddress();
    error NoPool();
    error NotVaultPosition(uint256 tokenId);
    error NoPriceBand(address token0, address token1);
    error PriceOutOfBand();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](6);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(POSITION_MANAGER, IAeroPositionManager.mint.selector);
        r[2] = CallRule(POSITION_MANAGER, IAeroPositionManager.increaseLiquidity.selector);
        r[3] = CallRule(POSITION_MANAGER, IAeroPositionManager.decreaseLiquidity.selector);
        r[4] = CallRule(POSITION_MANAGER, IAeroPositionManager.collect.selector);
        r[5] = CallRule(POSITION_MANAGER, IAeroPositionManager.burn.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, bytes memory args) = abi.decode(data, (Op, bytes));
        address token0;
        address token1;
        int24 tickSpacing;
        if (op == Op.Mint) {
            Mint memory m = abi.decode(args, (Mint));
            (token0, token1, tickSpacing) = (m.token0, m.token1, m.tickSpacing);
            p.calls = _paying(token0, token1, m.amount0, m.amount1, _mintCall(vault, m));
        } else if (op == Op.Increase) {
            Change memory c = abi.decode(args, (Change));
            (token0, token1, tickSpacing) = _vaultPosition(vault, c.tokenId);
            p.calls = _paying(token0, token1, c.amount0, c.amount1, _increaseCall(c));
        } else if (op == Op.Decrease) {
            Change memory c = abi.decode(args, (Change));
            (token0, token1, tickSpacing) = _vaultPosition(vault, c.tokenId);
            p.calls = new Execution[](2);
            p.calls[0] = Execution(POSITION_MANAGER, 0, _decreaseCall(c));
            p.calls[1] = Execution(POSITION_MANAGER, 0, _collectCall(vault, c.tokenId));
        } else {
            uint256 tokenId = abi.decode(args, (uint256));
            (token0, token1, tickSpacing) = _vaultPosition(vault, tokenId);
            p.calls = new Execution[](op == Op.Burn ? 2 : 1);
            p.calls[0] = Execution(POSITION_MANAGER, 0, _collectCall(vault, tokenId));
            if (op == Op.Burn) {
                p.calls[1] = Execution(POSITION_MANAGER, 0, abi.encodeCall(IAeroPositionManager.burn, (tokenId)));
            }
        }
        address pool = IAeroClFactoryLp(FACTORY).getPool(token0, token1, tickSpacing);
        if (pool == address(0)) revert NoPool();
        if (op == Op.Mint || op == Op.Increase || op == Op.Decrease) _checkBand(vault, pool, token0, token1);
        p.market = bytes32(uint256(uint160(pool)));
        p.tokens = new address[](2);
        p.tokens[0] = token0;
        p.tokens[1] = token1;
    }

    function _mintCall(address vault, Mint memory m) private view returns (bytes memory) {
        return abi.encodeCall(
            IAeroPositionManager.mint,
            (IAeroPositionManager.MintParams({
                    token0: m.token0,
                    token1: m.token1,
                    tickSpacing: m.tickSpacing,
                    tickLower: m.tickLower,
                    tickUpper: m.tickUpper,
                    amount0Desired: m.amount0,
                    amount1Desired: m.amount1,
                    amount0Min: m.amount0Min,
                    amount1Min: m.amount1Min,
                    recipient: vault,
                    deadline: block.timestamp,
                    sqrtPriceX96: 0
                }))
        );
    }

    function _increaseCall(Change memory c) private view returns (bytes memory) {
        return abi.encodeCall(
            IAeroPositionManager.increaseLiquidity,
            (IAeroPositionManager.IncreaseLiquidityParams({
                    tokenId: c.tokenId,
                    amount0Desired: c.amount0,
                    amount1Desired: c.amount1,
                    amount0Min: c.amount0Min,
                    amount1Min: c.amount1Min,
                    deadline: block.timestamp
                }))
        );
    }

    function _decreaseCall(Change memory c) private view returns (bytes memory) {
        return abi.encodeCall(
            IAeroPositionManager.decreaseLiquidity,
            (IAeroPositionManager.DecreaseLiquidityParams({
                    tokenId: c.tokenId,
                    liquidity: c.liquidity,
                    amount0Min: c.amount0Min,
                    amount1Min: c.amount1Min,
                    deadline: block.timestamp
                }))
        );
    }

    /// @dev Everything the position owes goes to the vault.
    function _collectCall(address vault, uint256 tokenId) private pure returns (bytes memory) {
        return abi.encodeCall(
            IAeroPositionManager.collect,
            (IAeroPositionManager.CollectParams({
                    tokenId: tokenId, recipient: vault, amount0Max: type(uint128).max, amount1Max: type(uint128).max
                }))
        );
    }

    /// @dev Each token is approved to the PositionManager for its maximum and set back to zero after the call.
    function _paying(address token0, address token1, uint256 max0, uint256 max1, bytes memory call)
        private
        pure
        returns (Execution[] memory calls)
    {
        calls = new Execution[](5);
        calls[0] = Execution(token0, 0, abi.encodeCall(IERC20Approve.approve, (POSITION_MANAGER, max0)));
        calls[1] = Execution(token1, 0, abi.encodeCall(IERC20Approve.approve, (POSITION_MANAGER, max1)));
        calls[2] = Execution(POSITION_MANAGER, 0, call);
        calls[3] = Execution(token0, 0, abi.encodeCall(IERC20Approve.approve, (POSITION_MANAGER, 0)));
        calls[4] = Execution(token1, 0, abi.encodeCall(IERC20Approve.approve, (POSITION_MANAGER, 0)));
    }

    function _vaultPosition(address vault, uint256 tokenId)
        private
        view
        returns (address token0, address token1, int24 tickSpacing)
    {
        if (IAeroPositionManager(POSITION_MANAGER).ownerOf(tokenId) != vault) {
            revert NotVaultPosition(tokenId);
        }
        // Only the pair and the tick spacing are needed.
        // forge-lint: disable-next-line(unused-return)
        (,, token0, token1, tickSpacing,,,,,,,) = IAeroPositionManager(POSITION_MANAGER).positions(tokenId);
    }

    /// @dev sqrtPriceX96 is the square root of token1 per token0 in raw units; a floor is the minimum raw out per
    /// 1e36 raw in.
    function _checkBand(address vault, address pool, address token0, address token1) private view {
        uint256 rate01 = IMinRateAeroLp(GATE).minRate(vault, token0, token1);
        uint256 rate10 = IMinRateAeroLp(GATE).minRate(vault, token1, token0);
        if (rate01 == 0 || rate10 == 0) revert NoPriceBand(token0, token1);
        // Only the price is needed.
        // forge-lint: disable-next-line(unused-return)
        (uint160 sqrtPriceX96,,,,,) = IAeroClPoolSlot0(pool).slot0();
        if (sqrtPriceX96 == 0) revert PriceOutOfBand();
        uint256 price01 =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(1e36, sqrtPriceX96, Q96), sqrtPriceX96, Q96);
        uint256 price10 =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(1e36, Q96, sqrtPriceX96), Q96, sqrtPriceX96);
        if (price01 < rate01 || price10 < rate10) revert PriceOutOfBand();
    }
}
