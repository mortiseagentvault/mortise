// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base64} from "solady/utils/Base64.sol";
import {P256} from "solady/utils/P256.sol";
import {WebAuthn} from "solady/utils/WebAuthn.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {Roots} from "./Roots.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice Passkey root keys end to end on a Robinhood Chain fork: a WebAuthn assertion signs a real userOp
/// that goes through EntryPoint, Safe7579 and the root validator. Robinhood Chain has the P-256 precompile at
/// 0x100 and the fork EVM gets it from the osaka rules; every assertion's precompile input is also sent to
/// the live chain, so the live precompile is checked on the very same bytes.
/// forge-config: default.hardfork = "osaka"
contract MortisePasskeyForkTest is Test {
    uint256 internal constant FORK_BLOCK = 125574635;
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant P256_PRECOMPILE = address(0x100);
    string internal constant RP_ID = "mortiseagentvault.xyz";
    // WebAuthn flags: user present (bit 0) and user verified (bit 2).
    bytes1 internal constant USER_PRESENT_AND_VERIFIED = 0x05;
    bytes1 internal constant USER_PRESENT_ONLY = 0x01;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    address internal vault;
    uint256 internal passkeyPk;
    bytes32 internal passkeyX;
    bytes32 internal passkeyY;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), FORK_BLOCK);
        assertTrue(P256.hasPrecompile(), "the fork EVM has no P-256 precompile");
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }

        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        bundler = makeAddr("bundler");
        passkeyPk = _p256Key("mortise passkey root");
        (passkeyX, passkeyY) = _publicKey(passkeyPk);
        vault = factory.createVault(Roots.passkey(passkeyX, passkeyY), 1);
        vm.deal(vault, 1 ether);
    }

    function test_PasskeyUserOpChangesSettings() public {
        address agent = makeAddr("agent");
        PackedUserOperation memory op = _settingsOp(agent);
        (WebAuthn.WebAuthnAuth memory auth, bytes32 messageHash) =
            _assertion(passkeyPk, ENTRY_POINT.getUserOpHash(op), USER_PRESENT_AND_VERIFIED, "webauthn.get");
        op.signature = abi.encode(auth);
        _handle(op, "");
        assertTrue(gate.isAgent(vault, agent), "passkey root changed the settings");

        // The live Robinhood Chain precompile accepts exactly the input the validator passed, and refuses it
        // with one bit of the message changed.
        assertEq(_livePrecompile(messageHash, auth.r, auth.s), abi.encode(uint256(1)), "live precompile accepts");
        assertEq(_livePrecompile(messageHash ^ bytes32(uint256(1)), auth.r, auth.s).length, 0, "live refuses");
    }

    function test_RevertWhen_PasskeyIsAnotherKey() public {
        PackedUserOperation memory op = _settingsOp(makeAddr("agent"));
        (WebAuthn.WebAuthnAuth memory auth,) = _assertion(
            _p256Key("intruder passkey"), ENTRY_POINT.getUserOpHash(op), USER_PRESENT_AND_VERIFIED, "webauthn.get"
        );
        op.signature = abi.encode(auth);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_PasskeySignedAnotherOp() public {
        PackedUserOperation memory op = _settingsOp(makeAddr("agent"));
        PackedUserOperation memory other = _settingsOp(makeAddr("other agent"));
        (WebAuthn.WebAuthnAuth memory auth,) =
            _assertion(passkeyPk, ENTRY_POINT.getUserOpHash(other), USER_PRESENT_AND_VERIFIED, "webauthn.get");
        op.signature = abi.encode(auth);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_UserNotVerified() public {
        PackedUserOperation memory op = _settingsOp(makeAddr("agent"));
        (WebAuthn.WebAuthnAuth memory auth,) =
            _assertion(passkeyPk, ENTRY_POINT.getUserOpHash(op), USER_PRESENT_ONLY, "webauthn.get");
        op.signature = abi.encode(auth);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_AssertionIsARegistration() public {
        PackedUserOperation memory op = _settingsOp(makeAddr("agent"));
        (WebAuthn.WebAuthnAuth memory auth,) =
            _assertion(passkeyPk, ENTRY_POINT.getUserOpHash(op), USER_PRESENT_AND_VERIFIED, "webauthn.create");
        op.signature = abi.encode(auth);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function test_RevertWhen_SignatureIsMalleated() public {
        PackedUserOperation memory op = _settingsOp(makeAddr("agent"));
        (WebAuthn.WebAuthnAuth memory auth,) =
            _assertion(passkeyPk, ENTRY_POINT.getUserOpHash(op), USER_PRESENT_AND_VERIFIED, "webauthn.get");
        // (r, N - s) is also a valid P-256 signature; the validator only takes the low-s form.
        auth.s = bytes32(P256.N - uint256(auth.s));
        op.signature = abi.encode(auth);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    /// @dev K7: a two-of-three root mixing a passkey and ECDSA keys. Each kind signs the same userOp.
    function test_MultisigMixesPasskeyAndEcdsa() public {
        (address a, uint256 aPk) = makeAddrAndKey("member a");
        (address b,) = makeAddrAndKey("member b");
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](3);
        members[0] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Passkey, address(0), passkeyX, passkeyY);
        members[1] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, a, bytes32(0), bytes32(0));
        members[2] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, b, bytes32(0), bytes32(0));
        address multi = factory.createVault(abi.encode(members, uint256(2)), 2);
        vm.deal(multi, 1 ether);

        address agent = makeAddr("agent");
        PackedUserOperation memory op = _settingsOpFor(multi, agent);
        bytes32 hash = ENTRY_POINT.getUserOpHash(op);
        (WebAuthn.WebAuthnAuth memory auth,) = _assertion(passkeyPk, hash, USER_PRESENT_AND_VERIFIED, "webauthn.get");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aPk, ECDSA.toEthSignedMessageHash(hash));

        MortiseRootValidator.MemberSignature[] memory one = new MortiseRootValidator.MemberSignature[](1);
        one[0] = MortiseRootValidator.MemberSignature(0, abi.encode(auth));
        op.signature = abi.encode(one);
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));

        MortiseRootValidator.MemberSignature[] memory two = new MortiseRootValidator.MemberSignature[](2);
        two[0] = MortiseRootValidator.MemberSignature(0, abi.encode(auth));
        two[1] = MortiseRootValidator.MemberSignature(1, abi.encodePacked(r, s, v));
        op.signature = abi.encode(two);
        _handle(op, "");
        assertTrue(gate.isAgent(multi, agent), "passkey and ECDSA signed together");
    }

    /// @dev A WebAuthn assertion over `challenge`, shaped like a browser's: rpIdHash, flags and a zero
    /// counter as authenticator data, and the standard client data JSON. The signature is low-s.
    function _assertion(uint256 pk, bytes32 challenge, bytes1 flags, string memory assertionType)
        internal
        pure
        returns (WebAuthn.WebAuthnAuth memory auth, bytes32 messageHash)
    {
        auth.authenticatorData = abi.encodePacked(sha256(bytes(RP_ID)), flags, uint32(0));
        auth.clientDataJSON = string.concat(
            '{"type":"',
            assertionType,
            '","challenge":"',
            Base64.encode(abi.encodePacked(challenge), true, true),
            '","origin":"https://',
            RP_ID,
            '","crossOrigin":false}'
        );
        auth.typeIndex = 1;
        // '{' + '"type":"' + type + '",' comes before '"challenge":"'.
        auth.challengeIndex = 11 + bytes(assertionType).length;
        messageHash = sha256(abi.encodePacked(auth.authenticatorData, sha256(bytes(auth.clientDataJSON))));
        (auth.r, auth.s) = vm.signP256(pk, messageHash);
        if (uint256(auth.s) > P256.N / 2) auth.s = bytes32(P256.N - uint256(auth.s));
    }

    function _livePrecompile(bytes32 messageHash, bytes32 r, bytes32 s) internal returns (bytes memory) {
        string memory input = vm.toString(abi.encodePacked(messageHash, r, s, passkeyX, passkeyY));
        string memory params =
            string.concat('[{"to":"', vm.toString(P256_PRECOMPILE), '","data":"', input, '"},"latest"]');
        return vm.rpc("robinhood", "eth_call", params);
    }

    function _p256Key(string memory label) internal pure returns (uint256 pk) {
        pk = uint256(keccak256(bytes(label))) % P256.N;
        assertTrue(pk != 0, "zero key");
    }

    function _publicKey(uint256 pk) internal pure returns (bytes32 x, bytes32 y) {
        (uint256 px, uint256 py) = vm.publicKeyP256(pk);
        return (bytes32(px), bytes32(py));
    }

    function _settingsOp(address agent) internal view returns (PackedUserOperation memory) {
        return _settingsOpFor(vault, agent);
    }

    function _settingsOpFor(address account, address agent) internal view returns (PackedUserOperation memory) {
        Execution[] memory executions = new Execution[](1);
        executions[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        return PackedUserOperation({
            sender: account,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(account, address(validator)),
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
    }

    function _handle(PackedUserOperation memory op, bytes memory expectedRevert) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        if (expectedRevert.length != 0) vm.expectRevert(expectedRevert);
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }
}
