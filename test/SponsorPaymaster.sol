// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";

/// @notice Test paymaster that pays from its own EntryPoint deposit for one account, the way a gas sponsor
/// does for a vault in paymaster-only mode.
contract SponsorPaymaster is IPaymaster {
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    address public immutable SPONSORED;

    constructor(address sponsored) {
        SPONSORED = sponsored;
    }

    function validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32, uint256)
        external
        view
        returns (bytes memory context, uint256 validationData)
    {
        require(msg.sender == ENTRY_POINT, "only the EntryPoint");
        return ("", userOp.sender == SPONSORED ? 0 : 1);
    }

    function postOp(PostOpMode, bytes calldata, uint256, uint256) external view {
        require(msg.sender == ENTRY_POINT, "only the EntryPoint");
    }
}
