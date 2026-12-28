// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {CreditPoolLocal} from "./CreditNotes.sol";

/// @notice Gas of each call as its own transaction, on the live USDG and verifier. Run with --isolate -vv.
contract MortiseCreditPoolGasTest is CreditPoolLocal {
    function _log(string memory name) internal {
        emit log_named_uint(name, vm.lastFrameGas().gasTotalUsed);
    }

    function test_Gas() public {
        bytes32 start = _fixture(0).start;
        deal(TOKEN, alice, AMOUNT);
        vm.startPrank(alice);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        _log("approve");
        pool.deposit(AMOUNT, start);
        _log("deposit");
        vm.stopPrank();
        _deposit(bob, 1);
        _deposit(owners[2], 2);

        Signed[] memory a = _fixture(0).states;
        vm.prank(alice);
        pool.escape(0, _state(a[0]), "");
        _log("escape, first state");
        pool.answer(0, a[1].secret);
        _log("answer, cancelled");
        vm.prank(alice);
        pool.escape(0, _state(a[LAST]), a[LAST].signature);
        _log("escape, signed state");
        pool.answer(0, a[LAST].secret);
        _log("answer, cut");
        vm.warp(vm.getBlockTimestamp() + WINDOW);
        pool.finish(0);
        _log("finish");

        Signed memory b = _fixture(1).states[LAST];
        vm.prank(bob);
        pool.close(1, _left(b), b.closeSignature);
        _log("close");
        pool.collect();
        _log("collect");
        vm.warp(vm.getBlockTimestamp() + TERM);
        pool.expire(2);
        _log("expire");
    }
}
