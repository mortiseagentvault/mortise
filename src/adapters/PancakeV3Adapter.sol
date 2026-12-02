// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve, IPermit2Approve} from "../interfaces/IApprovals.sol";

interface IPancakeRouterV3 {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPancakeV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IMinRatePancakeV3 {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @notice Action data of PancakeV3Adapter; address(0) is ETH.
struct PancakeV3Swap {
    address tokenIn;
    address tokenOut;
    uint24 fee;
    uint128 amountIn;
    uint128 amountOutMinimum;
}

/// @title PancakeV3Adapter
/// @notice Exact-input single-pool swaps on PancakeSwap v3 through the PancakeSwap Universal Router. ETH is wrapped and
/// unwrapped inside the router, the output always goes to the vault, the input approval is exact and spent
/// in the same call, and the minimum output is never below the floor the vault set in the Gate.
/// @dev Action data: abi.encode(PancakeV3Swap). The market is the pool address from the PancakeSwap v3 factory.
/// PancakeSwap runs its own Permit2 on this chain, so the router allowance goes through that one.
contract PancakeV3Adapter is IMortiseAdapter {
    address public constant UNIVERSAL_ROUTER = 0x57fc55F719DF19B4b90A03F9D78E1177D002E504;
    address public constant PERMIT2 = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
    address public constant FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    // PancakeSwap Universal Router commands and its recipient for "the router itself".
    bytes1 private constant V3_SWAP_EXACT_IN = 0x00;
    bytes1 private constant WRAP_ETH = 0x0b;
    bytes1 private constant UNWRAP_WETH = 0x0c;
    address private constant ADDRESS_THIS = address(2);

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error NoPool();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(UNIVERSAL_ROUTER, IPancakeRouterV3.execute.selector);
        r[1] = CallRule(PERMIT2, IPermit2Approve.approve.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        PancakeV3Swap memory s = abi.decode(data, (PancakeV3Swap));
        if (s.amountIn == 0) revert ZeroAmount();
        (bytes memory path, address pool) = _path(s.tokenIn, s.tokenOut, s.fee);
        uint128 minOut = _minOut(vault, s.tokenIn, s.tokenOut, s.amountIn, s.amountOutMinimum);
        bytes memory swap = _swapCall(vault, s, path, minOut);

        p.market = bytes32(uint256(uint160(pool)));
        p.calls = _calls(s.tokenIn, s.amountIn, swap);
        p.tokens = new address[](2);
        p.tokens[0] = s.tokenIn;
        p.tokens[1] = s.tokenOut;
        p.isSwap = true;
        p.swapIn = s.tokenIn;
        p.swapOut = s.tokenOut;
    }

    /// @dev The one-pool path in WETH terms, and the pool the official factory holds for it.
    function _path(address tokenIn, address tokenOut, uint24 fee)
        private
        view
        returns (bytes memory path, address pool)
    {
        address poolIn = tokenIn == address(0) ? WETH : tokenIn;
        address poolOut = tokenOut == address(0) ? WETH : tokenOut;
        if (poolIn == poolOut) revert SameToken();
        pool = IPancakeV3Factory(FACTORY).getPool(poolIn, poolOut, fee);
        if (pool == address(0)) revert NoPool();
        path = abi.encodePacked(poolIn, fee, poolOut);
    }

    /// @dev The Gate's floor is the minimum tokenOut per 1e36 raw units of tokenIn.
    function _minOut(address vault, address tokenIn, address tokenOut, uint128 amountIn, uint128 amountOutMinimum)
        private
        view
        returns (uint128)
    {
        uint256 floor =
            FixedPointMathLib.mulDivUp(amountIn, IMinRatePancakeV3(GATE).minRate(vault, tokenIn, tokenOut), 1e36);
        return floor > amountOutMinimum ? SafeCastLib.toUint128(floor) : amountOutMinimum;
    }

    /// @dev ETH in: WRAP_ETH into the router, then swap paid by the router. ERC-20 in: swap paid by the
    /// vault through Permit2. ETH out: swap into the router, then UNWRAP_WETH of at least minOut to the vault.
    function _swapCall(address vault, PancakeV3Swap memory s, bytes memory path, uint128 minOut)
        private
        view
        returns (bytes memory)
    {
        bool ethIn = s.tokenIn == address(0);
        bool ethOut = s.tokenOut == address(0);
        // ETH input is wrapped first and any WETH a partial fill leaves is unwrapped back to the vault after;
        // ETH output is unwrapped to the vault. Both cannot hold, since ETH and WETH share no pool.
        uint256 n = 1 + (ethIn ? 2 : 0) + (ethOut ? 1 : 0);
        bytes memory commands = new bytes(n);
        bytes[] memory inputs = new bytes[](n);
        uint256 i = 0;
        if (ethIn) {
            commands[i] = WRAP_ETH;
            inputs[i++] = abi.encode(ADDRESS_THIS, uint256(s.amountIn));
        }
        commands[i] = V3_SWAP_EXACT_IN;
        inputs[i++] =
            abi.encode(ethOut ? ADDRESS_THIS : vault, uint256(s.amountIn), ethOut ? 0 : uint256(minOut), path, !ethIn);
        if (ethIn) {
            commands[i] = UNWRAP_WETH;
            inputs[i] = abi.encode(vault, uint256(0));
        }
        if (ethOut) {
            commands[i] = UNWRAP_WETH;
            inputs[i] = abi.encode(vault, uint256(minOut));
        }
        return abi.encodeCall(IPancakeRouterV3.execute, (commands, inputs, block.timestamp));
    }

    /// @dev ETH is sent as call value; an ERC-20 is approved to Permit2 and through Permit2 to the router
    /// for exactly amountIn, both spent by the swap.
    function _calls(address tokenIn, uint128 amountIn, bytes memory swap)
        private
        pure
        returns (Execution[] memory calls)
    {
        if (tokenIn == address(0)) {
            calls = new Execution[](1);
            calls[0] = Execution(UNIVERSAL_ROUTER, amountIn, swap);
            return calls;
        }
        calls = new Execution[](3);
        calls[0] = Execution(tokenIn, 0, abi.encodeCall(IERC20Approve.approve, (PERMIT2, amountIn)));
        calls[1] =
            Execution(PERMIT2, 0, abi.encodeCall(IPermit2Approve.approve, (tokenIn, UNIVERSAL_ROUTER, amountIn, 0)));
        calls[2] = Execution(UNIVERSAL_ROUTER, 0, swap);
    }
}
