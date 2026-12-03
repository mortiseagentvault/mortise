// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseQuantumAgent} from "../src/MortiseQuantumAgent.sol";

/// @notice Symbolic proof with Halmos for MortiseQuantumAgent. It holds for every value of the fixed-size arguments,
/// and for byte arguments at the lengths Halmos tries (0, 65 and 1024).
/// @custom:halmos --loop 2
contract MortiseHalmosQuantumAgentTest is Test {
    address internal constant GATE = address(0x2002);

    /// @notice The agent refuses any act whose HSS signature is not exactly one signature long: nothing reaches
    /// the Gate and no index is spent.
    function check_agentRefusesWrongLengthSignatures(
        bytes calldata gateCall,
        uint256 deadline,
        uint256 gateGas,
        address relayer,
        bytes calldata hss
    ) public {
        MortiseQuantumAgent agent = new MortiseQuantumAgent(GATE, bytes16(uint128(1)), bytes32(uint256(2)));
        vm.assume(hss.length != agent.HSS_SIGNATURE_BYTES());
        try agent.act(gateCall, deadline, gateGas, relayer, hss) {
            assert(false);
        } catch {}
        assert(agent.nextIndex() == 0);
    }
}
