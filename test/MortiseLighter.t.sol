// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {BridgeVault} from "./BridgeVault.sol";
import {LighterAdapter} from "../src/adapters/LighterAdapter.sol";

/// @notice LighterAdapter against the live Gate and the real Lighter contract on Robinhood Chain. Crediting the
/// account happens on Lighter's L2, outside a fork.
contract MortiseLighterForkTest is BridgeVault {
    uint256 internal constant FORK_BLOCK = 128506235;
    address internal constant ZK_LIGHTER = 0x94bAB9693Ba2f6358507eFfcbd372b0660AFfF9d;

    LighterAdapter internal lighter;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        lighter = new LighterAdapter();
        deal(USDG, vault, 1000e6);
        _enableAgent(address(lighter));
        _listMarket(address(lighter), lighter.MARKET());
        _setCap(USDG, 500e6);
    }

    function test_DepositToVaultAccount() public {
        uint256 lighterBefore = IERC20(USDG).balanceOf(ZK_LIGHTER);
        vm.recordLogs();
        _run(address(lighter), abi.encode(LighterAdapter.Op.Deposit, uint48(0), uint256(100e6)));
        assertEq(IERC20(USDG).balanceOf(vault), 900e6, "USDG left the vault");
        assertEq(IERC20(USDG).balanceOf(ZK_LIGHTER) - lighterBefore, 100e6, "USDG held by Lighter");
        assertEq(IERC20(USDG).allowance(vault, ZK_LIGHTER), 0, "no allowance left");
        assertEq(GATE.cap(vault, agent, USDG).used, 100e6, "charged to the USDG cap");
        // The priority request names the vault as the L1 owner of the credited account.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool named;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == ZK_LIGHTER && _contains(logs[i].data, abi.encodePacked(vault))) named = true;
        }
        assertTrue(named, "deposit names the vault");
    }

    /// @dev Withdrawing needs a Lighter account, which only exists once Lighter's L2 has processed a deposit.
    function test_RevertWhen_WithdrawWithoutAccount() public {
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(lighter), abi.encode(LighterAdapter.Op.Withdraw, uint48(1), uint256(10e6)));
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(lighter), abi.encode(LighterAdapter.Op.Claim, uint48(0), uint256(10e6)));
    }

    function test_RevertWhen_OverCap() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 600e6, 500e6));
        _run(address(lighter), abi.encode(LighterAdapter.Op.Deposit, uint48(0), uint256(600e6)));
    }
}
