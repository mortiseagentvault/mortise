// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {LiveVault} from "./LiveVault.sol";

/// @notice Base for tests of adapters that send funds off this chain. What happens on the other side is outside
/// a fork, so the tests read the logs the source contracts emit.
abstract contract BridgeVault is LiveVault {
    function _logged(bytes memory needle) internal view returns (bool) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (_contains(logs[i].data, needle)) return true;
        }
        return false;
    }

    function _contains(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length > hay.length) return false;
        for (uint256 i; i <= hay.length - needle.length; ++i) {
            bool ok = true;
            for (uint256 j; j < needle.length; ++j) {
                if (hay[i + j] != needle[j]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }
}
