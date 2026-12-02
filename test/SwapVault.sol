// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {LiveVault} from "./LiveVault.sol";

/// @notice Base for swap adapter tests: an agent with daily ETH and USDG caps and floors both ways.
abstract contract SwapVault is LiveVault {
    // Floors are tokenOut per 1e36 raw units of tokenIn, wide enough to hold as the market moves.
    uint256 internal constant ETH_USDG_RATE = 1000e24; // at least 1000 USDG per ETH
    uint256 internal constant USDG_ETH_RATE = 1e54 / 5000e6; // at least 1 ETH per 5000 USDG
    uint256 internal constant UNREACHABLE_RATE = 100_000e24; // a floor no pool meets, ETH or WETH to USDG

    function _floor(uint256 amountIn, uint256 rate) internal pure returns (uint256) {
        return FixedPointMathLib.mulDivUp(amountIn, rate, 1e36);
    }

    function _setUpSwapAgent() internal {
        Execution[] memory s = new Execution[](5);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 1 ether, 1 days)));
        s[2] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1000e6, 1 days)));
        s[3] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, ETH_USDG_RATE)));
        s[4] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, ETH, USDG_ETH_RATE)));
        _rootBatch(s);
    }

    function _allow(address adapter, bytes32 market) internal {
        Execution[] memory s = new Execution[](2);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, adapter, true)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (adapter, market, true)));
        _rootBatch(s);
        assertTrue(GATE.isMarket(vault, adapter, market), "market listed");
    }

    /// @dev WETH needs its own cap and floors: the Gate prices ETH and WETH separately.
    function _priceWeth() internal {
        Execution[] memory s = new Execution[](3);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, WETH, 1 ether, 1 days)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (WETH, USDG, ETH_USDG_RATE)));
        s[2] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, USDG_ETH_RATE)));
        _rootBatch(s);
    }

    function _raiseFloor(address tokenIn) internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (tokenIn, USDG, UNREACHABLE_RATE)));
        _rootBatch(s);
    }

    /// @dev Sells ethIn ETH for USDG and usdgIn USDG back for ETH through one adapter, checking that each leg
    /// paid the vault at least its floor, the cap charge, and that no allowance is left behind.
    function _roundTrip(
        address adapter,
        bytes memory ethToUsdg,
        bytes memory usdgToEth,
        uint256 ethIn,
        uint256 usdgIn,
        address spender
    ) internal {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        uint256 ethUsed = GATE.cap(vault, agent, ETH).used;
        _run(adapter, ethToUsdg);
        uint256 got = IERC20(USDG).balanceOf(vault) - usdgBefore;
        assertGe(got, _floor(ethIn, ETH_USDG_RATE), "at least the floor");
        assertEq(GATE.cap(vault, agent, ETH).used - ethUsed, ethIn, "ETH charged");

        uint256 ethBefore = vault.balance;
        _run(adapter, usdgToEth);
        assertGe(vault.balance - ethBefore, _floor(usdgIn, USDG_ETH_RATE), "ETH back to the vault, at least the floor");
        assertEq(IERC20(USDG).allowance(vault, spender), 0, "no allowance left");
    }
}
