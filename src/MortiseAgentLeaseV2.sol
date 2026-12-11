// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Action} from "./interfaces/IMortise.sol";

interface IGateForLeaseV2 {
    function execute(address vault, Action[] calldata actions) external returns (bytes[][] memory);
    function trigger(address vault, address module) external returns (bytes[][] memory);
    function isAgent(address vault, address agent) external view returns (bool);
}

/// @title MortiseAgentLeaseV2
/// @notice An agent for one ordinary key, the operator, that acts only while the vault's owner keeps its lease alive.
/// The owner renews the lease by revealing the next value of a hash chain whose anchor is fixed at deployment: each
/// value adds STEP, never past MAX_AHEAD from now. When renewals stop, the operator stops. The vault names this
/// contract, not the operator, as its agent in the Gate, and as the keeper of any module it may trigger. The agent
/// limits set there apply to what the lease executes; a module it triggers runs under the module's own limits. Both
/// execute and trigger need the Gate to name the lease as a live agent, so Gate.setAgent(lease, 0) cuts off every path
/// at once, also under the timelock; end() is a call like any other and waits for the timelock's delay.
/// @dev A renewal value x is accepted when renewHash(x) = keccak256(abi.encode(RENEW_TAG, block.chainid, TERMS,
/// KILL, x)) equals the tip; the kill value k when killHash(k) = keccak256(abi.encode(KILL_TAG, block.chainid, TERMS,
/// k)) equals KILL. TERMS binds the factory that deployed the lease, the Gate, the vault, the operator, the number,
/// STEP and MAX_AHEAD, and the renewal hash also binds KILL, so leases that differ in anything but the anchor never
/// share a chain. The hashes leave out this address, so the anchor can be computed before the address that depends
/// on it. The owner derives each chain's seed from all of these and never reuses a lease number for a vault and an
/// operator, so no value revealed for one lease can renew another. Anyone may send a renewal or the kill value:
/// either does only what the owner meant by revealing it. The lease holds no funds and calls nothing but the Gate,
/// for its own vault.
contract MortiseAgentLeaseV2 {
    bytes32 public constant RENEW_TAG = keccak256("mortise/lease/renew/v1");
    bytes32 public constant KILL_TAG = keccak256("mortise/lease/kill/v1");
    uint64 public constant MIN_STEP = 1 hours;
    uint64 public constant MAX_STEP = 7 days;
    /// @notice The longest MAX_AHEAD a lease may have.
    uint64 public constant MAX_LEAD = 30 days;

    address public immutable GATE;
    address public immutable VAULT;
    address public immutable OPERATOR;
    uint256 public immutable NUMBER;
    /// @notice Time each renewal value adds.
    uint64 public immutable STEP;
    /// @notice The lease never runs further than this past the time it was last renewed.
    uint64 public immutable MAX_AHEAD;
    /// @notice The value whose preimage ends the lease for good, or zero for none.
    bytes32 public immutable KILL;
    /// @notice keccak256(abi.encode(factory, GATE, VAULT, OPERATOR, NUMBER, STEP, MAX_AHEAD)), the factory being the
    /// deployer of this lease.
    bytes32 public immutable TERMS;

    /// @notice The last value revealed, the anchor before the first renewal.
    bytes32 public tip;
    /// @notice The operator may act while block.timestamp is below this.
    uint64 public leaseUntil;
    bool public ended;

    event Renewed(bytes32 tip, uint64 leaseUntil);
    event Ended(address indexed by);

    error ZeroAddress();
    error ZeroAnchor();
    error BadTerms();
    error NotOperator(address caller);
    error NotVault(address caller);
    error NotAgent();
    error LeaseEnded();
    error LeaseExpired(uint64 leaseUntil);
    error NoLinks();
    error BadLink(uint256 index);
    error BadKill();

    constructor(
        address gate,
        address vault,
        address operator,
        uint256 number,
        uint64 step,
        uint64 maxAhead,
        bytes32 anchor,
        bytes32 kill_
    ) {
        if (gate == address(0) || vault == address(0) || operator == address(0)) revert ZeroAddress();
        if (anchor == bytes32(0)) revert ZeroAnchor();
        if (step < MIN_STEP || step > MAX_STEP || maxAhead < step || maxAhead > MAX_LEAD) revert BadTerms();
        GATE = gate;
        VAULT = vault;
        OPERATOR = operator;
        NUMBER = number;
        STEP = step;
        MAX_AHEAD = maxAhead;
        KILL = kill_;
        TERMS = keccak256(abi.encode(msg.sender, gate, vault, operator, number, step, maxAhead));
        tip = anchor;
    }

    /// @notice Runs the operator's actions through the Gate's execute, with this lease as the agent.
    function execute(Action[] calldata actions) external returns (bytes[][] memory) {
        _checkLive();
        return IGateForLeaseV2(GATE).execute(VAULT, actions);
    }

    /// @notice Triggers a catalog module through the Gate, with this lease as the caller the module sees. The Gate's
    /// trigger does not check agents, so the lease does: the vault must name it as a live agent.
    function trigger(address module) external returns (bytes[][] memory) {
        _checkLive();
        if (!IGateForLeaseV2(GATE).isAgent(VAULT, address(this))) revert NotAgent();
        return IGateForLeaseV2(GATE).trigger(VAULT, module);
    }

    /// @notice Reveals renewal values in chain order, each adding STEP to the lease, never past MAX_AHEAD from now.
    /// When the current tip is among the values, as when another sender ran part or all of this renewal first, the
    /// values up to it are skipped and only those after it are checked and applied.
    function renew(bytes32[] calldata links) external returns (uint64 until) {
        if (ended) revert LeaseEnded();
        if (links.length == 0) revert NoLinks();
        bytes32 current = tip;
        uint256 start = 0;
        for (uint256 i = links.length; i > 0; --i) {
            if (links[i - 1] == current) {
                start = i;
                break;
            }
        }
        until = leaseUntil;
        if (start == links.length) return until;
        // Leases run hours to days; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        uint256 last = block.timestamp + MAX_AHEAD;
        for (uint256 i = start; i < links.length; ++i) {
            if (renewHash(links[i]) != current) revert BadLink(i);
            current = links[i];
            // forge-lint: disable-next-line(block-timestamp)
            uint256 next = (until > block.timestamp ? until : block.timestamp) + STEP;
            // `last` fits in uint64 for as long as block timestamps do, and `next` is cut to it.
            // forge-lint: disable-next-line(unsafe-typecast, block-timestamp)
            until = uint64(next < last ? next : last);
        }
        tip = current;
        leaseUntil = until;
        emit Renewed(current, until);
    }

    /// @notice Ends the lease for good with the preimage of KILL. Anyone may send it.
    function kill(bytes32 value) external {
        if (KILL == bytes32(0) || killHash(value) != KILL) revert BadKill();
        _end();
    }

    /// @notice Ends the lease for good. Only the vault can call it.
    function end() external {
        if (msg.sender != VAULT) revert NotVault(msg.sender);
        _end();
    }

    /// @notice True while the operator can act through this lease, as far as the lease decides: the Gate's own
    /// agent expiry and pause still apply to both paths.
    function isLive() external view returns (bool) {
        // forge-lint: disable-next-line(block-timestamp)
        return !ended && block.timestamp < leaseUntil;
    }

    /// @notice The value a renewal value must hash to: the tip it follows in the chain.
    function renewHash(bytes32 value) public view returns (bytes32) {
        return keccak256(abi.encode(RENEW_TAG, block.chainid, TERMS, KILL, value));
    }

    /// @notice The value the kill value must hash to.
    function killHash(bytes32 value) public view returns (bytes32) {
        return keccak256(abi.encode(KILL_TAG, block.chainid, TERMS, value));
    }

    function _checkLive() private view {
        if (msg.sender != OPERATOR) revert NotOperator(msg.sender);
        if (ended) revert LeaseEnded();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= leaseUntil) revert LeaseExpired(leaseUntil);
    }

    function _end() private {
        if (ended) return;
        ended = true;
        emit Ended(msg.sender);
    }
}

/// @title MortiseAgentLeaseFactoryV2
/// @notice Deploys MortiseAgentLeaseV2 at an address fixed by its terms, so a vault can name the lease in the Gate
/// before it exists.
contract MortiseAgentLeaseFactoryV2 {
    address public immutable GATE;

    event LeaseCreated(address indexed lease, address indexed vault, address indexed operator, uint256 number);

    error ZeroAddress();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice Deploys the lease with these terms, or returns it if it exists.
    function create(
        address vault,
        address operator,
        uint256 number,
        uint64 step,
        uint64 maxAhead,
        bytes32 anchor,
        bytes32 kill
    ) external returns (address lease) {
        lease = predict(vault, operator, number, step, maxAhead, anchor, kill);
        if (lease.code.length != 0) return lease;
        lease = address(
            new MortiseAgentLeaseV2{salt: _salt(vault, operator, number)}(
                GATE, vault, operator, number, step, maxAhead, anchor, kill
            )
        );
        // The lease's constructor makes no call that could reach back here.
        // forge-lint: disable-next-line(reentrancy-events)
        emit LeaseCreated(lease, vault, operator, number);
    }

    function predict(
        address vault,
        address operator,
        uint256 number,
        uint64 step,
        uint64 maxAhead,
        bytes32 anchor,
        bytes32 kill
    ) public view returns (address) {
        bytes32 initHash = keccak256(
            bytes.concat(
                type(MortiseAgentLeaseV2).creationCode,
                abi.encode(GATE, vault, operator, number, step, maxAhead, anchor, kill)
            )
        );
        return address(
            uint160(
                uint256(
                    keccak256(abi.encodePacked(bytes1(0xff), address(this), _salt(vault, operator, number), initHash))
                )
            )
        );
    }

    function _salt(address vault, address operator, uint256 number) private pure returns (bytes32) {
        return keccak256(abi.encode(vault, operator, number));
    }
}
