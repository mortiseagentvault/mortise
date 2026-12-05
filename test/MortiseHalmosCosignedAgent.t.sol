// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseCosignedAgent} from "../src/MortiseCosignedAgent.sol";

/// @notice Symbolic proofs with Halmos for MortiseCosignedAgent. They hold for every value of the fixed-size
/// arguments, and for byte arguments at the lengths Halmos tries (0, 65 and 1024).
/// @custom:halmos --loop 2
contract MortiseHalmosCosignedAgentTest is Test {
    address internal constant GATE = address(0x2002);
    address internal constant COSIGNER = address(0x3003);
    bytes16 internal constant ID = bytes16(uint128(1));
    bytes32 internal constant ROOT = bytes32(uint256(2));

    /// @notice Only the co-signer submits: from any other sender, act, rotate and setCosigner are refused with
    /// NotCosigner before anything else is read, whatever the arguments, so no index is spent and the key and the
    /// co-signer stay.
    function check_onlyTheCosignerSubmits(
        address sender,
        bytes calldata gateCall,
        uint256 deadline,
        uint256 gateGas,
        bytes16 id,
        bytes32 root,
        address next,
        bytes calldata hss
    ) public {
        MortiseCosignedAgent agent = new MortiseCosignedAgent(GATE, COSIGNER, ID, ROOT);
        vm.assume(sender != COSIGNER);
        bytes32 refusal = keccak256(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, COSIGNER));
        vm.prank(sender);
        try agent.act(gateCall, deadline, gateGas, hss) {
            assert(false);
        } catch (bytes memory reason) {
            assert(keccak256(reason) == refusal);
        }
        vm.prank(sender);
        try agent.rotate(id, root, hss) {
            assert(false);
        } catch (bytes memory reason) {
            assert(keccak256(reason) == refusal);
        }
        vm.prank(sender);
        try agent.setCosigner(next, hss) {
            assert(false);
        } catch (bytes memory reason) {
            assert(keccak256(reason) == refusal);
        }
        assert(agent.nextIndex() == 0);
        assert(agent.cosigner() == COSIGNER);
        assert(agent.quantumId() == ID && agent.quantumRoot() == ROOT);
    }

    /// @notice From the co-signer too, a signature that is not exactly one HSS signature long is refused: nothing
    /// reaches the Gate and no index is spent.
    function check_refusesWrongLengthSignatures(
        bytes calldata gateCall,
        uint256 deadline,
        uint256 gateGas,
        address next,
        bytes calldata hss
    ) public {
        MortiseCosignedAgent agent = new MortiseCosignedAgent(GATE, COSIGNER, ID, ROOT);
        vm.assume(hss.length != agent.HSS_SIGNATURE_BYTES());
        vm.prank(COSIGNER);
        try agent.act(gateCall, deadline, gateGas, hss) {
            assert(false);
        } catch {}
        vm.prank(COSIGNER);
        try agent.rotate(bytes16(uint128(3)), bytes32(uint256(4)), hss) {
            assert(false);
        } catch {}
        vm.prank(COSIGNER);
        try agent.setCosigner(next, hss) {
            assert(false);
        } catch {}
        assert(agent.nextIndex() == 0);
        assert(agent.cosigner() == COSIGNER);
        assert(agent.quantumId() == ID && agent.quantumRoot() == ROOT);
    }

    /// @notice An agent never exists without a Gate or a co-signer, or with the Gate as its co-signer.
    function check_needsAGateAndACosigner(address gate, address cosigner) public {
        vm.assume(gate == address(0) || cosigner == address(0) || cosigner == gate);
        try new MortiseCosignedAgent(gate, cosigner, ID, ROOT) {
            assert(false);
        } catch {}
    }
}
