// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {SwapVault} from "./SwapVault.sol";
import {PancakeInfinityAdapter, InfinityPoolKey} from "../src/adapters/PancakeInfinityAdapter.sol";

/// @notice PancakeInfinityAdapter against the live Gate and the real PancakeSwap Infinity CL WETH/USDG pool (fee
/// 90, tick spacing 1, no hooks) on Robinhood Chain. The Infinity ETH/USDG pools quote far off the market at
/// FORK_BLOCK, so the test trades WETH. The test always runs at FORK_BLOCK: the pool has since lost its WETH side
/// (at block 130564748, 100 USDG bought no WETH at all), so a later block tests the pool, not the adapter.
contract MortisePancakeInfinityForkTest is SwapVault {
    uint256 internal constant FORK_BLOCK = 128318583;
    address internal constant PCS_CL_POOL_MANAGER = 0xeE04c68742e6Bf434bE8039580D2e89BBE55bc6f;

    PancakeInfinityAdapter internal pcsInfi;

    function setUp() public {
        _forkLive(FORK_BLOCK);
        pcsInfi = new PancakeInfinityAdapter(address(GATE));
        _setUpSwapAgent();
        _allow(address(pcsInfi), keccak256(abi.encode(_infiKey())));
        _priceWeth();
        deal(WETH, vault, 1 ether);
    }

    function _infiKey() internal pure returns (InfinityPoolKey memory) {
        return InfinityPoolKey(WETH, USDG, address(0), PCS_CL_POOL_MANAGER, 90, bytes32(uint256(0x10000)));
    }

    function test_WethToUsdgAndBack() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(pcsInfi), abi.encode(_infiKey(), true, uint128(0.1 ether), uint128(0)));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, _floor(0.1 ether, ETH_USDG_RATE), "at least the floor");
        assertEq(GATE.cap(vault, agent, WETH).used, 0.1 ether, "WETH charged");
        assertEq(IERC20(WETH).allowance(vault, pcsInfi.PERMIT2()), 0, "no WETH allowance left");

        uint256 wethBefore = IERC20(WETH).balanceOf(vault);
        _run(address(pcsInfi), abi.encode(_infiKey(), false, uint128(100e6), uint128(0)));
        assertGe(
            IERC20(WETH).balanceOf(vault) - wethBefore,
            _floor(100e6, USDG_ETH_RATE),
            "WETH back to the vault, at least the floor"
        );
        assertEq(IERC20(USDG).allowance(vault, pcsInfi.PERMIT2()), 0, "no USDG allowance left");
    }

    function test_RevertWhen_BelowFloor() public {
        _raiseFloor(WETH);
        // The router's own minimum is the Gate floor, so the swap stops inside the router.
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(pcsInfi), abi.encode(_infiKey(), true, uint128(0.1 ether), uint128(0)));
    }
}
