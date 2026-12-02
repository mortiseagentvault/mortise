// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SwapVault} from "./SwapVault.sol";
import {UniswapV2Adapter} from "../src/adapters/UniswapV2Adapter.sol";

/// @notice UniswapV2Adapter against the live Gate and the real Uniswap v2 WETH/USDG pair on Robinhood Chain.
contract MortiseUniswapV2ForkTest is SwapVault {
    uint256 internal constant FORK_BLOCK = 128318583;
    address internal constant V2_WETH_USDG = 0x8803c117ccae7B5146297876c2A25DF135141C4d;

    UniswapV2Adapter internal v2;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        v2 = new UniswapV2Adapter(address(GATE));
        _setUpSwapAgent();
        _allow(address(v2), _addr(V2_WETH_USDG));
    }

    function test_EthToUsdgAndBack() public {
        _roundTrip(
            address(v2),
            abi.encode(ETH, USDG, uint256(0.1 ether), uint256(0)),
            abi.encode(USDG, ETH, uint256(100e6), uint256(0)),
            0.1 ether,
            100e6,
            v2.PERMIT2()
        );
    }

    function test_RevertWhen_BelowFloor() public {
        _raiseFloor(ETH);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(v2), abi.encode(ETH, USDG, uint256(0.1 ether), uint256(0)));
    }
}
