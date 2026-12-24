// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortisePolicyKey} from "../src/MortisePolicyKey.sol";
import {MortisePolicySetup} from "../src/MortisePolicySetup.sol";
import {PolicyStore} from "../src/PolicyStore.sol";
import {VerifierRecord} from "./VerifierRecord.sol";

/// @notice Policy vaults on the live chain's own code of Safe, Safe7579, the EntryPoint and the history contract, with
/// real headers of Robinhood Chain. A proven statement is marked in a stand-in verifier (`VerifierRecord`): `e2e.py` proves
/// them with the real one.
abstract contract PolicyVaultBase is Test {
    using stdJson for string;

    struct Header {
        bytes rlp;
        bytes32 hash;
        uint256 number;
        bytes32 stateRoot;
        uint256 timestamp;
    }

    address internal constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;
    IEntryPoint internal constant ENTRY = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant STORE = 0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65;
    address internal constant VERIFIER = address(uint160(uint256(keccak256("verifier"))));
    bytes32 internal constant USER_OPERATION_EVENT =
        keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    /// @dev What a vault holds, and the key it hides.
    bytes32 internal constant HASH = keccak256("sender policy hash");
    bytes32 internal constant KEY = keccak256("policy key");

    Header[] internal headers;
    PolicyStore internal store;
    MortisePolicyKey internal policyKey;
    MortiseFactory internal factory;
    address internal vault;

    function setUp() public virtual {
        vm.chainId(4663);
        string memory codes = vm.readFile("test/fixtures/codes.json");
        string[7] memory names =
            ["singleton", "proxyFactory", "safe7579", "safe7579Util", "entryPoint", "senderCreator", "history"];
        for (uint256 i; i < names.length; ++i) {
            string memory at = string.concat(".", names[i]);
            vm.etch(codes.readAddress(string.concat(at, ".address")), codes.readBytes(string.concat(at, ".code")));
        }
        // ArbSys answers with the block number, which is past every header's.
        vm.etch(address(0x64), hex"435f5260205ff3");
        string memory live = vm.readFile("test/fixtures/headers.json");
        for (uint256 i; i < 4; ++i) {
            string memory at = string.concat("[", vm.toString(i), "]");
            headers.push(
                Header({
                    rlp: live.readBytes(string.concat(at, ".header")),
                    hash: live.readBytes32(string.concat(at, ".hash")),
                    number: live.readUint(string.concat(at, ".number")),
                    stateRoot: live.readBytes32(string.concat(at, ".stateRoot")),
                    timestamp: live.readUint(string.concat(at, ".timestamp"))
                })
            );
            vm.store(HISTORY, bytes32(headers[i].number % 393168), headers[i].hash);
        }
        vm.roll(headers[0].number + 200);
        vm.warp(headers[0].timestamp + 20);

        deployCodeTo("VerifierRecord.sol", VERIFIER);
        deployCodeTo("PolicyStore.sol", abi.encode(VERIFIER), STORE);
        store = PolicyStore(STORE);
        policyKey = new MortisePolicyKey(STORE);
        factory = new MortiseFactory(address(new MortisePolicySetup(address(policyKey))));
        vault = factory.createVault(abi.encode(HASH), 0);
        vm.deal(vault, 10 ether);
    }

    function _prove(bytes32 statement) internal {
        vm.store(VERIFIER, keccak256(abi.encode(statement, 0)), bytes32(uint256(1)));
    }

    function _single(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return _execute(bytes32(0), abi.encodePacked(target, value, data));
    }

    function _batch(Execution[] memory calls) internal pure returns (bytes memory) {
        return _execute(bytes32(uint256(1) << 248), abi.encode(calls));
    }

    function _execute(bytes32 mode, bytes memory calls) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IERC7579Account.execute.selector, mode, calls);
    }

    function _op(bytes memory callData) internal view returns (PackedUserOperation memory op) {
        uint192 key = uint192(uint256(uint160(address(policyKey))) << 32);
        op.sender = vault;
        op.nonce = ENTRY.getNonce(vault, key);
        op.callData = callData;
        op.accountGasLimits = bytes32(uint256(2_000_000) << 128 | 2_000_000);
        op.preVerificationGas = 100_000;
        op.gasFees = bytes32(uint256(1 gwei) << 128 | 1 gwei);
        op.signature = abi.encode(headers[0].rlp, bytes32(0));
    }

    /// @dev Whatever the calls are, proves that the policy approved them, and hands them to the EntryPoint.
    function _approved(bytes memory callData) internal returns (PackedUserOperation memory op) {
        op = _op(callData);
        _prove(policyKey.statementOf(vault, ENTRY.getUserOpHash(op), headers[0].stateRoot, 0));
    }

    /// @dev Runs the operation, and says whether its calls succeeded.
    function _run(PackedUserOperation memory op) internal returns (bool success) {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.recordLogs();
        vm.prank(tx.origin);
        ENTRY.handleOps(ops, payable(address(0xBEEF)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Vm.Log memory last = logs[logs.length - 1];
        assertEq(last.topics[0], USER_OPERATION_EVENT);
        (, success,,) = abi.decode(last.data, (uint256, bool, uint256, uint256));
    }

    function _handle(PackedUserOperation memory op) internal {
        assertTrue(_run(op));
    }

    function _refused(PackedUserOperation memory op, string memory reason) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.expectRevert(abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, reason));
        vm.prank(tx.origin);
        ENTRY.handleOps(ops, payable(address(0xBEEF)));
    }
}
