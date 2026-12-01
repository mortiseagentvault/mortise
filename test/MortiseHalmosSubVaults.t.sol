// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";

import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {Roots} from "./Roots.sol";

/// @notice Exposes the per-call check of exec.
contract SubVaultsHarness is MortiseSubVaults {
    constructor(address gate) MortiseSubVaults(gate) {}

    function checkCall(address child, Execution calldata c) external view {
        _checkCall(child, c);
    }
}

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice Symbolic proofs with Halmos for sub-vaults and signing: what a parent can make a sub-vault call, the
/// one-level rule, the parent-only rule, the timelock's reading of sub-vault calls, and signatures bound to one
/// vault.
/// No fork: the fork tests cover the paths through Safe and Safe7579.
/// @custom:halmos --loop 4
contract MortiseHalmosSubVaultsTest is Test {
    address internal constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    uint32 internal constant MIN_DELAY = 1 days;

    MortiseGate internal gate;
    MortiseRootValidator internal validator;
    SubVaultsHarness internal subVaults;
    MortiseSigner internal signer;
    MortiseTimelock internal timelock;

    function setUp() public {
        gate = new MortiseGate();
        validator = new MortiseRootValidator();
        subVaults = new SubVaultsHarness(address(gate));
        signer = new MortiseSigner(address(validator));
        timelock = new MortiseTimelock(address(gate), address(validator), address(subVaults), address(signer));
    }

    // K17: a sub-vault never calls itself, Safe7579 or the module, so it can never change its own modules or
    // drop its parent; every other target passes to the batch.

    function check_SubVaultCallsStayInBounds(address child, address target, uint256 value, bytes calldata data)
        public
        view
    {
        try subVaults.checkCall(child, Execution(target, value, data)) {
            assertTrue(target != child && target != SAFE7579 && target != address(subVaults), "forbidden target");
        } catch {
            assertTrue(target == child || target == SAFE7579 || target == address(subVaults), "refused only these");
        }
    }

    function check_OneLevelOnly(address v, address p, bool parentFirst) public {
        vm.assume(v != address(0) && p != address(0) && v != p);
        vm.startPrank(v);
        if (parentFirst) {
            subVaults.onInstall("");
            try subVaults.onInstall(abi.encode(p)) {
                assertTrue(false, "a parent became a child");
            } catch {}
        } else {
            subVaults.onInstall(abi.encode(p));
            try subVaults.onInstall("") {
                assertTrue(false, "a child became a parent");
            } catch {}
        }
        vm.stopPrank();
        assertFalse(subVaults.isParent(v) && subVaults.parentOf(v) != address(0), "both at once");
    }

    function check_NoSelfOrZeroParent(address v, bool self) public {
        address p = self ? v : address(0);
        vm.prank(v);
        try subVaults.onInstall(abi.encode(p)) {
            assertTrue(false, "invalid parent accepted");
        } catch {}
        assertEq(subVaults.parentOf(v), address(0), "no parent recorded");
    }

    function check_OnlyTheParentRuns(address child, address parent, address caller, bytes calldata batch) public {
        vm.assume(parent != address(0) && parent != child && caller != parent);
        vm.prank(child);
        subVaults.onInstall(abi.encode(parent));
        vm.prank(parent);
        subVaults.onInstall("");
        // The refusal must be the parent check itself, before any call reaches the sub-vault.
        vm.startPrank(caller);
        try subVaults.exec(child, batch) {
            assertTrue(false, "a stranger ran the sub-vault");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), MortiseSubVaults.NotParent.selector, "refused as not the parent");
        }
        try subVaults.sweep(child, new address[](0)) {
            assertTrue(false, "a stranger swept the sub-vault");
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), MortiseSubVaults.NotParent.selector, "refused as not the parent");
        }
        vm.stopPrank();
    }

    // K19: the parent's timelock lets a sub-vault call run at once only when it sends funds back to the parent.

    function check_ChildTransferRunsAtOnceOnlyBackToTheVault(
        address v,
        address child,
        address token,
        address to,
        uint256 amount,
        uint256 value
    ) public {
        _installTimelock(v);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(token, value, abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
        vm.prank(v);
        try timelock.preCheck(ENTRY_POINT, 0, _rootMsg(child, calls)) {
            assertEq(to, v, "funds go back to the vault");
            assertEq(value, 0, "no ETH alongside");
            assertTrue(token != child && token != v && token != SAFE7579, "a real token");
        } catch {}
    }

    function check_ChildEthRunsAtOnceOnlyBackToTheVault(address v, address child, address target, uint256 value)
        public
    {
        _installTimelock(v);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(target, value, "");
        vm.prank(v);
        try timelock.preCheck(ENTRY_POINT, 0, _rootMsg(child, calls)) {
            assertEq(target, v, "ETH goes back to the vault");
        } catch {}
    }

    /// @dev exec is covered by the two checks above, which build its batch.
    function check_OnlyKnownSubVaultCallsRunAtOnce(address v, bytes4 sel, bytes32 a, bytes32 b) public {
        vm.assume(sel != MortiseSubVaults.exec.selector);
        _installTimelock(v);
        bytes memory data = abi.encodePacked(sel, a, b);
        bytes memory callData = abi.encodeCall(
            IERC7579Account.execute,
            (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(address(subVaults), 0, data))
        );
        vm.prank(v);
        try timelock.preCheck(ENTRY_POINT, 0, abi.encodePacked(callData, ENTRY_POINT)) {
            assertTrue(
                sel == MortiseSubVaults.sweep.selector || sel == MortiseSubVaults.createSubVault.selector,
                "only sweep or create"
            );
        } catch {}
    }

    // K20: a signature digest names the vault it is for.

    function check_DigestNamesItsVault(address a, address b, bytes32 hashA, bytes32 hashB) public view {
        (, bytes32 da) = signer.digestOf(a, hashA, "");
        (, bytes32 db) = signer.digestOf(b, hashB, "");
        if (da == db) {
            assertEq(a, b, "same vault");
            assertEq(hashA, hashB, "same message");
        }
    }

    function check_NoRootNeverSigns(address account, bytes32 hash, bytes calldata signature) public view {
        assertFalse(validator.isRootSignature(account, hash, signature), "signed without a root");
    }

    function check_SignerNeverValidatesUserOps(address sender, bytes32 userOpHash, bytes calldata signature)
        public
        view
    {
        PackedUserOperation memory op;
        op.sender = sender;
        op.signature = signature;
        assertEq(signer.validateUserOp(op, userOpHash), 1, "always fails");
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev A root userOp that calls exec(child, calls) on the module, followed by the EntryPoint's address.
    function _rootMsg(address child, Execution[] memory calls) internal view returns (bytes memory) {
        bytes memory data = abi.encodeCall(MortiseSubVaults.exec, (child, ExecutionLib.encodeBatch(calls)));
        bytes memory callData = abi.encodeCall(
            IERC7579Account.execute,
            (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(address(subVaults), 0, data))
        );
        return abi.encodePacked(callData, ENTRY_POINT);
    }

    function _installTimelock(address v) internal {
        vm.startPrank(v);
        validator.onInstall(Roots.ecdsa(address(0xA11CE)));
        validator.setPaymasterOnly(true);
        timelock.onInstall(abi.encode(MIN_DELAY, new address[](0)));
        vm.stopPrank();
    }
}
