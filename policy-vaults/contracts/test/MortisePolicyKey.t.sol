// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IModule, MODULE_TYPE_EXECUTOR, MODULE_TYPE_VALIDATOR} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortisePolicyKey} from "../src/MortisePolicyKey.sol";
import {MortisePolicySetup} from "../src/MortisePolicySetup.sol";
import {ISafe, SAFE7579} from "../src/interfaces/ISafe.sol";
import {PolicyVaultBase, VmSafe} from "./PolicyVaultBase.sol";

interface ISafeOwners {
    function getOwners() external view returns (address[] memory);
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
        bytes calldata signatures
    ) external payable returns (bool);
}

/// @notice Calls the vault back while the vault calls it.
contract Caller {
    bytes public answer;
    bool public ok;

    function back(address vault, bytes calldata data) external payable {
        (ok, answer) = vault.call(data);
    }
}

contract MortisePolicyKeyTest is PolicyVaultBase {
    address internal constant SINGLETON = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address internal constant SAFE7579_UTIL = 0xAD3c6f5e47ffF0ce8870E7551558E9B892a58066;
    address internal constant PAID = address(0xFA11);

    /*//////////////////////////////////////////////////////////////
                               SPENDING
    //////////////////////////////////////////////////////////////*/

    function test_an_approved_spend_runs_once() public {
        PackedUserOperation memory op = _op(_single(PAID, 1 ether, ""));
        _refused(op, "AA24 signature error");
        op = _approved(op.callData);
        _handle(op);
        assertEq(PAID.balance, 1 ether);
        _refused(op, "AA25 invalid account nonce");
    }

    function test_an_approved_batch_runs() public {
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(PAID, 1 ether, "");
        calls[1] = Execution(address(0xFA12), 2 ether, "");
        _handle(_approved(_batch(calls)));
        assertEq(PAID.balance, 1 ether);
        assertEq(address(0xFA12).balance, 2 ether);
    }

    /// @dev An approval is of one hash, which binds every field but the signature.
    function test_an_approval_serves_no_other_operation() public {
        PackedUserOperation memory op = _approved(_single(PAID, 1 ether, ""));
        PackedUserOperation memory other = _copy(op);
        other.callData = _single(PAID, 1 ether + 1, "");
        _refused(other, "AA24 signature error");
        other = _copy(op);
        other.gasFees = bytes32(uint256(2 gwei) << 128 | 2 gwei);
        _refused(other, "AA24 signature error");
        other = _copy(op);
        other.preVerificationGas += 1;
        _refused(other, "AA24 signature error");
        _handle(op);
    }

    function test_an_approval_serves_no_other_vault() public {
        address twin = factory.createVault(abi.encode(HASH), 1);
        vm.deal(twin, 10 ether);
        PackedUserOperation memory op = _approved(_single(PAID, 1 ether, ""));
        bytes32 hash = ENTRY.getUserOpHash(op);
        assertNotEq(
            policyKey.statementOf(twin, hash, headers[0].stateRoot, 0),
            policyKey.statementOf(vault, hash, headers[0].stateRoot, 0)
        );
        op.sender = twin;
        _refused(op, "AA24 signature error");
    }

    /*//////////////////////////////////////////////////////////////
                                ROOT
    //////////////////////////////////////////////////////////////*/

    function test_a_root_is_good_for_64_slots() public {
        PackedUserOperation memory op = _approved(_single(PAID, 1 ether, ""));
        bytes32 hash = ENTRY.getUserOpHash(op);
        vm.prank(vault);
        uint256 answer = policyKey.validateUserOp(op, hash);
        assertEq(answer, uint256(headers[0].timestamp + 768) << 160);

        uint256 kept = vm.snapshotState();
        vm.warp(headers[0].timestamp + 768);
        _handle(op);
        vm.revertToState(kept);
        vm.warp(headers[0].timestamp + 769);
        _refused(op, "AA22 expired or not due");
    }

    function test_only_the_proven_root_serves() public {
        PackedUserOperation memory op = _approved(_single(PAID, 1 ether, ""));
        op.signature = abi.encode(headers[1].rlp, bytes32(0));
        _refused(op, "AA24 signature error");
        bytes memory header = headers[0].rlp;
        header[100] ^= 0x01;
        op.signature = abi.encode(header, bytes32(0));
        _refused(op, "AA24 signature error");
        op.signature = "";
        _reverts(op);
    }

    /// @dev An old root whose header is given a new timestamp: the policy it shows may have been replaced since.
    function test_no_header_makes_an_old_root_young() public {
        PackedUserOperation memory op = _op(_single(PAID, 1 ether, ""));
        _prove(policyKey.statementOf(vault, ENTRY.getUserOpHash(op), headers[3].stateRoot, 0));
        op.signature = abi.encode(headers[3].rlp, bytes32(0));
        _refused(op, "AA22 expired or not due");

        bytes memory header = headers[3].rlp;
        bytes memory old = abi.encodePacked(uint8(0x84), uint32(headers[3].timestamp));
        bytes memory young = abi.encodePacked(uint8(0x84), uint32(block.timestamp));
        uint256 at = vm.indexOf(vm.toString(header), _digits(old)) / 2 - 1;
        for (uint256 i; i < young.length; ++i) {
            header[at + i] = young[i];
        }
        op.signature = abi.encode(header, bytes32(0));
        _refused(op, "AA24 signature error");
    }

    /*//////////////////////////////////////////////////////////////
                             ESCAPE HATCH
    //////////////////////////////////////////////////////////////*/

    function test_the_escape_hatch_reads_the_entry_as_it_is() public {
        PackedUserOperation memory op = _op(_single(PAID, 1 ether, ""));
        op.signature = abi.encode(headers[0].rlp, KEY);
        bytes32 hash = ENTRY.getUserOpHash(op);
        bytes32 before = policyKey.statementOf(vault, hash, headers[0].stateRoot, KEY);
        _prove(before);

        // The entry changes before the spend: what was proven is no longer so.
        uint256 kept = vm.snapshotState();
        bytes32 commitment = keccak256("new commitment");
        _prove(store.updateStatement(KEY, commitment));
        store.set(KEY, commitment);
        assertNotEq(policyKey.statementOf(vault, hash, headers[0].stateRoot, KEY), before);
        _refused(op, "AA24 signature error");
        vm.revertToState(kept);

        // Nor does the statement in the clear stand for the hidden one, or another key's.
        op.signature = abi.encode(headers[0].rlp, bytes32(0));
        _refused(op, "AA24 signature error");
        op.signature = abi.encode(headers[0].rlp, keccak256("another key"));
        _refused(op, "AA24 signature error");
        op.signature = abi.encode(headers[0].rlp, KEY);
        _handle(op);
        assertEq(PAID.balance, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                       WHAT NO APPROVAL CAN DO
    //////////////////////////////////////////////////////////////*/

    /// @dev Every call below is proven to be approved, and refused for what it is.
    function test_no_approval_changes_the_vault() public {
        address module = address(0xBAD);
        bytes memory install =
            abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, module, abi.encode("")));
        bytes memory uninstall = abi.encodeCall(
            IERC7579Account.uninstallModule, (MODULE_TYPE_VALIDATOR, address(policyKey), abi.encode(address(1), ""))
        );
        bytes memory enable = abi.encodeCall(ISafe.enableModule, (module));
        // As Safe's fallback would forward it: the caller's address last.
        bytes memory forwarded = abi.encodePacked(install, vault);
        bytes memory clear = abi.encodeCall(IModule.onUninstall, (""));

        bytes[11] memory calls = [
            install,
            uninstall,
            _single(vault, 0, install),
            _single(vault, 0, enable),
            _single(vault, 1 ether, ""),
            _single(SAFE7579, 0, forwarded),
            _single(address(policyKey), 0, clear),
            _delegatecall(module, enable),
            abi.encodePacked(bytes4(0x8dd7712f), _single(PAID, 1 ether, "")),
            abi.encodePacked(IERC7579Account.execute.selector),
            ""
        ];
        for (uint256 i; i < calls.length; ++i) {
            // Cut calldata reverts while it is read, everything else is refused.
            if (i == 9) _reverts(_approved(calls[i]));
            else _refused(_approved(calls[i]), "AA24 signature error");
        }
    }

    function test_no_batch_hides_a_call_to_the_vault() public {
        address[3] memory barred = [vault, SAFE7579, address(policyKey)];
        for (uint256 length = 1; length < 4; ++length) {
            for (uint256 at; at < length; ++at) {
                for (uint256 b; b < barred.length; ++b) {
                    Execution[] memory calls = new Execution[](length);
                    for (uint256 i; i < length; ++i) {
                        calls[i] = Execution(i == at ? barred[b] : PAID, 0, "");
                    }
                    _refused(_approved(_batch(calls)), "AA24 signature error");
                }
            }
        }
    }

    /// @dev Only single calls and batches run, reverting or not.
    function testFuzz_no_other_mode_runs(bytes32 mode) public {
        bytes memory calls = abi.encodePacked(PAID, uint256(1 ether));
        if (uint8(mode[0]) < 2) mode |= bytes32(uint256(2) << 248);
        _refused(_approved(_execute(mode, calls)), "AA24 signature error");
    }

    /// @dev What the key module reads of a call is what Safe7579 runs, however its encoding is bent. Some words of an
    /// honest call are changed, mostly offsets and lengths, or its end is cut; now and then a call to the vault, Safe7579
    /// or the module hides in it. Whatever passes must call none of them.
    function testFuzz_a_bent_call_reaches_nothing_barred(uint256 seed) public {
        address[6] memory targets = [vault, SAFE7579, address(policyKey), PAID, PAID, PAID];
        address hidden = targets[(seed >> 8) % 6];
        Execution[] memory calls = new Execution[](1 + seed % 3);
        for (uint256 i; i < calls.length; ++i) {
            calls[i] = Execution(PAID, 1, hex"01020304");
        }
        calls[(seed >> 16) % calls.length].target = hidden;
        bytes32 tries = bytes32(((seed >> 32) % 2) << 240);
        bytes memory data = (seed >> 24) % 3 == 0
            ? _execute(tries, abi.encodePacked(hidden, uint256(1), hex"01020304"))
            : _execute(tries | bytes32(uint256(1) << 248), abi.encode(calls));
        for (uint256 i; i < (seed >> 40) % 4; ++i) {
            uint256 roll = uint256(keccak256(abi.encode(seed, i)));
            uint256 value = (roll >> 8) % 20 * 32;
            if (roll % 7 == 0) value = roll;
            if (roll % 7 == 1) value = uint160(hidden);
            if (roll % 7 == 2) value += (roll >> 48) % 32;
            uint256 at = 36 + (roll >> 128) % ((data.length - 4) / 32) * 32;
            assembly ("memory-safe") {
                mstore(add(data, at), value)
            }
        }
        if ((seed >> 60) % 8 == 0) {
            uint256 cut = (seed >> 64) % 40;
            assembly ("memory-safe") {
                mstore(data, sub(mload(data), cut))
            }
        }

        PackedUserOperation memory op = _approved(data);
        bytes32 hash = ENTRY.getUserOpHash(op);
        vm.prank(vault);
        (bool ok, bytes memory answer) =
            address(policyKey).staticcall(abi.encodeCall(MortisePolicyKey.validateUserOp, (op, hash)));
        if (!ok || abi.decode(answer, (uint256)) == 1) return;
        vm.startStateDiffRecording();
        _run(op);
        _calledNothingBarred(vm.stopAndReturnStateDiff());
        assertEq(policyKey.policyHashOf(vault), HASH);
    }

    /// @dev Of the calls the vault made once the operation ran, one is its fallback handing `execute` to Safe7579.
    function _calledNothingBarred(VmSafe.AccountAccess[] memory accesses) private view {
        bool runs;
        uint256 handed;
        for (uint256 i; i < accesses.length; ++i) {
            VmSafe.AccountAccess memory made = accesses[i];
            // The EntryPoint runs an operation in a call to itself.
            if (made.account == address(ENTRY) && made.accessor == address(ENTRY)) runs = true;
            if (!runs || made.accessor != vault) continue;
            if (made.kind == VmSafe.AccountAccessKind.DelegateCall) {
                // The proxy's code is Safe's, and a batch runs in Safe7579's own.
                assertTrue(made.account == SINGLETON || made.account == SAFE7579_UTIL);
            } else {
                assertTrue(made.account != vault && made.account != address(policyKey));
                if (made.account == SAFE7579) ++handed;
            }
        }
        assertEq(handed, 1);
    }

    function test_a_try_mode_runs() public {
        bytes32 tries = bytes32(uint256(1) << 240);
        _handle(_approved(_execute(tries, abi.encodePacked(PAID, uint256(1 ether)))));
        assertEq(PAID.balance, 1 ether);
    }

    function test_whoever_the_vault_pays_cannot_run_it() public {
        Caller caller = new Caller();
        bytes[3] memory calls = [
            _single(PAID, 1 ether, ""),
            abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(caller), "")),
            abi.encodeCall(ISafe.enableModule, (address(caller)))
        ];
        for (uint256 i; i < calls.length; ++i) {
            _handle(_approved(_single(address(caller), 0, abi.encodeCall(Caller.back, (vault, calls[i])))));
            assertFalse(caller.ok());
            // It did call, and was told why not.
            assertGt(caller.answer().length, 0);
            // Nor from outside any operation.
            (bool ok,) = vault.call(calls[i]);
            assertFalse(ok);
        }
        assertEq(PAID.balance, 0);
        assertFalse(ISafe(vault).isModuleEnabled(address(caller)));
    }

    /// @dev Safe wants an owner, so the factory gives one no key can be of.
    function test_no_one_signs_for_the_vault_s_owner() public {
        address[] memory owners = ISafeOwners(vault).getOwners();
        assertEq(owners.length, 1);
        assertEq(owners[0], factory.SEALED_OWNER());
        uint256 owner = uint160(owners[0]);
        bytes[4] memory signatures = [
            abi.encodePacked(owner, uint256(0), uint8(1)), // an approved hash
            abi.encodePacked(owner, uint256(65), uint8(0), uint256(0)), // a contract's signature
            abi.encodePacked(uint256(1), uint256(1), uint8(27)), // ECDSA's two
            abi.encodePacked(uint256(1), uint256(1), uint8(31))
        ];
        for (uint256 i; i < signatures.length; ++i) {
            vm.expectRevert();
            ISafeOwners(vault).execTransaction(PAID, 1, "", 0, 0, 0, 0, address(0), payable(address(0)), signatures[i]);
            // Nor through an operation that names no validator.
            PackedUserOperation memory op = _op(_single(PAID, 1, ""));
            op.nonce = 0;
            op.signature = abi.encodePacked(uint48(0), uint48(0), signatures[i]);
            _refused(op, "AA24 signature error");
        }
        vm.expectRevert(bytes("GS200"));
        ISafe(vault).setup(owners, 1, address(0), "", address(0), address(0), 0, payable(address(0)));
    }

    function test_the_vault_signs_nothing() public {
        bytes32 hash = keccak256("message");
        assertEq(policyKey.isValidSignatureWithSender(address(this), hash, ""), bytes4(0xffffffff));
        _prove(policyKey.statementOf(vault, hash, headers[0].stateRoot, 0));
        bytes memory signature = abi.encodePacked(address(policyKey), abi.encode(headers[0].rlp, bytes32(0)));
        (bool ok, bytes memory answer) =
            vault.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", hash, signature));
        assertTrue(!ok || abi.decode(answer, (bytes4)) != bytes4(0x1626ba7e));
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    function test_a_vault_is_made_with_its_key_alone() public {
        assertEq(policyKey.policyHashOf(vault), HASH);
        assertTrue(policyKey.isInitialized(vault));
        assertTrue(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(policyKey), ""));
        (bool ok, bytes memory page) =
            vault.staticcall(abi.encodeWithSignature("getExecutorsPaginated(address,uint256)", address(1), 10));
        assertTrue(ok);
        (address[] memory executors,) = abi.decode(page, (address[], address));
        assertEq(executors.length, 0);
        // Its address commits to its key, so whoever creates it first creates the same vault.
        assertEq(factory.predictVault(abi.encode(HASH), 0), vault);
        assertNotEq(factory.predictVault(abi.encode(keccak256("another")), 0), vault);
        assertEq(factory.createVault(abi.encode(HASH), 0), vault);
    }

    function test_a_key_is_set_once_and_for_life() public {
        vm.startPrank(address(0xACC));
        bytes[3] memory wrong = [bytes(""), abi.encode(bytes32(0)), abi.encode(HASH, HASH)];
        for (uint256 i; i < wrong.length; ++i) {
            vm.expectRevert(MortisePolicyKey.InvalidPolicyHash.selector);
            policyKey.onInstall(wrong[i]);
        }
        vm.expectEmit(address(policyKey));
        emit MortisePolicyKey.PolicyKeySet(address(0xACC), HASH);
        policyKey.onInstall(abi.encode(HASH));
        vm.expectRevert(abi.encodeWithSelector(IModule.AlreadyInitialized.selector, address(0xACC)));
        policyKey.onInstall(abi.encode(HASH));
        vm.expectRevert(MortisePolicyKey.KeyIsForLife.selector);
        policyKey.onUninstall("");
        vm.stopPrank();
    }

    function test_an_account_without_a_key_validates_nothing() public {
        PackedUserOperation memory op = _op(_single(PAID, 1 ether, ""));
        bytes32 hash = ENTRY.getUserOpHash(op);
        _prove(policyKey.statementOf(address(0xACC), hash, headers[0].stateRoot, 0));
        vm.prank(address(0xACC));
        assertEq(policyKey.validateUserOp(op, hash), 1);
    }

    function test_the_setup_runs_only_inside_a_safe() public {
        MortisePolicySetup setup = new MortisePolicySetup(address(policyKey));
        vm.expectRevert(MortisePolicySetup.OnlyDelegatecall.selector);
        setup.setup(abi.encode(HASH));
        vm.expectRevert(MortisePolicySetup.ZeroAddress.selector);
        new MortisePolicySetup(address(0));
        vm.expectRevert(MortisePolicyKey.ZeroAddress.selector);
        new MortisePolicyKey(address(0));
        MortiseFactory bare = new MortiseFactory(address(setup));
        vm.etch(SAFE7579, "");
        vm.expectRevert();
        bare.createVault(abi.encode(HASH), 9);
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev The bytes' hexadecimal digits.
    function _digits(bytes memory data) private pure returns (string memory) {
        return vm.replace(vm.toString(data), "0x", "");
    }

    function _delegatecall(address target, bytes memory data) private pure returns (bytes memory) {
        return _execute(bytes32(uint256(0xff) << 248), abi.encodePacked(target, data));
    }

    function _copy(PackedUserOperation memory op) private pure returns (PackedUserOperation memory) {
        return abi.decode(abi.encode(op), (PackedUserOperation));
    }

    function _reverts(PackedUserOperation memory op) private {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.expectRevert();
        vm.prank(tx.origin);
        ENTRY.handleOps(ops, payable(address(0xBEEF)));
    }
}
