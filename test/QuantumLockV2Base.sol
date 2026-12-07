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
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {QuantumKeys} from "./QuantumKeys.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

interface ISafe7579NonceV2 {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface IERC1271VaultV2 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @notice MortiseQuantumLockV2 on a Robinhood Chain fork, against the real Safe, Safe7579 and EntryPoint, with the
/// existing Setup and Factory code deployed again for it. HSS signatures come from the fixture keys (QuantumKeys),
/// SLH-DSA-SHA2-128s signatures from the noble post-quantum library through tools/slh/sign.mjs.
abstract contract QuantumLockV2Base is QuantumKeys {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant SENTINEL = address(1);

    MortiseQuantumLockV2 internal lock;
    SlhDsaVerifier internal slh;
    MortiseGate internal gate;
    MortiseSubVaults internal subVaults;
    MortiseSigner internal signer;
    MortiseTimelock internal timelock;
    MortiseFactory internal factory;

    address internal root;
    uint256 internal rootPk;
    address internal bundler;
    /// @dev Born locked with the "owner" HSS key only, as a first-lock vault would be.
    address internal vault;

    mapping(string name => bytes) internal slhKeys;

    function setUp() public virtual {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _setUpChain();
    }

    function _setUpChain() internal {
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        _loadQuantumKeys();

        gate = new MortiseGate();
        subVaults = new MortiseSubVaults(address(gate));
        lock = new MortiseQuantumLockV2(address(gate), address(subVaults));
        slh = new SlhDsaVerifier(63, 7, 12, 14, 4, 30);
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = new MortiseFactory(address(new MortiseSetup(address(lock), address(gate))));

        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", ""), 1);
        vm.deal(vault, 10 ether);
    }

    /*//////////////////////////////////////////////////////////////
                                 KEYS
    //////////////////////////////////////////////////////////////*/

    function _seed(string memory name) internal pure returns (bytes memory) {
        return bytes.concat(keccak256(bytes(name)), bytes16(keccak256(abi.encodePacked("slh", name))));
    }

    /// @dev SLH-DSA-SHA2-128s public key and signature of the key named `name` on `message` with `context`.
    function _slhSign(string memory name, bytes memory context, bytes memory message)
        internal
        returns (bytes memory publicKey, bytes memory signature)
    {
        string[] memory cmd = new string[](5);
        cmd[0] = "node";
        cmd[1] = "tools/slh/sign.mjs";
        cmd[2] = vm.toString(_seed(name));
        cmd[3] = vm.toString(context);
        cmd[4] = vm.toString(message);
        (publicKey, signature) = abi.decode(vm.ffi(cmd), (bytes, bytes));
        slhKeys[name] = publicKey;
    }

    function _slhPublicKey(string memory name) internal returns (bytes memory) {
        if (slhKeys[name].length == 0) _slhSign(name, "", "");
        return slhKeys[name];
    }

    /// @dev Post-quantum keys: the named HSS fixture key and the named SLH-DSA key, each left out when its name is "".
    function _pq(string memory hssName, string memory slhName)
        internal
        returns (MortiseQuantumLockV2.PqKeys memory pq)
    {
        if (bytes(hssName).length != 0) {
            (pq.lmsId, pq.lmsRoot) = _quantumKey(hssName);
        }
        if (bytes(slhName).length != 0) {
            pq.verifier = address(slh);
            pq.keyHash = keccak256(_slhPublicKey(slhName));
        }
    }

    function _id(string memory name) internal view returns (bytes16 id) {
        (id,) = _quantumKey(name);
    }

    function _root(string memory name) internal view returns (bytes32 r) {
        (, r) = _quantumKey(name);
    }

    function _members(address ecdsa) internal pure returns (MortiseQuantumLockV2.Member[] memory members) {
        members = new MortiseQuantumLockV2.Member[](1);
        members[0] = MortiseQuantumLockV2.Member(MortiseQuantumLockV2.KeyType.Ecdsa, ecdsa, bytes32(0), bytes32(0));
    }

    /// @notice Install data for the lock: one ECDSA key and the named post-quantum keys.
    function _v2Root(address ecdsa, string memory hssName, string memory slhName) internal returns (bytes memory) {
        return abi.encode(_members(ecdsa), uint256(1), _pq(hssName, slhName));
    }

    /*//////////////////////////////////////////////////////////////
                              OPERATIONS
    //////////////////////////////////////////////////////////////*/

    function _single(address target, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, 0, data))
        );
    }

    function _batch(Execution[] memory calls) internal pure returns (bytes memory) {
        return abi.encodeCall(IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(calls)));
    }

    function _setAgent(address agent) internal view returns (bytes memory) {
        return _single(address(gate), abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
    }

    function _lockCall(bytes memory data) internal view returns (bytes memory) {
        return _single(address(lock), data);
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
        return PackedUserOperation({
            sender: sender,
            nonce: ISafe7579NonceV2(SAFE7579).getNonce(sender, address(lock)),
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32((uint256(3_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 150_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
    }

    /// @dev abi.encode(keys, hss, publicKey, pqSignature) on the op hash: an HSS part when hssName is set (leaf
    /// q0 * 1024 + q1), an SLH-DSA part when slhName is set.
    function _signOp(
        PackedUserOperation memory op,
        uint256 pk,
        string memory hssName,
        uint256 q0,
        uint256 q1,
        string memory slhName
    ) internal returns (PackedUserOperation memory) {
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        bytes memory message = abi.encodePacked(h);
        bytes memory hss = bytes(hssName).length == 0 ? bytes("") : _hssSign(hssName, q0, q1, message);
        bytes memory publicKey;
        bytes memory pqSignature;
        if (bytes(slhName).length != 0) (publicKey, pqSignature) = _slhSign(slhName, lock.OP_CONTEXT(), message);
        op.signature = abi.encode(_sign(pk, ECDSA.toEthSignedMessageHash(h)), hss, publicKey, pqSignature);
        return op;
    }

    /// @dev A root operation of `account` signed by the root's ECDSA key and the named HSS key only.
    function _rootRuns(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1) internal {
        _handle(_signOp(_op(account, callData), rootPk, key, q0, q1, ""), "");
    }

    function _rootRunsBatch(address account, Execution[] memory calls, string memory key, uint256 q0, uint256 q1)
        internal
    {
        _rootRuns(account, _batch(calls), key, q0, q1);
    }

    function _rootFails(address account, bytes memory callData, string memory key, uint256 q0, uint256 q1) internal {
        _handle(_signOp(_op(account, callData), rootPk, key, q0, q1, ""), _aa24());
    }

    /// @dev A root operation signed with any mix of post-quantum keys.
    function _rootRunsWith(
        address account,
        bytes memory callData,
        string memory hssName,
        uint256 q0,
        uint256 q1,
        string memory slhName,
        bytes memory expectedRevert
    ) internal returns (uint256 gasUsed) {
        PackedUserOperation memory op = _signOp(_op(account, callData), rootPk, hssName, q0, q1, slhName);
        uint256 before = gasleft();
        _handle(op, expectedRevert);
        gasUsed = before - gasleft();
    }

    /// @dev Paymaster-only mode, then the timelock with a 7-day delay, using owner indices 0 and 1.
    function _timelockOn() internal returns (SponsorPaymaster sponsor) {
        sponsor = new SponsorPaymaster(vault);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));
        _rootRuns(vault, _lockCall(abi.encodeCall(MortiseQuantumLockV2.setPaymasterOnly, (true))), "owner", 0, 0);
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
        _handle(_signOp(op, rootPk, key, q0, q1, ""), expectedRevert);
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
