// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";
import {CreditAdapter} from "../src/adapters/CreditAdapter.sol";
import {CreditNotes} from "./CreditNotes.sol";
import {LiveVault} from "./LiveVault.sol";

/// @notice CreditAdapter through the live Gate, with the live USDG and SLH-DSA verifier of Robinhood Chain.
contract MortiseCreditForkTest is LiveVault, CreditNotes {
    uint256 internal constant FORK_BLOCK = 147657494;
    uint256 internal constant NOTE = 2;

    CreditAdapter internal credit;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        vm.warp(START_TIME);
        _deployPool();
        credit = new CreditAdapter(pool);
        // The fixture's third note is this vault's.
        _deposit(alice, 0);
        _deposit(bob, 1);
        deal(USDG, vault, 2 * AMOUNT);
        _enableAgent(address(credit));
        _listMarket(address(credit), _addr(address(pool)));
        _setCap(USDG, AMOUNT);
    }

    function _buy() internal {
        _run(address(credit), abi.encode(CreditAdapter.Op.Deposit, abi.encode(AMOUNT, _fixture(NOTE).start)));
    }

    function _escapeData(uint256 k) internal view returns (bytes memory) {
        Signed memory s = _fixture(NOTE).states[k];
        return abi.encode(CreditAdapter.Op.Escape, abi.encode(NOTE, _state(s), s.signature));
    }

    function test_BuyAndClose() public {
        _buy();
        assertEq(pool.noteOf(NOTE).owner, vault, "the vault's note");
        assertEq(pool.leafOf(NOTE), _fixture(NOTE).leaf, "the proof program's leaf");
        assertEq(_balance(vault), AMOUNT, "paid");

        Signed memory s = _fixture(NOTE).states[LAST];
        _run(address(credit), abi.encode(CreditAdapter.Op.Close, abi.encode(NOTE, _left(s), s.closeSignature)));
        assertEq(_balance(vault), AMOUNT + _left(s), "what was left came back");
        assertEq(pool.noteOf(NOTE).owner, address(0), "settled");
    }

    function test_BuyAndEscape() public {
        _buy();
        _run(address(credit), _escapeData(1));
        pool.answer(NOTE, _fixture(NOTE).states[2].secret);
        _run(address(credit), _escapeData(LAST));
        vm.warp(START_TIME + WINDOW);
        pool.finish(NOTE);
        assertEq(_balance(vault), AMOUNT + _left(_fixture(NOTE).states[LAST]), "paid to the vault");
    }

    /// @dev Before any session, the vault escapes with the opening of its deposit alone.
    function test_BuyAndLeaveUnused() public {
        _buy();
        _run(address(credit), _escapeData(0));
        vm.warp(START_TIME + WINDOW);
        pool.finish(NOTE);
        assertEq(_balance(vault), 2 * AMOUNT, "whole");
    }

    function test_RevertWhen_OverTheCap() public {
        _buy();
        bytes32 start = keccak256("another start");
        vm.expectPartialRevert(MortiseGate.CapExceeded.selector);
        _run(address(credit), abi.encode(CreditAdapter.Op.Deposit, abi.encode(CAP, start)));
    }

    function test_RevertWhen_PoolNotListed() public {
        deployCodeTo(
            "MortiseCreditPool.sol:MortiseCreditPool",
            abi.encode(USDG, SLH_DSA, server, pool.SIGNING_KEY(), pool.PROOF_KEY(), CAP, LIMIT, TERM, WINDOW),
            makeAddr("another pool")
        );
        CreditAdapter other = new CreditAdapter(MortiseCreditPool(makeAddr("another pool")));
        _enableAgent(address(other));
        vm.expectPartialRevert(MortiseGate.MarketNotAllowed.selector);
        _run(address(other), abi.encode(CreditAdapter.Op.Deposit, abi.encode(AMOUNT, keccak256("start"))));
    }

    /// @dev The agent cannot touch a note that is not the vault's.
    function test_RevertWhen_AnotherOwnersNote() public {
        Signed memory s = _fixture(0).states[LAST];
        vm.expectRevert(EXECUTION_FAILED);
        _run(address(credit), abi.encode(CreditAdapter.Op.Close, abi.encode(0, _left(s), s.closeSignature)));
    }
}
