// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {CallRule} from "../src/interfaces/IMortise.sol";
import {LiveVault} from "./LiveVault.sol";
import {Erc8004Adapter} from "../src/adapters/Erc8004Adapter.sol";

interface IIdentityView {
    function ownerOf(uint256 agentId) external view returns (address);
    function tokenURI(uint256 agentId) external view returns (string memory);
    function getAgentWallet(uint256 agentId) external view returns (address);
    function getMetadata(uint256 agentId, string memory key) external view returns (bytes memory);
}

/// @notice Erc8004Adapter against the live Gate and the real ERC-8004 IdentityRegistry on Robinhood Chain.
contract MortiseErc8004ForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128560000;
    bytes32 internal constant REGISTERED = keccak256("Registered(uint256,string,address)");

    Erc8004Adapter internal identity;
    IIdentityView internal registry;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        identity = new Erc8004Adapter();
        registry = IIdentityView(identity.REGISTRY());
        _enableAgent(address(identity));
        _listMarket(address(identity), identity.IDENTITY());
    }

    function _act(Erc8004Adapter.Op op, uint256 agentId, string memory text, string memory key, bytes memory value)
        internal
    {
        _run(address(identity), abi.encode(op, agentId, text, key, value));
    }

    function _register(string memory uri) internal returns (uint256 agentId) {
        vm.recordLogs();
        _act(Erc8004Adapter.Op.Register, 0, uri, "", "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(registry) && logs[i].topics[0] == REGISTERED) {
                return uint256(logs[i].topics[1]);
            }
        }
        revert("no Registered event");
    }

    function test_RegisterOwnedByTheVault() public {
        uint256 agentId = _register("ipfs://agent-card");
        assertEq(registry.ownerOf(agentId), vault, "identity owned by the vault");
        assertEq(registry.getAgentWallet(agentId), vault, "agent wallet is the vault");
        assertEq(registry.tokenURI(agentId), "ipfs://agent-card", "agent URI");
    }

    function test_UpdateUriAndMetadata() public {
        uint256 agentId = _register("ipfs://v1");
        _act(Erc8004Adapter.Op.SetUri, agentId, "ipfs://v2", "", "");
        assertEq(registry.tokenURI(agentId), "ipfs://v2", "URI updated");
        _act(Erc8004Adapter.Op.SetMetadata, agentId, "", "skills", bytes("swaps,lending"));
        assertEq(registry.getMetadata(agentId, "skills"), bytes("swaps,lending"), "metadata set");
    }

    function test_RevertWhen_AgentWalletKey() public {
        uint256 agentId = _register("ipfs://v1");
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _act(Erc8004Adapter.Op.SetMetadata, agentId, "", "agentWallet", abi.encodePacked(agent));
        assertEq(registry.getAgentWallet(agentId), vault, "agent wallet unchanged");
    }

    function test_RevertWhen_SomeoneElsesIdentity() public {
        uint256 other = _register("ipfs://mine") - 1;
        assertTrue(registry.ownerOf(other) != vault, "an identity the vault does not own");
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _act(Erc8004Adapter.Op.SetUri, other, "ipfs://taken", "", "");
    }

    function test_OnlyRegisterAndUpdateCalls() public view {
        CallRule[] memory r = identity.rules();
        assertEq(r.length, 3, "three calls");
        for (uint256 i; i < r.length; ++i) {
            assertEq(r[i].target, identity.REGISTRY(), "the registry only");
        }
        assertEq(r[0].selector, bytes4(keccak256("register(string)")), "register");
        assertEq(r[1].selector, bytes4(keccak256("setAgentURI(uint256,string)")), "setAgentURI");
        assertEq(r[2].selector, bytes4(keccak256("setMetadata(uint256,string,bytes)")), "setMetadata");
    }

    function test_RevertWhen_NotListed() public {
        _listMarketOff();
        vm.expectRevert(
            abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(identity), identity.IDENTITY())
        );
        _act(Erc8004Adapter.Op.Register, 0, "ipfs://x", "", "");
    }

    function _listMarketOff() internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(identity), identity.IDENTITY(), false)));
        _rootBatch(s);
    }
}
