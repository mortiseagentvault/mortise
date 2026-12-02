// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve, IPermit2Approve} from "../interfaces/IApprovals.sol";

/// @notice Same ABI as the PancakeSwap Infinity PoolKey; address(0) is native ETH.
struct InfinityPoolKey {
    address currency0;
    address currency1;
    address hooks;
    address poolManager;
    uint24 fee;
    bytes32 parameters;
}

/// @notice Same ABI as ICLRouterBase.CLSwapExactInputSingleParams in infinity-periphery.
struct CLSwapExactInputSingleParams {
    InfinityPoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

interface IPancakeUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IMinRateInfinity {
    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256);
}

/// @title PancakeInfinityAdapter
/// @notice Exact-input single-pool swaps on PancakeSwap Infinity CL pools through the PancakeSwap Universal
/// Router. The output goes to the vault (TAKE_ALL pays the caller), input approvals are exact and spent in the
/// same call, ETH the pool does not take is swept back to the vault, and the minimum output is never below the
/// floor the vault set in the Gate.
/// @dev Action data: abi.encode(InfinityPoolKey key, bool zeroForOne, uint128 amountIn, uint128 amountOutMinimum).
/// The market is keccak256(abi.encode(key)); only keys on the CL pool manager are accepted.
contract PancakeInfinityAdapter is IMortiseAdapter {
    address public constant UNIVERSAL_ROUTER = 0x57fc55F719DF19B4b90A03F9D78E1177D002E504;
    address public constant PERMIT2 = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
    address public constant CL_POOL_MANAGER = 0xeE04c68742e6Bf434bE8039580D2e89BBE55bc6f;

    // Universal Router command and infinity-periphery action codes.
    bytes1 private constant SWEEP = 0x04;
    bytes1 private constant INFI_SWAP = 0x10;
    uint8 private constant CL_SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 private constant SETTLE_ALL = 0x0c;
    uint8 private constant TAKE_ALL = 0x0f;

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotClPool();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(UNIVERSAL_ROUTER, IPancakeUniversalRouter.execute.selector);
        r[1] = CallRule(PERMIT2, IPermit2Approve.approve.selector);
        r[2] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (InfinityPoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 amountOutMinimum) =
            abi.decode(data, (InfinityPoolKey, bool, uint128, uint128));
        if (amountIn == 0) revert ZeroAmount();
        // The bin pool manager takes a different swap action; only CL keys are planned here.
        if (key.poolManager != CL_POOL_MANAGER) revert NotClPool();
        p.swapIn = zeroForOne ? key.currency0 : key.currency1;
        p.swapOut = zeroForOne ? key.currency1 : key.currency0;
        uint128 minOut = _minOut(vault, p.swapIn, p.swapOut, amountIn, amountOutMinimum);
        p.market = keccak256(abi.encode(key));
        p.calls = _calls(p.swapIn, amountIn, _swapCall(vault, key, zeroForOne, amountIn, minOut));
        p.tokens = new address[](2);
        p.tokens[0] = p.swapIn;
        p.tokens[1] = p.swapOut;
        p.isSwap = true;
    }

    /// @dev The Gate's floor is the minimum tokenOut per 1e36 raw units of tokenIn.
    function _minOut(address vault, address tokenIn, address tokenOut, uint128 amountIn, uint128 amountOutMinimum)
        private
        view
        returns (uint128)
    {
        uint256 floor =
            FixedPointMathLib.mulDivUp(amountIn, IMinRateInfinity(GATE).minRate(vault, tokenIn, tokenOut), 1e36);
        return floor > amountOutMinimum ? SafeCastLib.toUint128(floor) : amountOutMinimum;
    }

    /// @dev INFI_SWAP with CL_SWAP_EXACT_IN_SINGLE, SETTLE_ALL (the caller pays at most amountIn) and TAKE_ALL
    /// (the caller receives at least minOut). The caller is the vault. With ETH in, the whole amount is sent as
    /// value but SETTLE_ALL pays only what the swap took, so a SWEEP returns the rest to the vault.
    function _swapCall(address vault, InfinityPoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut)
        private
        view
        returns (bytes memory)
    {
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(CLSwapExactInputSingleParams(key, zeroForOne, amountIn, minOut, ""));
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(zeroForOne ? key.currency1 : key.currency0, uint256(minOut));
        bool ethIn = tokenIn == address(0);
        bytes[] memory inputs = new bytes[](ethIn ? 2 : 1);
        inputs[0] = abi.encode(abi.encodePacked(CL_SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL), params);
        if (!ethIn) {
            return
                abi.encodeCall(IPancakeUniversalRouter.execute, (abi.encodePacked(INFI_SWAP), inputs, block.timestamp));
        }
        // SWEEP(token, recipient, amountMin): all of the router's ETH to the vault.
        inputs[1] = abi.encode(address(0), vault, uint256(0));
        return
            abi.encodeCall(
                IPancakeUniversalRouter.execute, (abi.encodePacked(INFI_SWAP, SWEEP), inputs, block.timestamp)
            );
    }

    /// @dev Native ETH is sent as call value; an ERC-20 is approved to PancakeSwap's Permit2 and through it to
    /// the router for exactly amountIn, both spent by the swap.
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
