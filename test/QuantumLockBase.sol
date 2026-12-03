// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib, CALLTYPE_STATIC} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_VALIDATOR, MODULE_TYPE_FALLBACK, MODULE_TYPE_HOOK} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {Roots} from "./Roots.sol";
import {QuantumKeys} from "./QuantumKeys.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface IERC1271Vault {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @notice The quantum lock on a Robinhood Chain fork, against the real Safe, Safe7579 and EntryPoint, with the
/// existing Setup and Factory code deployed again for the lock: a vault born locked, an ECDSA vault from the old
/// factory, and the helpers that sign and send root operations.
abstract contract QuantumLockBase is QuantumKeys {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant SENTINEL = address(1);

    MortiseQuantumLock internal lock;
    MortiseGate internal gate;
    MortiseSubVaults internal subVaults;
    MortiseSigner internal signer;
    MortiseTimelock internal timelock;
    MortiseFactory internal factory;
    MortiseRootValidator internal oldValidator;
    MortiseFactory internal oldFactory;

    address internal root;
    uint256 internal rootPk;
    address internal bundler;
    address internal vault;

    function setUp() public virtual {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        _loadQuantumKeys();

        gate = new MortiseGate();
        subVaults = new MortiseSubVaults(address(gate));
        lock = new MortiseQuantumLock(address(gate), address(subVaults));
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = new MortiseFactory(address(new MortiseSetup(address(lock), address(gate))));
        oldValidator = new MortiseRootValidator();
        oldFactory = new MortiseFactory(address(new MortiseSetup(address(oldValidator), address(gate))));

        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_lockRoot(root, "owner"), 1);
        vm.deal(vault, 10 ether);
    }

    /// @dev An ECDSA vault from the old factory moved to the lock in one root operation signed by its ECDSA root.
    function _migrateToLock() internal returns (address old) {
        old = oldFactory.createVault(Roots.ecdsa(root), 2);
        vm.deal(old, 1 ether);
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(
            old,
            0,
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(lock), _lockRoot(root, "owner"))
            )
        );
        // Safe7579 lists validators newest first, so the old validator comes right after the lock.
        calls[1] = Execution(
            old,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule,
                (MODULE_TYPE_VALIDATOR, address(oldValidator), abi.encode(address(lock), ""))
            )
        );
        PackedUserOperation memory op = _opWith(old, address(oldValidator), _batch(calls));
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, "");
    }

    function _id(string memory name) internal view returns (bytes16 id) {
        (id,) = _quantumKey(name);
    }

    function _root(string memory name) internal view returns (bytes32 r) {
        (, r) = _quantumKey(name);
    }

    function _setAgent(address agent) internal view returns (bytes memory) {
        return _single(address(gate), abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
    }

    function _single(address target, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, 0, data))
        );
    }

    function _batch(Execution[] memory calls) internal pure returns (bytes memory) {
        return abi.encodeCall(IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(calls)));
    }

    function _signerInstalls(address account) internal view returns (Execution[] memory calls) {
        calls = new Execution[](2);
        calls[0] = Execution(
            account, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""))
        );
        calls[1] = Execution(
            account,
            0,
            abi.encodeCall(
                IERC7579Account.installModule,
                (
                    MODULE_TYPE_FALLBACK,
                    address(signer),
                    abi.encode(MortiseSigner.eip712Domain.selector, CALLTYPE_STATIC, bytes(""))
                )
            )
        );
    }

    function _op(address sender, bytes memory callData) internal view returns (PackedUserOperation memory) {
        return _opWith(sender, address(lock), callData);
    }

    function _opWith(address sender, address nonceValidator, bytes memory callData)
        internal
        view
        returns (PackedUserOperation memory)
    {
        return PackedUserOperation({
            sender: sender,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(sender, nonceValidator),
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32((uint256(2_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 150_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
    }

    function _rootRuns(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1) internal {
        _handle(_hybrid(account, callData, key, q0, q1), "");
    }

    function _rootRunsBatch(address account, Execution[] memory calls, string memory key, uint256 q0, uint256 q1)
        internal
    {
        _handle(_hybrid(account, _batch(calls), key, q0, q1), "");
    }

    function _rootFails(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1) internal {
        _handle(_hybrid(account, callData, key, q0, q1), _aa24());
    }

    function _hybrid(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _op(account, callData);
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign(key, q0, q1, abi.encodePacked(h)), _sign(rootPk, ECDSA.toEthSignedMessageHash(h)));
    }

    function _hybridWith(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1, uint256 pk)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _op(account, callData);
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign(key, q0, q1, abi.encodePacked(h)), _sign(pk, ECDSA.toEthSignedMessageHash(h)));
    }

    /// @dev Paymaster-only mode, then the timelock with a 7-day delay, using owner indices 0 and 1.
    function _timelockOn() internal returns (SponsorPaymaster sponsor) {
        sponsor = new SponsorPaymaster(vault);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));
        _rootRuns(
            vault, _single(address(lock), abi.encodeCall(MortiseQuantumLock.setPaymasterOnly, (true))), "owner", 0, 0
        );
        _sponsored(
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.installModule,
                    (MODULE_TYPE_HOOK, address(timelock), abi.encode(uint32(7 days), new address[](0)))
                )
            ),
            sponsor,
            "owner",
            0,
            1,
            ""
        );
    }

    function _sponsored(
        bytes memory callData,
        SponsorPaymaster sponsor,
        string memory key,
        uint256 q0,
        uint256 q1,
        bytes memory expectedRevert
    ) internal {
        PackedUserOperation memory op = _op(vault, callData);
        op.paymasterAndData = abi.encodePacked(address(sponsor), uint128(200_000), uint128(50_000));
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign(key, q0, q1, abi.encodePacked(h)), _sign(rootPk, ECDSA.toEthSignedMessageHash(h)));
        _handle(op, expectedRevert);
    }

    function _aa24() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error");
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
}
