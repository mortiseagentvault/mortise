// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_VALIDATOR, MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {Roots} from "./Roots.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";

interface ISafeView {
    function getOwners() external view returns (address[] memory);
    function getThreshold() external view returns (uint256);
    function isModuleEnabled(address module) external view returns (bool);
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes memory signatures
    ) external payable returns (bool);
}

interface ISafe7579View {
    function isModuleInstalled(uint256 moduleType, address module, bytes calldata context) external view returns (bool);
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice Vault creation and the root path on a Robinhood Chain fork, against the real Safe, Safe7579 and
/// EntryPoint contracts.
contract MortiseVaultForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    // keccak256("fallback_manager.handler.address") in Safe v1.4.1.
    bytes32 internal constant FALLBACK_HANDLER_SLOT =
        0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;
    // The P-256 generator point, a valid public key.
    bytes32 internal constant P256_GX = 0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296;
    bytes32 internal constant P256_GY = 0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseSetup internal setupContract;
    MortiseFactory internal factory;
    address internal root;
    uint256 internal rootPk;
    address internal bundler;

    function setUp() public {
        // FORK_BLOCK pins every test to the same Robinhood Chain block.
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        assertGt(SINGLETON_FACTORY.code.length, 0, "Safe singleton factory missing");
        assertGt(address(ENTRY_POINT).code.length, 0, "EntryPoint v0.7 missing");
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        assertGt(SAFE7579.code.length, 0, "Safe7579 not at its canonical address");

        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        setupContract = new MortiseSetup(address(validator), address(gate));
        factory = new MortiseFactory(address(setupContract));
        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
    }

    function test_CreateVaultInstallsEverything() public {
        bytes memory key = _ecdsaKey(root);
        address predicted = factory.predictVault(key, 1);
        address vault = factory.createVault(key, 1);
        assertEq(vault, predicted, "predicted address");

        address[] memory owners = ISafeView(vault).getOwners();
        assertEq(owners.length, 1, "owner count");
        assertEq(owners[0], factory.SEALED_OWNER(), "sealed owner");
        assertEq(owners[0], 0x73e0Dc23cD221a48cE51F1e7A6a1Df4473eB5B9f, "sealed owner value");
        assertEq(owners[0].code.length, 0, "sealed owner has no code");
        assertEq(ISafeView(vault).getThreshold(), 1, "threshold");
        assertTrue(ISafeView(vault).isModuleEnabled(SAFE7579), "Safe7579 module");
        assertEq(vm.load(vault, FALLBACK_HANDLER_SLOT), bytes32(uint256(uint160(SAFE7579))), "fallback handler");
        assertTrue(ISafe7579View(vault).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(validator), ""), "validator");
        assertTrue(ISafe7579View(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(gate), ""), "gate");
        assertTrue(gate.installed(vault), "gate installed");

        (MortiseRootValidator.Member[] memory members, uint256 threshold) = validator.rootOf(vault);
        assertEq(members.length, 1, "one key");
        assertEq(threshold, 1, "threshold");
        assertEq(uint8(members[0].keyType), uint8(MortiseRootValidator.KeyType.Ecdsa), "key type");
        assertEq(members[0].signer, root, "root signer");

        assertEq(factory.createVault(key, 1), vault, "second call returns the same vault");
    }

    function test_CreatePasskeyVault() public {
        address vault = factory.createVault(Roots.passkey(P256_GX, P256_GY), 2);
        (MortiseRootValidator.Member[] memory members,) = validator.rootOf(vault);
        assertEq(uint8(members[0].keyType), uint8(MortiseRootValidator.KeyType.Passkey), "key type");
        assertEq(members[0].x, P256_GX, "x");
        assertEq(members[0].y, P256_GY, "y");
    }

    function test_RevertWhen_RootKeyInvalid() public {
        bytes32 offCurveY = bytes32(uint256(P256_GY) + 1);
        vm.expectRevert();
        factory.createVault(Roots.passkey(P256_GX, offCurveY), 3);
        vm.expectRevert();
        factory.createVault(Roots.single(MortiseRootValidator.KeyType.Ecdsa, address(0), bytes32(0), bytes32(0)), 3);
        vm.expectRevert();
        factory.createVault(Roots.single(MortiseRootValidator.KeyType.Ecdsa, root, P256_GX, bytes32(0)), 3);
    }

    function test_RevertWhen_SetupCalledDirectly() public {
        vm.expectRevert(MortiseSetup.OnlyDelegatecall.selector);
        setupContract.setup(_ecdsaKey(root));
    }

    function test_RootUserOpChangesSettings() public {
        address vault = factory.createVault(_ecdsaKey(root), 4);
        vm.deal(vault, 1 ether);
        address agent = makeAddr("agent");

        PackedUserOperation memory op = _userOp(
            vault, address(validator), address(gate), abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max))
        );
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, "");
        assertTrue(gate.isAgent(vault, agent), "agent set by root");
    }

    function test_RevertWhen_UserOpSignedByOtherKey() public {
        address vault = factory.createVault(_ecdsaKey(root), 5);
        vm.deal(vault, 1 ether);
        (, uint256 intruderPk) = makeAddrAndKey("intruder");

        PackedUserOperation memory op = _userOp(
            vault,
            address(validator),
            address(gate),
            abi.encodeCall(MortiseGate.setAgent, (makeAddr("agent"), type(uint64).max))
        );
        op.signature = _sign(intruderPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_UserOpUsesSafeOwnerPath() public {
        address vault = factory.createVault(_ecdsaKey(root), 6);
        vm.deal(vault, 1 ether);
        (, uint256 intruderPk) = makeAddrAndKey("intruder");

        // Nonce key 0 selects no validator, so Safe7579 falls back to Safe's own checkSignatures.
        PackedUserOperation memory op = _userOp(
            vault,
            address(0),
            address(gate),
            abi.encodeCall(MortiseGate.setAgent, (makeAddr("agent"), type(uint64).max))
        );
        op.signature = abi.encodePacked(uint48(0), uint48(0), _sign(intruderPk, ENTRY_POINT.getUserOpHash(op)));
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_SafeTransactionSigned() public {
        address vault = factory.createVault(_ecdsaKey(root), 7);
        address sealedOwner = factory.SEALED_OWNER();
        bytes memory data = abi.encodeCall(MortiseGate.setAgent, (makeAddr("agent"), type(uint64).max));
        (, uint256 intruderPk) = makeAddrAndKey("intruder");

        // ECDSA signature from a key that is not the owner.
        vm.expectRevert(bytes("GS026"));
        _execSafe(vault, data, _sign(intruderPk, keccak256("any")));

        // Approved-hash signature naming the sealed owner.
        vm.expectRevert(bytes("GS025"));
        _execSafe(vault, data, abi.encodePacked(bytes32(uint256(uint160(sealedOwner))), bytes32(0), uint8(1)));

        // Contract signature naming the sealed owner, which has no code to answer.
        vm.expectRevert();
        _execSafe(
            vault, data, abi.encodePacked(bytes32(uint256(uint160(sealedOwner))), uint256(65), uint8(0), uint256(0))
        );
    }

    function test_RevertWhen_SettingsCalledByOthers() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, address(this)));
        gate.setAgent(makeAddr("agent"), type(uint64).max);
    }

    function _ecdsaKey(address signer) internal pure returns (bytes memory) {
        return Roots.ecdsa(signer);
    }

    function _userOp(address vault, address nonceValidator, address target, bytes memory data)
        internal
        view
        returns (PackedUserOperation memory)
    {
        return PackedUserOperation({
            sender: vault,
            nonce: ISafe7579View(SAFE7579).getNonce(vault, nonceValidator),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, 0, data))
            ),
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(1_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _handle(PackedUserOperation memory op, bytes memory expectedRevert) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        if (expectedRevert.length != 0) vm.expectRevert(expectedRevert);
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }

    function _execSafe(address vault, bytes memory data, bytes memory signatures) internal {
        ISafeView(vault)
            .execTransaction(address(gate), 0, data, 0, 0, 0, 0, address(0), payable(address(0)), signatures);
    }
}
