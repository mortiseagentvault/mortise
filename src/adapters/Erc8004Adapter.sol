// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";

/// @notice The ERC-8004 IdentityRegistry calls this adapter emits.
interface IIdentityRegistry {
    function register(string memory agentURI) external returns (uint256 agentId);
    function setMetadata(uint256 agentId, string memory metadataKey, bytes memory metadataValue) external;
    function setAgentURI(uint256 agentId, string calldata newURI) external;
}

/// @title Erc8004Adapter
/// @notice Gives the vault an ERC-8004 agent identity: registers one, owned by the vault, and keeps its URI and
/// metadata up to date. The registry pays the identity NFT to the caller, so the vault owns it, and records the
/// vault as the identity's agent wallet. No call can transfer or approve the identity, or point its agent wallet
/// anywhere else: setAgentWallet and unsetAgentWallet are not among the calls this adapter emits.
/// @dev Action data: abi.encode(Op op, uint256 agentId, string text, string key, bytes value): Register (text =
/// agent URI), SetUri (agentId, text = new URI), SetMetadata (agentId, key, value; the registry refuses the
/// reserved agentWallet key). The market is IDENTITY. No token moves. The registry is an upgradeable contract run
/// by its owner.
contract Erc8004Adapter is IMortiseAdapter {
    enum Op {
        Register,
        SetUri,
        SetMetadata
    }

    address public constant REGISTRY = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    bytes32 public constant IDENTITY = keccak256("erc8004.identity");

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](3);
        r[0] = CallRule(REGISTRY, IIdentityRegistry.register.selector);
        r[1] = CallRule(REGISTRY, IIdentityRegistry.setAgentURI.selector);
        r[2] = CallRule(REGISTRY, IIdentityRegistry.setMetadata.selector);
    }

    function plan(address, bytes calldata data) external pure returns (Plan memory p) {
        (Op op, uint256 agentId, string memory text, string memory key, bytes memory value) =
            abi.decode(data, (Op, uint256, string, string, bytes));
        p.market = IDENTITY;
        p.calls = new Execution[](1);
        if (op == Op.Register) {
            p.calls[0] = Execution(REGISTRY, 0, abi.encodeCall(IIdentityRegistry.register, (text)));
        } else if (op == Op.SetUri) {
            p.calls[0] = Execution(REGISTRY, 0, abi.encodeCall(IIdentityRegistry.setAgentURI, (agentId, text)));
        } else {
            p.calls[0] = Execution(REGISTRY, 0, abi.encodeCall(IIdentityRegistry.setMetadata, (agentId, key, value)));
        }
        p.tokens = new address[](0);
    }
}
