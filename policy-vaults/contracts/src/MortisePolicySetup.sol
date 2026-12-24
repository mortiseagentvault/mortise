// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MODULE_TYPE_VALIDATOR} from "erc7579/interfaces/IERC7579Module.sol";
import {SAFE7579, ISafe, ISafe7579Init, ModuleInit, RegistryInit} from "./interfaces/ISafe.sol";

/// @title MortisePolicySetup
/// @notice Runs inside Safe.setup through DELEGATECALL, as MortiseSetup does: enables Safe7579, then installs the policy
/// key alone, with no ERC-7484 registry. A module set at creation is the vault's for life (see MortisePolicyKey), so a
/// vault with an executor would have a second key.
contract MortisePolicySetup {
    address public immutable POLICY_KEY;
    address private immutable SELF;

    error OnlyDelegatecall();
    error NoSafe7579();
    error ZeroAddress();

    constructor(address policyKey) {
        if (policyKey == address(0)) revert ZeroAddress();
        POLICY_KEY = policyKey;
        SELF = address(this);
    }

    /// @param senderPolicyHash Install data for the policy key: abi.encode(bytes32 senderPolicyHash).
    function setup(bytes calldata senderPolicyHash) external {
        if (address(this) == SELF) revert OnlyDelegatecall();
        // Without Safe7579 the calls below would succeed doing nothing and leave a vault no one can set up.
        if (SAFE7579.code.length == 0) revert NoSafe7579();
        ISafe(address(this)).enableModule(SAFE7579);

        ModuleInit[] memory modules = new ModuleInit[](1);
        modules[0] = ModuleInit({module: POLICY_KEY, initData: senderPolicyHash, moduleType: MODULE_TYPE_VALIDATOR});
        RegistryInit memory noRegistry = RegistryInit({registry: address(0), attesters: new address[](0), threshold: 0});
        ISafe7579Init(address(this)).initializeAccount(modules, noRegistry);
    }
}
