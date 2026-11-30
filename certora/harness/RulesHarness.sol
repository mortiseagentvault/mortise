// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {CallRule} from "../../src/interfaces/IMortise.sol";

/// @notice Stands in for every adapter's rules() in the Certora scene. Its rule list starts arbitrary,
/// so a proof covers every list the Prover can choose.
contract RulesHarness {
    CallRule[] internal _rules;

    function rules() external view returns (CallRule[] memory) {
        return _rules;
    }

    function ruleCount() external view returns (uint256) {
        return _rules.length;
    }

    function ruleTarget(uint256 i) external view returns (address) {
        return _rules[i].target;
    }

    function ruleSelector(uint256 i) external view returns (bytes4) {
        return _rules[i].selector;
    }
}
