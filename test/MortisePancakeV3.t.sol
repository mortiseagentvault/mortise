// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SwapVault} from "./SwapVault.sol";
import {PancakeV3Adapter, PancakeV3Swap} from "../src/adapters/PancakeV3Adapter.sol";

/// @notice PancakeV3Adapter against the live Gate and the real PancakeSwap v3 WETH/USDG 0.05% pool on
/// Robinhood Chain.
contract MortisePancakeV3ForkTest is SwapVault {
    uint256 internal constant FORK_BLOCK = 128318583;
    address internal constant PCS_V3_WETH_USDG = 0x88A8E96E7785d378825e8B5D7FC0e6f62487061E;

    PancakeV3Adapter internal pcsV3;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        pcsV3 = new PancakeV3Adapter(address(GATE));
        _setUpSwapAgent();
        _allow(address(pcsV3), _addr(PCS_V3_WETH_USDG));
    }

    function test_EthToUsdgAndBack() public {
        _roundTrip(
            address(pcsV3),
            abi.encode(PancakeV3Swap(ETH, USDG, 500, 0.01 ether, 0)),
            abi.encode(PancakeV3Swap(USDG, ETH, 500, 10e6, 0)),
            0.01 ether,
            10e6,
            pcsV3.PERMIT2()
        );
        assertEq(pcsV3.UNIVERSAL_ROUTER().balance, 0, "router keeps no ETH");
    }

    function test_RevertWhen_BelowFloor() public {
        _raiseFloor(ETH);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(pcsV3), abi.encode(PancakeV3Swap(ETH, USDG, 500, 0.01 ether, 0)));
    }
}
