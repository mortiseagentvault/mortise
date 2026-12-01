// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve, IPermit2Approve} from "../interfaces/IApprovals.sol";
import {PoolKey} from "./UniswapV4Adapter.sol";

interface IPositionManager {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function getPoolAndPositionInfo(uint256 tokenId) external view returns (PoolKey memory poolKey, uint256 info);
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface IPoolManagerSlots {
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IMinRateLp {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title UniswapV4LiquidityAdapter
/// @notice Opens, adds to, takes from and closes Uniswap v4 positions through the official PositionManager.
/// Positions are always owned by the vault, and whatever a position pays out goes to the vault.
/// @dev The LP price band: every action needs the pool's price inside the floors the vault set in the Gate for
/// both directions of the pair (minRate(token0, token1) and minRate(token1, token0)), so liquidity is never
/// added or taken at a price the owner did not accept. The band is as wide as those floors allow, and an agent
/// can trade the pool to its edge before adding, so floors for an LP pair should sit close to the market. When
/// the price leaves the band, only the root can take liquidity out. Input approvals are reset to zero in the
/// same plan.
/// Action data: abi.encode(Op op, bytes args), where args is abi.encode(Mint) for Mint, abi.encode(Change)
/// for Increase and Decrease (a Decrease of liquidity 0 collects fees), and abi.encode(uint256 tokenId,
/// uint128 amount0Min, uint128 amount1Min) for Burn. The market is the PoolId.
contract UniswapV4LiquidityAdapter is IMortiseAdapter {
    enum Op {
        Mint,
        Increase,
        Decrease,
        Burn
    }

    address public constant POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    address public constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // v4-periphery action codes.
    uint8 private constant INCREASE_LIQUIDITY = 0x00;
    uint8 private constant DECREASE_LIQUIDITY = 0x01;
    uint8 private constant MINT_POSITION = 0x02;
    uint8 private constant BURN_POSITION = 0x03;
    uint8 private constant TAKE_PAIR = 0x11;
    uint8 private constant CLOSE_CURRENCY = 0x12;
    uint8 private constant SWEEP = 0x14;
    uint256 private constant POOLS_SLOT = 6;
    uint256 private constant Q96 = 2 ** 96;

    /// @notice Mint arguments; amount0 and amount1 are the most the position may take.
    struct Mint {
        PoolKey key;
        int24 tickLower;
        int24 tickUpper;
        uint256 liquidity;
        uint128 amount0;
        uint128 amount1;
    }

    /// @notice Increase arguments (amounts are maximums) or Decrease arguments (amounts are minimums).
    struct Change {
        uint256 tokenId;
        uint256 liquidity;
        uint128 amount0;
        uint128 amount1;
    }

    address public immutable GATE;

    error ZeroAddress();
    error NotVaultPosition(uint256 tokenId);
    error NoPriceBand(address token0, address token1);
    error PriceOutOfBand();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(POSITION_MANAGER, IPositionManager.modifyLiquidities.selector);
        r[1] = CallRule(PERMIT2, IPermit2Approve.approve.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, bytes memory args) = abi.decode(data, (Op, bytes));
        PoolKey memory key;
        if (op == Op.Mint) (key, p.calls) = _mint(vault, abi.decode(args, (Mint)));
        else if (op == Op.Increase) (key, p.calls) = _increase(vault, abi.decode(args, (Change)));
        else if (op == Op.Decrease) (key, p.calls) = _decrease(vault, abi.decode(args, (Change)));
        else (key, p.calls) = _burn(vault, args);
        _checkBand(vault, key);
        p.market = keccak256(abi.encode(key));
        p.tokens = new address[](2);
        p.tokens[0] = key.currency0;
        p.tokens[1] = key.currency1;
    }

    function _mint(address vault, Mint memory m) private view returns (PoolKey memory, Execution[] memory) {
        bytes memory params =
            abi.encode(m.key, m.tickLower, m.tickUpper, m.liquidity, m.amount0, m.amount1, vault, bytes(""));
        return (m.key, _payingCalls(m.key, m.amount0, m.amount1, _modify(_add(m.key, MINT_POSITION, params, vault))));
    }

    function _increase(address vault, Change memory c) private view returns (PoolKey memory key, Execution[] memory) {
        key = _vaultPosition(vault, c.tokenId);
        bytes memory params = abi.encode(c.tokenId, c.liquidity, c.amount0, c.amount1, bytes(""));
        return (key, _payingCalls(key, c.amount0, c.amount1, _modify(_add(key, INCREASE_LIQUIDITY, params, vault))));
    }

    function _decrease(address vault, Change memory c) private view returns (PoolKey memory key, Execution[] memory) {
        key = _vaultPosition(vault, c.tokenId);
        bytes memory params = abi.encode(c.tokenId, c.liquidity, c.amount0, c.amount1, bytes(""));
        return (key, _single(_modify(_remove(key, DECREASE_LIQUIDITY, params, vault))));
    }

    function _burn(address vault, bytes memory args) private view returns (PoolKey memory key, Execution[] memory) {
        (uint256 tokenId, uint128 min0, uint128 min1) = abi.decode(args, (uint256, uint128, uint128));
        key = _vaultPosition(vault, tokenId);
        bytes memory params = abi.encode(tokenId, min0, min1, bytes(""));
        return (key, _single(_modify(_remove(key, BURN_POSITION, params, vault))));
    }

    function _modify(bytes memory unlock) private view returns (bytes memory) {
        return abi.encodeCall(IPositionManager.modifyLiquidities, (unlock, block.timestamp));
    }

    /// @dev CLOSE_CURRENCY settles each currency the vault owes from the vault, or takes it to the vault when
    /// fees the position earned exceed what it owes. ETH the pool did not take is swept back to the vault.
    function _add(PoolKey memory key, uint8 action, bytes memory params, address vault)
        private
        pure
        returns (bytes memory)
    {
        bool eth = key.currency0 == address(0);
        bytes[] memory all = new bytes[](eth ? 4 : 3);
        all[0] = params;
        all[1] = abi.encode(key.currency0);
        all[2] = abi.encode(key.currency1);
        if (eth) {
            all[3] = abi.encode(address(0), vault);
            return abi.encode(abi.encodePacked(action, CLOSE_CURRENCY, CLOSE_CURRENCY, SWEEP), all);
        }
        return abi.encode(abi.encodePacked(action, CLOSE_CURRENCY, CLOSE_CURRENCY), all);
    }

    /// @dev What the position pays out is taken to the vault.
    function _remove(PoolKey memory key, uint8 action, bytes memory params, address vault)
        private
        pure
        returns (bytes memory)
    {
        bytes[] memory all = new bytes[](2);
        all[0] = params;
        all[1] = abi.encode(key.currency0, key.currency1, vault);
        return abi.encode(abi.encodePacked(action, TAKE_PAIR), all);
    }

    function _vaultPosition(address vault, uint256 tokenId) private view returns (PoolKey memory key) {
        if (IPositionManager(POSITION_MANAGER).ownerOf(tokenId) != vault) revert NotVaultPosition(tokenId);
        // The position info (ticks, subscriber) is not needed; the PositionManager checks it.
        // forge-lint: disable-next-line(unused-return)
        (key,) = IPositionManager(POSITION_MANAGER).getPoolAndPositionInfo(tokenId);
    }

    /// @dev The pool price must satisfy the Gate's floor in both directions of the pair. sqrtPriceX96 is the
    /// square root of token1 per token0 in raw units; a floor is the minimum raw out per 1e36 raw in.
    function _checkBand(address vault, PoolKey memory key) private view {
        uint256 rate01 = IMinRateLp(GATE).minRate(vault, key.currency0, key.currency1);
        uint256 rate10 = IMinRateLp(GATE).minRate(vault, key.currency1, key.currency0);
        if (rate01 == 0 || rate10 == 0) revert NoPriceBand(key.currency0, key.currency1);
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), POOLS_SLOT));
        uint256 sqrtPriceX96 = uint160(uint256(IPoolManagerSlots(POOL_MANAGER).extsload(slot)));
        if (sqrtPriceX96 == 0) revert PriceOutOfBand();
        uint256 price01 =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(1e36, sqrtPriceX96, Q96), sqrtPriceX96, Q96);
        uint256 price10 =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(1e36, Q96, sqrtPriceX96), Q96, sqrtPriceX96);
        if (price01 < rate01 || price10 < rate10) revert PriceOutOfBand();
    }

    /// @dev ETH is sent as call value. Each ERC-20 is approved to Permit2 and through Permit2 to the
    /// PositionManager for its maximum, and both approvals are set back to zero after the call.
    function _payingCalls(PoolKey memory key, uint128 max0, uint128 max1, bytes memory call)
        private
        pure
        returns (Execution[] memory calls)
    {
        bool eth = key.currency0 == address(0);
        calls = new Execution[](eth ? 5 : 9);
        uint256 i = 0;
        if (!eth) {
            calls[i++] = Execution(key.currency0, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, max0)));
            calls[i++] = Execution(
                PERMIT2, 0, abi.encodeCall(IPermit2Approve.approve, (key.currency0, POSITION_MANAGER, max0, 0))
            );
        }
        calls[i++] = Execution(key.currency1, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, max1)));
        calls[i++] =
            Execution(PERMIT2, 0, abi.encodeCall(IPermit2Approve.approve, (key.currency1, POSITION_MANAGER, max1, 0)));
        calls[i++] = Execution(POSITION_MANAGER, eth ? max0 : 0, call);
        if (!eth) {
            calls[i++] =
                Execution(PERMIT2, 0, abi.encodeCall(IPermit2Approve.approve, (key.currency0, POSITION_MANAGER, 0, 0)));
            calls[i++] = Execution(key.currency0, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, 0)));
        }
        calls[i++] =
            Execution(PERMIT2, 0, abi.encodeCall(IPermit2Approve.approve, (key.currency1, POSITION_MANAGER, 0, 0)));
        calls[i] = Execution(key.currency1, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, 0)));
    }

    function _single(bytes memory call) private pure returns (Execution[] memory calls) {
        calls = new Execution[](1);
        calls[0] = Execution(POSITION_MANAGER, 0, call);
    }
}
