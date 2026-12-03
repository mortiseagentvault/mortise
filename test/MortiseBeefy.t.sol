// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {LiveVault} from "./LiveVault.sol";
import {BeefyAdapter} from "../src/adapters/BeefyAdapter.sol";

/// @notice BeefyAdapter against the live Gate, the real Beefy CLM on Aero WETH/USDG and the Beefy vault that
/// compounds it, on Robinhood Chain.
contract MortiseBeefyForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;
    address internal constant BEEFY_CLM = 0x48f08a5Cef81bA1BF1172cE8614a69835706d8B3;
    address internal constant BEEFY_VAULT = 0x965f69d0a64d436defEB4e0d2f49521D89c11894;
    address internal constant ARB_SYS = address(0x64);
    bytes4 internal constant ARB_BLOCK_NUMBER = 0xa3b1b31d; // arbBlockNumber()

    BeefyAdapter internal beefy;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        beefy = new BeefyAdapter(address(GATE));
        deal(USDG, vault, 10_000e6);
        deal(WETH, vault, 2 ether);
        _enableAgent(address(beefy));
        _listMarket(address(beefy), _addr(BEEFY_CLM));
        _listMarket(address(beefy), _addr(BEEFY_VAULT));
        _setCap(USDG, type(uint128).max);
        _setCap(WETH, type(uint128).max);
        _setCap(BEEFY_CLM, type(uint128).max);
        _setCap(BEEFY_VAULT, type(uint128).max);
    }

    function test_ClmAndVaultRoundTrip() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        uint256 wethBefore = IERC20(WETH).balanceOf(vault);
        _run(
            address(beefy),
            abi.encode(BeefyAdapter.Op.ClmDeposit, BEEFY_CLM, uint256(0.1 ether), uint256(200e6), uint256(1))
        );
        uint256 clm = IERC20(BEEFY_CLM).balanceOf(vault);
        assertGt(clm, 0, "CLM shares to the vault");
        assertEq(IERC20(WETH).allowance(vault, BEEFY_CLM), 0, "no WETH allowance left");
        assertEq(IERC20(USDG).allowance(vault, BEEFY_CLM), 0, "no USDG allowance left");

        _run(address(beefy), abi.encode(BeefyAdapter.Op.VaultDeposit, BEEFY_VAULT, clm, uint256(0), uint256(0)));
        uint256 moo = IERC20(BEEFY_VAULT).balanceOf(vault);
        assertGt(moo, 0, "mooTokens to the vault");
        _run(address(beefy), abi.encode(BeefyAdapter.Op.VaultWithdraw, BEEFY_VAULT, moo, uint256(0), uint256(0)));
        clm = IERC20(BEEFY_CLM).balanceOf(vault);
        // The Aero gauge behind the CLM refuses to unstake for 150 blocks after a deposit touched it, counted with
        // ArbSys.arbBlockNumber(). Forge cannot run that precompile on a fork, so only its answer is moved forward.
        (, bytes memory now_) = ARB_SYS.staticcall(abi.encodeWithSelector(ARB_BLOCK_NUMBER));
        vm.mockCall(ARB_SYS, abi.encodeWithSelector(ARB_BLOCK_NUMBER), abi.encode(abi.decode(now_, (uint256)) + 151));
        // The strategy also refuses a withdrawal in the same second as a deposit.
        vm.warp(block.timestamp + 300);
        _run(address(beefy), abi.encode(BeefyAdapter.Op.ClmWithdraw, BEEFY_CLM, clm, uint256(0), uint256(0)));
        assertEq(IERC20(BEEFY_CLM).balanceOf(vault), 0, "CLM shares redeemed");
        // Both tokens come back to the vault, in the pool's current ratio.
        assertGt(IERC20(USDG).balanceOf(vault), usdgBefore - 200e6, "USDG back");
        assertGt(IERC20(WETH).balanceOf(vault), wethBefore - 0.1 ether, "WETH back");
    }

    function test_RevertWhen_TargetNotListed() public {
        address other = 0x4ED469Ac0080bE3CD192530D482E4d321823e743; // another Beefy vault, not listed
        vm.expectRevert(abi.encodeWithSelector(BeefyAdapter.NotListed.selector, other));
        _run(address(beefy), abi.encode(BeefyAdapter.Op.VaultDeposit, other, uint256(1), uint256(0), uint256(0)));
    }
}
