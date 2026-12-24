// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PolicyStatement} from "../src/PolicyStatement.sol";
import {PolicyStore} from "../src/PolicyStore.sol";
import {PolicyVaultBase, stdJson} from "./PolicyVaultBase.sol";

contract PolicyStoreTest is PolicyVaultBase {
    using stdJson for string;

    bytes32 internal constant NEW = keccak256("new commitment");

    function test_an_approved_update_is_set_once() public {
        bytes32 statement = store.updateStatement(KEY, NEW);
        vm.expectRevert(abi.encodeWithSelector(PolicyStore.NotApproved.selector, statement));
        store.set(KEY, NEW);

        _prove(statement);
        vm.expectEmit(STORE);
        emit PolicyStore.PolicySet(KEY, 0, NEW);
        store.set(KEY, NEW);
        assertEq(store.policyCommitments(KEY), NEW);
        assertEq(store.nonces(KEY), 1);
        // Where a proof reads it: policyCommitments is the first storage variable.
        assertEq(vm.load(STORE, keccak256(abi.encode(KEY, 0))), NEW);

        // The same approval, the same commitment: it names a nonce and an entry that are past.
        bytes32 next = store.updateStatement(KEY, NEW);
        assertNotEq(next, statement);
        vm.expectRevert(abi.encodeWithSelector(PolicyStore.NotApproved.selector, next));
        store.set(KEY, NEW);
    }

    function test_an_entry_never_goes_back_to_zero() public {
        _prove(store.updateStatement(KEY, 0));
        vm.expectRevert(PolicyStore.ZeroCommitment.selector);
        store.set(KEY, 0);
    }

    /// @dev An approval is of one key, one commitment, one nonce, one entry, one store and one chain.
    function testFuzz_an_approval_serves_no_other_update(bytes32 key, bytes32 commitment) public {
        vm.assume(commitment != 0 && (key != KEY || commitment != NEW));
        _prove(store.updateStatement(KEY, NEW));
        assertNotEq(store.updateStatement(key, commitment), store.updateStatement(KEY, NEW));
        vm.expectPartialRevert(PolicyStore.NotApproved.selector);
        store.set(key, commitment);
    }

    function test_an_approval_serves_no_other_store() public {
        PolicyStore other = PolicyStore(address(0x5709E));
        vm.etch(address(other), STORE.code);
        assertNotEq(other.updateStatement(KEY, NEW), store.updateStatement(KEY, NEW));
        assertNotEq(other.updateSighash(KEY, NEW), store.updateSighash(KEY, NEW));
    }

    function test_an_approval_serves_no_other_chain() public {
        (bytes32 sighash, bytes32 spend) = this.onChain(4663);
        (bytes32 otherSighash, bytes32 otherSpend) = this.onChain(1);
        assertNotEq(otherSighash, sighash);
        assertNotEq(otherSpend, spend);
    }

    function onChain(uint256 id) external returns (bytes32 sighash, bytes32 spend) {
        vm.chainId(id);
        return (store.updateSighash(KEY, NEW), PolicyStatement.spend(STORE, KEY, 0, 0));
    }

    /// @dev What the store and the vaults ask of the verifier, a spend's proof and an update's never answer for each other.
    function testFuzz_a_spend_is_no_update(bytes32 sighash, bytes32 root, bytes32 hash, bytes32 key, bytes32 entry)
        public
        view
    {
        bytes32 update = PolicyStatement.update(STORE, sighash, key, entry);
        assertNotEq(PolicyStatement.spend(STORE, sighash, root, hash), update);
        assertNotEq(PolicyStatement.spendInTheClear(STORE, sighash, root, hash, key, entry), update);
        assertNotEq(
            PolicyStatement.spendInTheClear(STORE, sighash, root, hash, key, entry),
            PolicyStatement.spend(STORE, sighash, root, hash)
        );
    }

    /// @dev The three statements as the owner's prover hashes them (`keystore/host`, `statements`).
    function test_the_statements_are_the_prover_s() public {
        string memory theirs = vm.readFile("test/fixtures/statements.json");
        address account = theirs.readAddress(".account");
        bytes32 key = theirs.readBytes32(".key");
        bytes32 entry = theirs.readBytes32(".entry");
        bytes32 root = theirs.readBytes32(".root");
        bytes32 sighash = theirs.readBytes32(".sighash");
        bytes32 hash = theirs.readBytes32(".senderPolicyHash");
        assertEq(PolicyStatement.spend(account, sighash, root, hash), theirs.readBytes32(".spend"));
        assertEq(
            PolicyStatement.spendInTheClear(account, sighash, root, hash, key, entry),
            theirs.readBytes32(".spendInTheClear")
        );

        // The store's own, at an entry and a nonce put where a proof and Solidity keep them.
        vm.store(STORE, keccak256(abi.encode(key, 0)), entry);
        vm.store(STORE, keccak256(abi.encode(key, 1)), bytes32(theirs.readUint(".nonce")));
        assertEq(store.updateStatement(key, theirs.readBytes32(".newCommitment")), theirs.readBytes32(".update"));
    }

    function test_the_store_is_nowhere_but_at_the_program_s_address() public {
        assertEq(vm.parseAddress(vm.trim(vm.readFile("../keystore/store-address"))), store.POLICY_STORE_ADDRESS());
        vm.expectRevert(PolicyStore.NotAtItsAddress.selector);
        new PolicyStore(VERIFIER);
    }

    function test_the_store_needs_a_verifier() public {
        vm.etch(VERIFIER, "");
        vm.expectRevert();
        this.redeploy();
    }

    function redeploy() external {
        deployCodeTo("PolicyStore.sol", abi.encode(VERIFIER), STORE);
    }
}
