// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ERC1271} from "solady/accounts/ERC1271.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_VALIDATOR, MODULE_TYPE_EXECUTOR, MODULE_TYPE_FALLBACK} from "erc7579/interfaces/IERC7579Module.sol";
import {CALLTYPE_STATIC} from "erc7579/lib/ModeLib.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {Roots} from "./Roots.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

interface IERC5267 {
    function eip712Domain()
        external
        view
        returns (bytes1, string memory, string memory, uint256, address, bytes32, uint256[] memory);
}

/// @notice Solady's ERC-1271 account (its ERC-7739 implementation) with the same domain as a Mortise vault,
/// used as an independent reference for the differential test.
contract SoladyReference is ERC1271 {
    address internal immutable SIGNER;

    constructor(address signer_) {
        SIGNER = signer_;
    }

    function _domainNameAndVersion() internal pure override returns (string memory, string memory) {
        return ("Mortise", "1");
    }

    function _erc1271Signer() internal view override returns (address) {
        return SIGNER;
    }
}

/// @notice Message signing on a Robinhood Chain fork: ERC-7739 digests match Solady and an independent
/// computation, signatures bind to one vault, a sub-vault cannot sign, and the signer never authorizes a userOp.
contract MortiseSignerForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    bytes4 internal constant MAGIC = 0x1626ba7e;
    bytes4 internal constant INVALID = 0xffffffff;
    // The ERC-7739 spec's own strings, written out here rather than taken from the contract.
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    string internal constant PERMIT_TYPE =
        "PermitSingle(PermitDetails details,address spender,uint256 sigDeadline)PermitDetails(address token,uint160 amount,uint48 expiration,uint48 nonce)";
    string internal constant TYPED_DATA_SIGN_REST =
        " contents,string name,string version,uint256 chainId,address verifyingContract,bytes32 salt)";

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    MortiseSubVaults internal subVaults;
    MortiseSigner internal signer;
    address internal vault;
    address internal twin;
    address internal root;
    uint256 internal rootPk;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        subVaults = new MortiseSubVaults(address(gate));
        signer = new MortiseSigner(address(validator));
        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        // Two vaults held by the same root key: a signature for one must not work for the other.
        vault = factory.createVault(Roots.ecdsa(root), 1);
        twin = factory.createVault(Roots.ecdsa(root), 2);
        vm.deal(vault, 1 ether);
        vm.deal(twin, 1 ether);
        _enableSigning(vault);
        _enableSigning(twin);
        // Solady accepts raw signatures when gasprice is zero (its off-chain path); a real chain has a price.
        vm.txGasPrice(1 gwei);
    }

    function test_DomainServedThroughTheVault() public view {
        (bytes1 fields, string memory name, string memory version, uint256 chainId, address verifying, bytes32 salt,) =
            IERC5267(vault).eip712Domain();
        assertEq(fields, bytes1(0x0f), "fields");
        assertEq(name, "Mortise", "name");
        assertEq(version, "1", "version");
        assertEq(chainId, block.chainid, "chain");
        assertEq(verifying, vault, "the vault itself");
        assertEq(salt, bytes32(0), "no salt");
    }

    function test_PersonalSignIsBoundToTheVault() public view {
        bytes32 hash = keccak256("\x19Ethereum Signed Message:\n5hello");
        bytes memory sig = _sign(rootPk, _personalDigest(vault, hash));
        assertEq(_check(vault, hash, sig), MAGIC, "valid for the vault");
        assertEq(_check(twin, hash, sig), INVALID, "not for another vault of the same key");
        // The plain EIP-191 signature an EOA would give is refused: it is not bound to any vault.
        assertEq(_check(vault, hash, _sign(rootPk, hash)), INVALID, "raw signature refused");
    }

    function test_TypedDataSignIsBoundToTheVault() public view {
        bytes32 appDomain = _permit2Domain();
        bytes32 contents = keccak256("a PermitSingle struct hash");
        bytes32 hash = keccak256(abi.encodePacked(hex"1901", appDomain, contents));
        bytes memory description = bytes(PERMIT_TYPE);
        bytes32 digest = _typedDigest(vault, appDomain, contents, "PermitSingle", description);
        bytes memory sig = _envelope(_sign(rootPk, digest), appDomain, contents, description);
        assertEq(_check(vault, hash, sig), MAGIC, "valid for the vault");
        assertEq(_check(twin, hash, sig), INVALID, "not for another vault of the same key");
        // The same envelope with another contents no longer rebuilds the hash.
        bytes memory wrong = _envelope(_sign(rootPk, digest), appDomain, keccak256("other"), description);
        assertEq(_check(vault, hash, wrong), INVALID, "contents must match the hash");
    }

    function test_MultisigRootSignsWithItsThreshold() public {
        (address a, uint256 aPk) = makeAddrAndKey("member a");
        (address b,) = makeAddrAndKey("member b");
        (address c, uint256 cPk) = makeAddrAndKey("member c");
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](3);
        members[0] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, a, 0, 0);
        members[1] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, b, 0, 0);
        members[2] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, c, 0, 0);
        address multi = factory.createVault(abi.encode(members, uint256(2)), 3);
        vm.deal(multi, 1 ether);
        _enableSigningMultisig(multi, aPk, cPk);

        bytes32 hash = keccak256("\x19Ethereum Signed Message:\n2hi");
        bytes32 digest = _personalDigest(multi, hash);
        MortiseRootValidator.MemberSignature[] memory two = new MortiseRootValidator.MemberSignature[](2);
        two[0] = MortiseRootValidator.MemberSignature(0, _sign(aPk, digest));
        two[1] = MortiseRootValidator.MemberSignature(2, _sign(cPk, digest));
        assertEq(_check(multi, hash, abi.encode(two)), MAGIC, "two of three");
        MortiseRootValidator.MemberSignature[] memory one = new MortiseRootValidator.MemberSignature[](1);
        one[0] = two[0];
        assertEq(_check(multi, hash, abi.encode(one)), INVALID, "one is not enough");
    }

    function test_RevertWhen_SignerNotInstalled() public {
        address plain = factory.createVault(Roots.ecdsa(root), 4);
        bytes32 hash = keccak256("\x19Ethereum Signed Message:\n5hello");
        bytes memory sig = _sign(rootPk, _personalDigest(plain, hash));
        // Without the module, Safe7579 falls back to the sealed Safe owner, which never signs.
        vm.expectRevert();
        IERC1271(plain).isValidSignature(hash, abi.encodePacked(address(signer), sig));
        // The root validator never signs messages itself.
        assertEq(_checkWith(address(validator), vault, hash, sig), INVALID, "root validator refuses");
    }

    function test_SubVaultCannotSign() public {
        // A sub-vault has no root and cannot take the signer: its parent cannot install modules on it.
        address child = subVaults.predictSubVault(vault, 1);
        Execution[] memory setup = new Execution[](2);
        setup[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        setup[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.createSubVault, (vault, 1)));
        _rootBatch(vault, rootPk, setup);
        Execution[] memory childCalls = new Execution[](1);
        childCalls[0] = Execution(
            child, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""))
        );
        vm.prank(vault);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseSubVaults.CallNotAllowed.selector, child, IERC7579Account.installModule.selector
            )
        );
        subVaults.exec(child, ExecutionLib.encodeBatch(childCalls));

        // Without a validator, Safe7579 falls back to the sealed Safe owner, which never signs.
        bytes32 hash = keccak256("\x19Ethereum Signed Message:\n5hello");
        bytes memory sig = abi.encodePacked(address(signer), _sign(rootPk, _personalDigest(child, hash)));
        vm.expectRevert();
        IERC1271(child).isValidSignature(hash, sig);
    }

    function test_SignerNeverValidatesUserOps() public {
        PackedUserOperation memory op = PackedUserOperation({
            sender: vault,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(vault, address(signer)),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute,
                (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(makeAddr("thief"), 0.5 ether, ""))
            ),
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
        bytes32 userOpHash = ENTRY_POINT.getUserOpHash(op);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(userOpHash));
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        vm.expectRevert(abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }

    /// @dev Same verdict as Solady's ERC-1271 for implicit and explicit descriptions, PersonalSign, and the
    /// contents names ERC-7739 says to refuse. One difference, on the strict side: a name holding "(" in
    /// explicit mode, which Solady cuts at the "(", is refused here.
    function test_MatchesSoladyReference() public {
        vm.txGasPrice(1 gwei);
        SoladyReference ref = new SoladyReference(root);
        bytes32 appDomain = _permit2Domain();
        bytes32 contents = keccak256("contents");
        bytes32 hash = keccak256(abi.encodePacked(hex"1901", appDomain, contents));

        bytes[] memory good = new bytes[](4);
        good[0] = bytes(PERMIT_TYPE);
        // Explicit mode: a type whose name is not first after EIP-712 sorting.
        good[1] = bytes("A(uint256 x)Zeta(A a)Zeta");
        good[2] = bytes("Mail(address to,string contents)");
        // Explicit mode with no type text at all: the name alone.
        good[3] = bytes("Mail");
        for (uint256 i; i < good.length; ++i) {
            (bool ok, bytes32 digest) = signer.digestOf(address(ref), hash, _envelope("", appDomain, contents, good[i]));
            assertTrue(ok, "a valid name");
            bytes memory sig = _envelope(_sign(rootPk, digest), appDomain, contents, good[i]);
            assertEq(ref.isValidSignature(hash, sig), MAGIC, "Solady agrees");
        }

        bytes[] memory bad = new bytes[](5);
        bad[0] = bytes("mail(address to)");
        bad[1] = bytes("(address to)");
        bad[2] = bytes("Ma il(address to)");
        bad[3] = bytes("A(uint256 x)Ma,il");
        bad[4] = bytes("A(uint256 x)Ma)il");
        for (uint256 i; i < bad.length; ++i) {
            (bool ok, bytes32 digest) = signer.digestOf(address(ref), hash, _envelope("", appDomain, contents, bad[i]));
            assertFalse(ok, "an invalid name");
            bytes memory sig = _envelope(_sign(rootPk, digest), appDomain, contents, bad[i]);
            assertTrue(ref.isValidSignature(hash, sig) != MAGIC, "Solady refuses too");
        }

        bytes memory paren = bytes("A(uint256 x)Ma(il");
        (bool okParen,) = signer.digestOf(address(ref), hash, _envelope("", appDomain, contents, paren));
        assertFalse(okParen, "a name with ( refused");

        bytes32 plain = keccak256("\x19Ethereum Signed Message:\n3abc");
        (bool okPersonal, bytes32 personal) = signer.digestOf(address(ref), plain, "");
        assertTrue(okPersonal, "personal sign");
        assertEq(ref.isValidSignature(plain, _sign(rootPk, personal)), MAGIC, "Solady agrees on PersonalSign");
    }

    function testFuzz_DigestMatchesTheSpec(bytes32 appDomain, bytes32 contents, uint8 pick) public view {
        string[3] memory names = ["PermitSingle", "Mail", "Order"];
        string[3] memory types = [PERMIT_TYPE, "Mail(address to,string contents)", "Order(uint256 id)"];
        uint256 k = pick % 3;
        bytes32 hash = keccak256(abi.encodePacked(hex"1901", appDomain, contents));
        bytes memory description = bytes(types[k]);
        (bool ok, bytes32 digest) = signer.digestOf(vault, hash, _envelope("", appDomain, contents, description));
        assertTrue(ok, "valid");
        assertEq(digest, _typedDigest(vault, appDomain, contents, bytes(names[k]), description), "spec digest");
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Written from the ERC-7739 text, not from the contract.
    function _typedDigest(address account, bytes32 appDomain, bytes32 contents, bytes memory name, bytes memory type_)
        internal
        view
        returns (bytes32)
    {
        bytes32 typehash = keccak256(abi.encodePacked("TypedDataSign(", name, TYPED_DATA_SIGN_REST, type_));
        bytes32 structHash = keccak256(
            abi.encode(typehash, contents, keccak256("Mortise"), keccak256("1"), block.chainid, account, bytes32(0))
        );
        return keccak256(abi.encodePacked(hex"1901", appDomain, structHash));
    }

    function _personalDigest(address account, bytes32 hash) internal view returns (bytes32) {
        bytes32 domain =
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("Mortise"), keccak256("1"), block.chainid, account));
        bytes32 structHash = keccak256(abi.encode(keccak256("PersonalSign(bytes prefixed)"), hash));
        return keccak256(abi.encodePacked(hex"1901", domain, structHash));
    }

    function _envelope(bytes memory sig, bytes32 appDomain, bytes32 contents, bytes memory description)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(sig, appDomain, contents, description, uint16(description.length));
    }

    function _permit2Domain() internal view returns (bytes32) {
        (bool ok, bytes memory ret) = PERMIT2.staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        assertTrue(ok, "Permit2 domain");
        return abi.decode(ret, (bytes32));
    }

    function _check(address account, bytes32 hash, bytes memory sig) internal view returns (bytes4) {
        return _checkWith(address(signer), account, hash, sig);
    }

    /// @dev Asks the vault, which routes to the validator named in the first 20 bytes.
    function _checkWith(address module, address account, bytes32 hash, bytes memory sig)
        internal
        view
        returns (bytes4)
    {
        return IERC1271(account).isValidSignature(hash, abi.encodePacked(module, sig));
    }

    function _enableSigning(address account) internal {
        Execution[] memory calls = _signerInstalls(account);
        _rootBatch(account, rootPk, calls);
        assertTrue(IERC7579Account(account).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(signer), ""), "on");
    }

    function _enableSigningMultisig(address account, uint256 aPk, uint256 cPk) internal {
        PackedUserOperation memory op = _op(account, _signerInstalls(account));
        bytes32 h = ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op));
        MortiseRootValidator.MemberSignature[] memory sigs = new MortiseRootValidator.MemberSignature[](2);
        sigs[0] = MortiseRootValidator.MemberSignature(0, _sign(aPk, h));
        sigs[1] = MortiseRootValidator.MemberSignature(2, _sign(cPk, h));
        op.signature = abi.encode(sigs);
        _handle(op);
        assertTrue(IERC7579Account(account).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(signer), ""), "on");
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

    function _rootBatch(address account, uint256 pk, Execution[] memory calls) internal {
        PackedUserOperation memory op = _op(account, calls);
        op.signature = _sign(pk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op);
    }

    function _op(address account, Execution[] memory calls) internal view returns (PackedUserOperation memory) {
        return PackedUserOperation({
            sender: account,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(account, address(validator)),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(calls))
            ),
            accountGasLimits: bytes32((uint256(2_000_000) << 128) | uint256(6_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
    }

    function _handle(PackedUserOperation memory op) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }
}
