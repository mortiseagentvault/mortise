// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {Roots} from "./Roots.sol";

interface ISafe7579NonceLive {
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice Base for tests against the Mortise contracts deployed on Robinhood Chain (deployments/4663.json):
/// a fresh vault from the live factory, configured by its root through the EntryPoint like a real user.
abstract contract LiveVault is Test {
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    MortiseGate internal constant GATE = MortiseGate(0x5713DF62cFa2dACe935fc207543817dd6348b567);
    address internal constant ROOT_VALIDATOR = 0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC;
    MortiseFactory internal constant FACTORY = MortiseFactory(0xCbB00808600C62C008C9F6cd3b8A0b0a1374d3A8);
    address internal constant ETH = address(0);
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    // Safe7579 ExecutionFailed(): how a call the vault makes reverts back to the Gate.
    bytes4 internal constant EXECUTION_FAILED = 0xacfdb444;

    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;

    function _forkLive(uint256 blockNumber) internal {
        vm.createSelectFork(vm.rpcUrl("robinhood"), blockNumber);
        assertGt(SAFE7579.code.length, 0, "Safe7579 is live");
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");
        vault = FACTORY.createVault(Roots.ecdsa(root), 1);
        vm.deal(vault, 2 ether);
    }

    function _addr(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _gateCall(bytes memory data) internal pure returns (Execution memory) {
        return Execution(address(GATE), 0, data);
    }

    function _enableAgent(address adapter) internal {
        Execution[] memory s = new Execution[](2);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, adapter, true)));
        _rootBatch(s);
    }

    function _listMarket(address adapter, bytes32 market) internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (adapter, market, true)));
        _rootBatch(s);
    }

    function _setCap(address token, uint128 amount) internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, token, amount, 1 days)));
        _rootBatch(s);
    }

    function _setRate(address tokenIn, address tokenOut, uint256 rate) internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (tokenIn, tokenOut, rate)));
        _rootBatch(s);
    }

    function _run(address adapter, bytes memory data) internal returns (bytes[][] memory results) {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        results = GATE.execute(vault, actions);
    }

    function _rootBatch(Execution[] memory executions) internal {
        PackedUserOperation memory op = PackedUserOperation({
            sender: vault,
            nonce: ISafe7579NonceLive(SAFE7579).getNonce(vault, ROOT_VALIDATOR),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(executions))
            ),
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        op.signature = abi.encodePacked(r, s, v);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }
}
