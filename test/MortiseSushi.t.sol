// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {AggregatorVault} from "./AggregatorVault.sol";
import {V2TestExecutor} from "./V2TestExecutor.sol";
import {SushiAdapter, IRedSnwapper} from "../src/adapters/SushiAdapter.sol";

/// @notice SushiAdapter against the live Gate and the real Sushi RedSnwapper on Robinhood Chain.
contract MortiseSushiForkTest is AggregatorVault {
    uint256 internal constant FORK_BLOCK = 128318583;

    SushiAdapter internal sushi;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        sushi = new SushiAdapter(address(GATE));
        _setUpAggregator(address(sushi));
    }

    function _snwap(address src, uint256 amount, address recipient, address dst, uint256 minOut)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(
            IRedSnwapper.snwap,
            (src, amount, recipient, dst, minOut, address(executor), abi.encodeCall(V2TestExecutor.swapTo, (recipient)))
        );
    }

    function test_EthToUsdgAndBack() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(sushi), _snwap(NATIVE, 0.1 ether, vault, USDG, _floor(0.1 ether, ETH_USDG_RATE)));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, _floor(0.1 ether, ETH_USDG_RATE), "at least the floor");
        assertEq(GATE.cap(vault, agent, ETH).used, 0.1 ether, "ETH charged");

        uint256 ethBefore = vault.balance;
        _run(address(sushi), _snwap(USDG, 100e6, vault, NATIVE, _floor(100e6, USDG_ETH_RATE)));
        assertGe(vault.balance - ethBefore, _floor(100e6, USDG_ETH_RATE), "ETH back to the vault, at least the floor");
        assertEq(IERC20(USDG).allowance(vault, sushi.RED_SNWAPPER()), 0, "no allowance left");
    }

    function test_RevertWhen_OutputNotToVault() public {
        bytes memory call = _snwap(NATIVE, 0.1 ether, thief, USDG, _floor(0.1 ether, ETH_USDG_RATE));
        vm.expectRevert(abi.encodeWithSelector(SushiAdapter.WrongReceiver.selector, thief));
        _run(address(sushi), call);
    }

    function test_RevertWhen_MinReturnBelowFloor() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        vm.expectRevert(abi.encodeWithSelector(SushiAdapter.MinReturnBelowFloor.selector, floor - 1, floor));
        _run(address(sushi), _snwap(NATIVE, 0.1 ether, vault, USDG, floor - 1));
    }

    function test_RevertWhen_PairUnpriced() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 0)));
        _rootBatch(s);
        vm.expectRevert(abi.encodeWithSelector(SushiAdapter.UnpricedPair.selector, ETH, USDG));
        _run(address(sushi), _snwap(NATIVE, 0.1 ether, vault, USDG, 1));
    }

    function test_RevertWhen_AmountZero() public {
        vm.expectRevert(SushiAdapter.ZeroAmount.selector);
        _run(address(sushi), _snwap(USDG, 0, vault, NATIVE, 1));
    }

    /// @dev The route is the agent's choice: a route that keeps part of the output still has to pay the vault at
    /// least the floor, and one that pays less does not settle.
    function test_DishonestRouteBoundedByFloor() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        executor.setKeepBps(500);
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(sushi), _snwap(NATIVE, 0.1 ether, vault, USDG, floor));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, floor, "the vault still got the floor");

        executor.setKeepBps(9_000);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(sushi), _snwap(NATIVE, 0.1 ether, vault, USDG, floor));
    }
}
