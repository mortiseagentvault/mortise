// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {LmsVerifier} from "./LmsVerifier.sol";
import {IMortiseGateCalls} from "./MortiseQuantumAgent.sol";

/// @title MortiseCosignedAgent
/// @notice Quantum Agent v1.1: an agent account that needs two keys for everything it does. Each call carries an HSS
/// signature (RFC 8554, NIST SP 800-208, the parameters of MortiseQuantumAgent) and must be sent by the co-signer, an
/// account named at creation that only both keys together can replace. Neither key alone acts, rotates the HSS key or
/// replaces the co-signer. A vault names this contract as its agent or keeper in the Gate, and the Gate still applies
/// every limit the vault set.
/// @dev Calls are signed on keccak256(abi.encode(chainid, this, deadline, gateGas, cosigner, gateCall)), the digest of
/// MortiseQuantumAgent with the co-signer in the relayer field. A leaf index is accepted only above every index
/// accepted before, and the last RESERVED indices only rotate the key. A call that runs spends its index even when the
/// Gate refuses it. A signature that never ran stays valid until its index is passed: a later index runs or the key
/// is rotated. A signed act also lapses at its deadline or when the co-signer is replaced; a rotation
/// or co-signer change has no deadline. Only the co-signer can submit, so only it decides when a signed call runs. The
/// co-signer must be an account no one else can make call here: an EOA, or a contract with its own access control. If
/// its key is lost the agent stops; the vault removes it in the Gate. Each agent needs an HSS key no other agent
/// holds: two agents with one key keep separate indices, so a leaf could be signed twice.
contract MortiseCosignedAgent {
    uint256 public constant HSS_LEVELS = 2;
    uint256 public constant LMS_TYPE = 6; // LMS_SHA256_M32_H10
    uint256 public constant OTS_TYPE = 3; // LMOTS_SHA256_N32_W4
    uint256 public constant CAPACITY = 1 << 20;
    uint256 public constant RESERVED = 1024;
    uint256 public constant HSS_SIGNATURE_BYTES = 5076;
    uint256 private constant BOTTOM_KEY_AT = 2512;
    // The CALL's own cost: a cold account and the opcodes between the check and the call.
    uint256 private constant CALL_OVERHEAD = 5000;
    /// @notice Most bytes of a Gate refusal kept and logged.
    uint256 public constant MAX_REASON = 1024;

    address public immutable GATE;

    address public cosigner;
    bytes16 public quantumId;
    bytes32 public quantumRoot;
    uint256 public nextIndex;
    mapping(bytes32 keyHash => bool) public isKeyUsed;

    event Acted(uint256 index, bytes4 selector, address indexed vault);
    event ActFailed(uint256 index, bytes4 selector, address indexed vault, bytes reason);
    event KeyRotated(bytes16 quantumId, bytes32 quantumRoot);
    event RotationRefused(uint256 index, bytes16 quantumId, bytes32 quantumRoot);
    event CosignerSet(address indexed cosigner);

    error ZeroAddress();
    error InvalidKey();
    error KeyUsedBefore(bytes32 keyHash);
    error NotGateCall(bytes4 selector);
    error BadSignature();
    error IndexUsed(uint256 index, uint256 nextIndex);
    error KeyNearlySpent(uint256 index);
    error Expired(uint256 deadline);
    error NotEnoughGas(uint256 gateGas);
    error NotCosigner(address cosigner);
    error InvalidCosigner(address cosigner);

    constructor(address gate, address cosigner_, bytes16 id, bytes32 root) {
        if (gate == address(0) || cosigner_ == address(0)) revert ZeroAddress();
        if (cosigner_ == gate || cosigner_ == address(this)) revert InvalidCosigner(cosigner_);
        GATE = gate;
        cosigner = cosigner_;
        emit CosignerSet(cosigner_);
        _setKey(id, root);
    }

    /// @dev The second key: only the co-signer submits anything.
    modifier onlyCosigner() {
        if (msg.sender != cosigner) revert NotCosigner(cosigner);
        _;
    }

    /// @notice Calls the Gate's execute(vault, actions) or trigger(vault, module) as this agent. When the Gate
    /// refuses the call, the index is still spent and `ok` is false.
    /// @param gateCall The full calldata of that Gate call.
    /// @param deadline Last timestamp at which the signed call may run.
    /// @param gateGas Gas the Gate call gets, no more and no less.
    /// @param hss The HSS signature on abi.encodePacked(keccak256(abi.encode(block.chainid, this, deadline, gateGas,
    /// cosigner, gateCall))).
    function act(bytes calldata gateCall, uint256 deadline, uint256 gateGas, bytes calldata hss)
        external
        onlyCosigner
        returns (bool ok, bytes memory result)
    {
        uint256 index = _consume(_actDigest(gateCall, deadline, gateGas), hss, false);
        (ok, result) = _callGate(gateCall, gateGas);
        bytes4 sel = bytes4(gateCall[:4]);
        address vault = address(uint160(uint256(bytes32(gateCall[4:36]))));
        // The Gate is nonReentrant, and a reentrant call from it would need the co-signer as sender.
        // forge-lint: disable-next-line(reentrancy-events)
        if (ok) emit Acted(index, sel, vault);
        // forge-lint: disable-next-line(reentrancy-events)
        else emit ActFailed(index, sel, vault, result);
    }

    /// @dev Checks what can be checked before the signature, and returns the digest the signature must cover.
    function _actDigest(bytes calldata gateCall, uint256 deadline, uint256 gateGas) private view returns (bytes32) {
        bytes4 sel = gateCall.length < 36 ? bytes4(0) : bytes4(gateCall[:4]);
        if (sel != IMortiseGateCalls.execute.selector && sel != IMortiseGateCalls.trigger.selector) {
            revert NotGateCall(sel);
        }
        // Deadlines are minutes to hours long; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired(deadline);
        return keccak256(abi.encode(block.chainid, address(this), deadline, gateGas, cosigner, gateCall));
    }

    /// @dev Copies the call into memory first, then checks that 63/64 of what is left covers the signed gas, so
    /// the Gate always gets all of it whatever gas the co-signer sent and however large the call is.
    function _callGate(bytes calldata gateCall, uint256 gateGas) private returns (bool ok, bytes memory result) {
        bytes memory data = gateCall;
        address gate = GATE;
        if ((gasleft() - CALL_OVERHEAD) * 63 < gateGas * 64) revert NotEnoughGas(gateGas);
        assembly ("memory-safe") {
            ok := call(gateGas, gate, 0, add(data, 32), mload(data), 0, 0)
        }
        // A backstop should a later chain upgrade make the call itself cost more than CALL_OVERHEAD.
        if (!ok && gasleft() <= gateGas / 63) revert NotEnoughGas(gateGas);
        // The Gate is fixed at deployment and returns only its own results, so its return data is bounded.
        uint256 size;
        assembly ("memory-safe") {
            size := returndatasize()
        }
        if (!ok && size > MAX_REASON) size = MAX_REASON;
        result = new bytes(size);
        assembly ("memory-safe") {
            returndatacopy(add(result, 32), 0, size)
        }
    }

    /// @notice Replaces the HSS key with one this agent never held. Signed on
    /// keccak256(abi.encode(block.chainid, this, this.rotate.selector, id, root)) by the current key. A key that
    /// cannot be used is refused after the index is spent, so the signature can never run again.
    function rotate(bytes16 id, bytes32 root, bytes calldata hss) external onlyCosigner returns (bool rotated) {
        uint256 index =
            _consume(keccak256(abi.encode(block.chainid, address(this), this.rotate.selector, id, root)), hss, true);
        if (id == bytes16(0) || root == bytes32(0) || isKeyUsed[keccak256(abi.encodePacked(id, root))]) {
            // The only call before this is to the SHA-256 precompile, which cannot reenter.
            // forge-lint: disable-next-line(reentrancy-events)
            emit RotationRefused(index, id, root);
            return false;
        }
        _setKey(id, root);
        return true;
    }

    /// @notice Replaces the co-signer. Sent by the current co-signer and signed on
    /// keccak256(abi.encode(block.chainid, this, this.setCosigner.selector, newCosigner)) by the HSS key.
    function setCosigner(address newCosigner, bytes calldata hss) external onlyCosigner {
        if (newCosigner == address(0)) revert ZeroAddress();
        // Neither can ever send a call here, so either would stop the agent for good.
        if (newCosigner == GATE || newCosigner == address(this)) revert InvalidCosigner(newCosigner);
        _consume(
            keccak256(abi.encode(block.chainid, address(this), this.setCosigner.selector, newCosigner)), hss, false
        );
        cosigner = newCosigner;
        // The only call before this is to the SHA-256 precompile, which cannot reenter.
        // forge-lint: disable-next-line(reentrancy-events)
        emit CosignerSet(newCosigner);
    }

    function _consume(bytes32 digest, bytes calldata hss, bool rotation) private returns (uint256 index) {
        if (
            hss.length != HSS_SIGNATURE_BYTES || uint32(bytes4(hss[BOTTOM_KEY_AT:BOTTOM_KEY_AT + 4])) != LMS_TYPE
                || uint32(bytes4(hss[BOTTOM_KEY_AT + 4:BOTTOM_KEY_AT + 8])) != OTS_TYPE
        ) revert BadSignature();
        bool ok;
        (ok, index) = LmsVerifier.verifyHss(
            HSS_LEVELS, LmsVerifier.Key(LMS_TYPE, OTS_TYPE, quantumId, quantumRoot), abi.encodePacked(digest), hss
        );
        if (!ok) revert BadSignature();
        if (index < nextIndex) revert IndexUsed(index, nextIndex);
        if (index >= CAPACITY - RESERVED && !rotation) revert KeyNearlySpent(index);
        nextIndex = index + 1;
    }

    function _setKey(bytes16 id, bytes32 root) private {
        if (id == bytes16(0) || root == bytes32(0)) revert InvalidKey();
        bytes32 keyHash = keccak256(abi.encodePacked(id, root));
        if (isKeyUsed[keyHash]) revert KeyUsedBefore(keyHash);
        isKeyUsed[keyHash] = true;
        quantumId = id;
        quantumRoot = root;
        nextIndex = 0;
        // The only call before this is to the SHA-256 precompile, which cannot reenter.
        // forge-lint: disable-next-line(reentrancy-events)
        emit KeyRotated(id, root);
    }
}

/// @title MortiseCosignedAgentFactory
/// @notice Deploys MortiseCosignedAgent at an address fixed by its co-signer and first key, so a vault can name the
/// agent in the Gate before it exists.
contract MortiseCosignedAgentFactory {
    address public immutable GATE;

    event AgentCreated(address indexed agent, address indexed cosigner, bytes16 quantumId, bytes32 quantumRoot);

    error ZeroAddress();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice Deploys the agent for this co-signer and key, or returns it if it exists.
    function create(address cosigner, bytes16 id, bytes32 root) external returns (address agent) {
        agent = predict(cosigner, id, root);
        if (agent.code.length != 0) return agent;
        agent = address(
            new MortiseCosignedAgent{salt: keccak256(abi.encodePacked(cosigner, id, root))}(GATE, cosigner, id, root)
        );
        // The agent's constructor makes no call that could reach back here.
        // forge-lint: disable-next-line(reentrancy-events)
        emit AgentCreated(agent, cosigner, id, root);
    }

    function predict(address cosigner, bytes16 id, bytes32 root) public view returns (address) {
        bytes32 initHash =
            keccak256(bytes.concat(type(MortiseCosignedAgent).creationCode, abi.encode(GATE, cosigner, id, root)));
        bytes32 salt = keccak256(abi.encodePacked(cosigner, id, root));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initHash)))));
    }
}
