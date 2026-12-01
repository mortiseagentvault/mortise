// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";

/// @notice One step proposed by an agent or a catalog module: which adapter, and its input.
struct Action {
    address adapter;
    bytes data;
}

// Rule target that matches any token the plan declares in `tokens` (never ETH, which is not a call target).
address constant ANY_TOKEN = address(0);
// Rule target that matches any other vault in the acting vault's family.
address constant ANY_FAMILY_VAULT = address(1);

/// @notice A call shape an adapter may emit: a target (or ANY_TOKEN, ANY_FAMILY_VAULT) and a selector.
/// The selector bytes4(0) matches empty calldata only; the Gate refuses call data that starts with four zero bytes.
struct CallRule {
    address target;
    bytes4 selector;
}

/// @notice What an adapter returns for one action.
/// @param market Identifier the vault must have allowed for this adapter (pool key or market id).
/// @param calls Calls the vault will make, in order. Each must match one of the adapter's rules.
/// @param tokens Every token the calls can move; address(0) stands for ETH.
/// @param isSwap True when the action sells swapIn for swapOut; the Gate then checks the price floor.
/// @param swapIn Token sold (address(0) for ETH).
/// @param swapOut Token bought (address(0) for ETH).
struct Plan {
    bytes32 market;
    Execution[] calls;
    address[] tokens;
    bool isSwap;
    address swapIn;
    address swapOut;
}

interface IMortiseAdapter {
    /// @notice The only call shapes this adapter ever emits. The Gate rejects any other call.
    function rules() external view returns (CallRule[] memory);

    function plan(address vault, bytes calldata data) external view returns (Plan memory);
}

interface IMortiseModule {
    /// @notice Returns the actions to run now and the module's next state. Called with STATICCALL.
    /// @param caller The address that called the Gate's trigger, so a module can name who may run it.
    function propose(address vault, address caller, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState);
}
