// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../../src/MortiseGate.sol";
import {Plan} from "../../src/interfaces/IMortise.sol";

/// @notice Runs the Gate's own checks on one call at a time, so the Prover sees each check without the
/// whole batch. Every check is the Gate's code; the harness only builds its input.
contract MortiseGateHarness is MortiseGate {
    function checkOneCall(
        address vault,
        address adapter,
        address[] calldata tokens,
        address target,
        uint256 value,
        bytes calldata data
    ) external view {
        Plan memory p;
        p.calls = new Execution[](1);
        p.calls[0] = Execution({target: target, value: value, callData: data});
        p.tokens = tokens;
        _checkCalls(vault, adapter, p);
    }

    function checkOneApproval(address vault, address target, bytes calldata data) external view {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution({target: target, value: 0, callData: data});
        _checkApprovals(vault, calls);
    }

    function charge(address vault, address actor, address token, uint256 amount) external {
        _charge(_key(vault), actor, token, amount);
    }

    function checkSwap(
        address vault,
        address actor,
        address[] calldata tokens,
        address swapIn,
        address swapOut,
        uint256[] calldata before,
        uint256[] calldata afterward
    ) external view {
        Plan memory p;
        p.tokens = tokens;
        p.isSwap = true;
        p.swapIn = swapIn;
        p.swapOut = swapOut;
        _checkSwap(_key(vault), actor, p, before, afterward);
    }

    /// @dev The spec's own reading of call data, written apart from the Gate's assembly.
    function selectorOf(bytes calldata data) external pure returns (bytes4) {
        return data.length >= 4 ? bytes4(data[0:4]) : bytes4(0);
    }

    function addressArgOf(bytes calldata data, uint256 index) external pure returns (address) {
        uint256 start = 4 + 32 * index;
        if (data.length < start + 32) return address(0);
        return address(uint160(uint256(bytes32(data[start:start + 32]))));
    }

    /// @dev First position of item in list, or type(uint256).max when it is not there.
    function firstIndex(address[] calldata list, address item) external pure returns (uint256) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == item) return i;
        }
        return type(uint256).max;
    }
}
