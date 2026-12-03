// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {LmsVerifier} from "./LmsVerifier.sol";
import {Action} from "./interfaces/IMortise.sol";

interface IMortiseGateCalls {
    function execute(address vault, Action[] calldata actions) external returns (bytes[][] memory);
    function trigger(address vault, address module) external returns (bytes[][] memory);
}

/// @title MortiseQuantumAgent
/// @notice An agent account whose only key is hash-based: an HSS key (RFC 8554, NIST SP 800-208) with the same
/// parameters as MortiseQuantumLock. A vault names this contract as its agent or keeper in the Gate; anyone may
/// relay a signed call unless the signer named a relayer, and the Gate still applies every limit the vault set.
/// @dev Each call is signed on keccak256(abi.encode(chainid, this, deadline, gateGas, relayer, gateCall)). A leaf index
/// is accepted only above every index accepted before, and the last RESERVED indices only rotate the key. A call that
/// runs spends its index even when the Gate refuses it, so its signature can never run again; a signed call that never
/// ran stays valid until its deadline, as long as no higher index ran and the key was not rotated. The Gate gets
/// exactly the gas the signer set. A signer that names its relayer is the only one who can decide when and how the call
/// runs: with no relayer named, anyone holding the signature can send it at a moment the Gate refuses it, while its
/// reentrancy lock is held or after moving a price, and so spend its index. A named relayer must be an account no one
/// else can make call here: an EOA, or a contract with its own access control.
contract MortiseQuantumAgent {
    uint256 public constant HSS_LEVELS = 2;
    uint256 public constant LMS_TYPE = 6; // LMS_SHA256_M32_H10
    uint256 public constant OTS_TYPE = 3; // LMOTS_SHA256_N32_W4
    uint256 public constant CAPACITY = 1 << 20;
    uint256 public constant RESERVED = 1024;
    uint256 public constant HSS_SIGNATURE_BYTES = 5076;
    uint256 private constant BOTTOM_KEY_AT = 2512;
    // The CALL's own cost: a cold account and the opcodes between the check and the call; its input is already
    // in memory and its output is copied afterwards.
    uint256 private constant CALL_OVERHEAD = 5000;
    /// @notice Most bytes of a Gate refusal kept and logged, so recording a refusal never costs more than a block
    /// allows whatever the Gate returned.
    uint256 public constant MAX_REASON = 1024;

    address public immutable GATE;

    bytes16 public quantumId;
    bytes32 public quantumRoot;
    uint256 public nextIndex;
    mapping(bytes32 keyHash => bool) public isKeyUsed;

    event Acted(uint256 index, bytes4 selector, address indexed vault);
    event ActFailed(uint256 index, bytes4 selector, address indexed vault, bytes reason);
    event KeyRotated(bytes16 quantumId, bytes32 quantumRoot);
    event RotationRefused(uint256 index, bytes16 quantumId, bytes32 quantumRoot);

    error ZeroAddress();
    error InvalidKey();
    error KeyUsedBefore(bytes32 keyHash);
    error NotGateCall(bytes4 selector);
    error BadSignature();
    error IndexUsed(uint256 index, uint256 nextIndex);
    error KeyNearlySpent(uint256 index);
    error Expired(uint256 deadline);
    error NotEnoughGas(uint256 gateGas);
    error NotRelayer(address relayer);

    constructor(address gate, bytes16 id, bytes32 root) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
        _setKey(id, root);
    }

    /// @notice Calls the Gate's execute(vault, actions) or trigger(vault, module) as this agent. When the Gate
    /// refuses the call, the index is still spent and `ok` is false.
    /// @param gateCall The full calldata of that Gate call.
    /// @param deadline Last timestamp at which the signed call may run.
    /// @param gateGas Gas the Gate call gets, no more and no less.
    /// @param relayer The only sender allowed to submit the call, or zero for anyone.
    /// @param hss The HSS signature on abi.encodePacked(keccak256(abi.encode(block.chainid, this, deadline, gateGas,
    /// relayer, gateCall))).
    function act(bytes calldata gateCall, uint256 deadline, uint256 gateGas, address relayer, bytes calldata hss)
        external
        returns (bool ok, bytes memory result)
    {
        uint256 index = _consume(_actDigest(gateCall, deadline, gateGas, relayer), hss, false);
        (ok, result) = _callGate(gateCall, gateGas);
        bytes4 sel = bytes4(gateCall[:4]);
        address vault = address(uint160(uint256(bytes32(gateCall[4:36]))));
        // The Gate is nonReentrant and this contract keeps no state the call could change.
        // forge-lint: disable-next-line(reentrancy-events)
        if (ok) emit Acted(index, sel, vault);
        // forge-lint: disable-next-line(reentrancy-events)
        else emit ActFailed(index, sel, vault, result);
    }

    /// @dev Checks what can be checked before the signature, and returns the digest the signature must cover.
    function _actDigest(bytes calldata gateCall, uint256 deadline, uint256 gateGas, address relayer)
        private
        view
        returns (bytes32)
    {
        bytes4 sel = gateCall.length < 36 ? bytes4(0) : bytes4(gateCall[:4]);
        if (sel != IMortiseGateCalls.execute.selector && sel != IMortiseGateCalls.trigger.selector) {
            revert NotGateCall(sel);
        }
        // Deadlines are minutes to hours long; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > deadline) revert Expired(deadline);
        if (relayer != address(0) && msg.sender != relayer) revert NotRelayer(relayer);
        return keccak256(abi.encode(block.chainid, address(this), deadline, gateGas, relayer, gateCall));
    }

    /// @dev Copies the call into memory first, then checks that 63/64 of what is left covers the signed gas, so
    /// the Gate always gets all of it whatever gas the relayer sent and however large the call is.
    function _callGate(bytes calldata gateCall, uint256 gateGas) private returns (bool ok, bytes memory result) {
        bytes memory data = gateCall;
        address gate = GATE;
        if ((gasleft() - CALL_OVERHEAD) * 63 < gateGas * 64) revert NotEnoughGas(gateGas);
        assembly ("memory-safe") {
            ok := call(gateGas, gate, 0, add(data, 32), mload(data), 0, 0)
        }
        // A backstop should a later chain upgrade make the call itself cost more than CALL_OVERHEAD: a Gate that
        // got less than the signed gas and ran out of it in its own frame leaves at most 1/64 of it here.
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

    /// @notice Replaces the key with one this agent never held. Signed on
    /// keccak256(abi.encode(block.chainid, this, this.rotate.selector, id, root)) by the current key. A key that
    /// cannot be used is refused after the index is spent, so the signature can never run again. A rotation has no
    /// deadline or relayer: whoever holds the signature can send it, so it is signed only to be sent at once.
    function rotate(bytes16 id, bytes32 root, bytes calldata hss) external returns (bool rotated) {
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

/// @title MortiseQuantumAgentFactory
/// @notice Deploys MortiseQuantumAgent at an address fixed by its first key, so a vault can name the agent in the
/// Gate before it exists.
contract MortiseQuantumAgentFactory {
    address public immutable GATE;

    event AgentCreated(address indexed agent, bytes16 quantumId, bytes32 quantumRoot);

    error ZeroAddress();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice Deploys the agent for this key, or returns it if it exists.
    function create(bytes16 id, bytes32 root) external returns (address agent) {
        agent = predict(id, root);
        if (agent.code.length != 0) return agent;
        agent = address(new MortiseQuantumAgent{salt: keccak256(abi.encodePacked(id, root))}(GATE, id, root));
        // The agent's constructor makes no call that could reach back here.
        // forge-lint: disable-next-line(reentrancy-events)
        emit AgentCreated(agent, id, root);
    }

    function predict(bytes16 id, bytes32 root) public view returns (address) {
        bytes32 initHash = keccak256(bytes.concat(type(MortiseQuantumAgent).creationCode, abi.encode(GATE, id, root)));
        bytes32 salt = keccak256(abi.encodePacked(id, root));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initHash)))));
    }
}
