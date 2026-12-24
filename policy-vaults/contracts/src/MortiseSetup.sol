// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MODULE_TYPE_VALIDATOR, MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {SAFE7579, ISafe, ISafe7579Init, ModuleInit, RegistryInit} from "./interfaces/ISafe.sol";

/// @title MortiseSetup
/// @notice Runs inside Safe.setup through DELEGATECALL: enables Safe7579, then installs the root
/// validator and the Gate with no ERC-7484 registry.
contract MortiseSetup {
    address public immutable ROOT_VALIDATOR;
    address public immutable GATE;
    address private immutable SELF;

    error OnlyDelegatecall();
    error NoSafe7579();
    error ZeroAddress();

    constructor(address rootValidator, address gate) {
        if (rootValidator == address(0) || gate == address(0)) revert ZeroAddress();
        ROOT_VALIDATOR = rootValidator;
        GATE = gate;
        SELF = address(this);
    }

    /// @param rootKey Install data for the root validator: abi.encode(Member[] members, uint256 threshold).
    function setup(bytes calldata rootKey) external {
        if (address(this) == SELF) revert OnlyDelegatecall();
        // Without Safe7579 the calls below would succeed doing nothing and leave a vault no one can set up.
        if (SAFE7579.code.length == 0) revert NoSafe7579();
        ISafe(address(this)).enableModule(SAFE7579);

        ModuleInit[] memory modules = new ModuleInit[](2);
        modules[0] = ModuleInit({module: ROOT_VALIDATOR, initData: rootKey, moduleType: MODULE_TYPE_VALIDATOR});
        modules[1] = ModuleInit({module: GATE, initData: "", moduleType: MODULE_TYPE_EXECUTOR});
        RegistryInit memory noRegistry = RegistryInit({registry: address(0), attesters: new address[](0), threshold: 0});
        ISafe7579Init(address(this)).initializeAccount(modules, noRegistry);
    }
}
