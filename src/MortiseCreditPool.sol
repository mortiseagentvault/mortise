// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {LibBit} from "solady/utils/LibBit.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {Blake2s} from "./Blake2s.sol";
import {IPqVerifier} from "./interfaces/IPqVerifier.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title MortiseCreditPool
/// @notice Prepaid credit that agents spend in private sessions. A deposit is a note; its owner spends it off chain,
/// proving to the server in zero knowledge that some note of the pool covers a session, and the server signs what is
/// left without learning which note it was. The pool never reads a proof. It pays on the server's SLH-DSA signature
/// and on hashes opened here: a note's owner never more than it put in, and the server what the note spent.
/// @dev Events come before any transfer, but for Held, which records one the token refused.
/// Off chain, a note carries a state: an amount, what the last session cost, and the hashes of two one-time
/// secrets, this state's and the next one's. Spending a state shows the server its secret, so the server can prove
/// here that a state was spent. The tree the proofs open is built off chain from the Deposited events, so no root is
/// kept. An owner draws fresh secrets for every note: a secret shown for one is evidence against any other that uses
/// it. Hashes are BLAKE2s-256 over a tag, then integers as eight little-endian bytes and hashes as they are.
contract MortiseCreditPool {
    struct Note {
        address owner;
        uint48 expiry;
        uint64 amount;
        // The most the note can still pay: the deposit, less a cap for each escape the server proved stale.
        uint64 most;
        bytes32 start;
    }

    /// @notice An open escape: when it can be finished, what it pays, and the nullifiers of the state it opened.
    struct Escape {
        uint48 due;
        uint64 payout;
        bytes32 current;
        bytes32 next;
    }

    /// @notice What an owner opens to escape: a state the server signed, or the one the deposit started with.
    struct State {
        uint64 amount;
        uint64 cost;
        bytes32 blind;
        bytes32 current;
        bytes32 next;
    }

    /// @notice The depth of the tree the proofs open, and so the most notes a pool makes: 2^20.
    uint256 public constant DEPTH = 20;

    bytes8 private constant NULLIFIER = "cr.null.";
    bytes8 private constant START = "cr.start";
    bytes8 private constant LEAF = "cr.leaf.";
    bytes8 private constant STATE = "cr.state";
    bytes8 private constant SIGNED = "cr.sign.";
    // SLH-DSA contexts, so a signature over a state is never one over a closing.
    bytes private constant STATE_CONTEXT = "mortise.credit.state";
    bytes private constant CLOSE_CONTEXT = "mortise.credit.close";

    address public immutable TOKEN;
    IPqVerifier public immutable VERIFIER;
    /// @notice Receives what the notes spent, and may stop new deposits.
    address public immutable SERVER;
    /// @notice The server's SLH-DSA-SHA2-128s key, which the pool pays on.
    bytes32 public immutable SIGNING_KEY;
    /// @notice The server's leanSPHINCS key, which the proofs check. The pool only names it, so every owner proves
    /// against the same one.
    bytes32 public immutable PROOF_KEY;
    /// @notice What the proofs, the leaves and the signatures bind to this pool.
    bytes32 public immutable DOMAIN;
    /// @notice The most one session costs, and the cut of an escape from a spent state.
    uint64 public immutable CAP;
    /// @notice The most one note holds.
    uint64 public immutable LIMIT;
    /// @notice How long a note lasts. A session needs the note to outlive it by WINDOW.
    uint48 public immutable TERM;
    /// @notice How long the server has to answer an escape. It outlasts the time the sequencer can keep a transaction
    /// out, 28,800 blocks of Ethereum or about four days on Robinhood Chain.
    uint48 public immutable WINDOW;

    mapping(uint256 index => Note) private _notes;
    mapping(uint256 index => Escape) private _escapes;
    // Starts each owner has used, by keccak256(abi.encode(owner, start)).
    mapping(bytes32 key => bool) private _used;
    /// @notice What an owner could not be paid, because the token was paused or had frozen it. See claim.
    mapping(address owner => uint256) public owed;
    /// @notice How many notes were made. The next one gets this index.
    uint256 public count;
    /// @notice What the server has earned and not collected.
    uint256 public earned;
    bool public stopped;

    event Deposited(uint256 indexed index, address indexed owner, bytes32 start, uint64 amount, uint48 expiry);
    event Escaped(uint256 indexed index, bytes32 indexed current, bytes32 indexed next, uint64 payout, uint48 due);
    event Cut(uint256 indexed index, bytes32 secret, uint64 payout);
    event Cancelled(uint256 indexed index, bytes32 secret, uint64 most);
    event Settled(uint256 indexed index, address indexed owner, uint64 payout, uint64 spent);
    event Held(address indexed owner, uint256 amount);
    event Claimed(address indexed owner, uint256 amount);
    event Collected(uint256 amount);
    event Stopped();

    error BadConfig();
    error DepositsStopped();
    error BadAmount();
    error PoolFull();
    error UsedStart();
    error NoNote(uint256 index);
    error NotOwner(uint256 index);
    error NotServer();
    error Expired(uint256 index);
    error NotExpired(uint256 index);
    error EscapeOpen(uint256 index);
    error NoEscape(uint256 index);
    error TooEarly(uint256 due);
    error TooLate(uint256 due);
    error BadOpening();
    error BadSignature();
    error WrongSecret();

    constructor(
        address token,
        address verifier,
        address server,
        bytes32 signingKey,
        bytes32 proofKey,
        uint64 cap,
        uint64 limit,
        uint48 term,
        uint48 window
    ) {
        if (
            token == address(0) || verifier == address(0) || server == address(0) || signingKey == 0 || proofKey == 0
                || cap == 0 || limit < cap || window < 5 days || term <= window || term > 365 days
        ) revert BadConfig();
        TOKEN = token;
        VERIFIER = IPqVerifier(verifier);
        SERVER = server;
        SIGNING_KEY = signingKey;
        PROOF_KEY = proofKey;
        DOMAIN = keccak256(abi.encode(block.chainid, address(this)));
        CAP = cap;
        LIMIT = limit;
        TERM = term;
        WINDOW = window;
    }

    /// @notice Makes a note of `amount`, paid by the caller, who is the only address it is ever paid back to.
    /// @param start startOf the first two nullifiers and a blind that only the owner knows.
    function deposit(uint64 amount, bytes32 start) external returns (uint256 index) {
        if (stopped) revert DepositsStopped();
        if (amount < CAP || amount > LIMIT) revert BadAmount();
        index = count++;
        if (index >> DEPTH != 0) revert PoolFull();
        bytes32 key = keccak256(abi.encode(msg.sender, start));
        if (_used[key]) revert UsedStart();
        _used[key] = true;
        Note storage n = _notes[index];
        uint48 expiry = SafeCastLib.toUint48(block.timestamp) + TERM;
        (n.owner, n.expiry, n.amount, n.most, n.start) = (msg.sender, expiry, amount, amount, start);
        // forge-lint: disable-next-line(reentrancy-events)
        emit Deposited(index, msg.sender, start, amount, expiry);
        SafeTransferLib.safeTransferFrom(TOKEN, msg.sender, address(this), amount);
    }

    /// @notice Closes a note at what the server agreed is left of it, whether or not an escape is open.
    /// @param signature the server's, over closingOf(index, payout).
    function close(uint256 index, uint64 payout, bytes calldata signature) external {
        Note storage n = _owned(index);
        if (payout > n.most) revert BadAmount();
        _verify(CLOSE_CONTEXT, closingOf(index, payout), signature);
        _settle(index, n, payout);
    }

    /// @notice Starts closing a note without the server, from its latest state. The server has WINDOW to answer.
    /// @param signature the server's, over the state; empty for a note that never had a session signed.
    function escape(uint256 index, State calldata s, bytes calldata signature) external {
        Note storage n = _owned(index);
        // Expiries are days away; seconds of drift do not matter here or below.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > n.expiry) revert Expired(index);
        if (_escapes[index].due != 0) revert EscapeOpen(index);
        if (signature.length == 0) {
            if (s.amount != n.amount || s.cost != 0 || startOf(s.current, s.next, s.blind) != n.start) {
                revert BadOpening();
            }
        } else {
            _verify(STATE_CONTEXT, signedOf(leafOf(index), s), signature);
        }
        uint64 payout = s.amount - s.cost;
        if (payout > n.most) payout = n.most;
        uint48 due = SafeCastLib.toUint48(block.timestamp) + WINDOW;
        _escapes[index] = Escape(due, payout, s.current, s.next);
        // forge-lint: disable-next-line(reentrancy-events)
        emit Escaped(index, s.current, s.next, payout, due);
    }

    /// @notice Answers an open escape with a secret the owner showed when it spent a state. The secret of the state
    /// after the escape's proves it stale: the escape is cancelled, and the note's most falls by CAP. The secret of
    /// the escape's own state proves one more session was served from it: the payout falls by CAP, once.
    /// @dev Anyone may answer: only a spent state's secret is ever known to more than the owner.
    function answer(uint256 index, bytes32 secret) external {
        Escape storage e = _escapes[index];
        if (e.due == 0) revert NoEscape(index);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= e.due) revert TooLate(e.due);
        bytes32 nullifier = nullifierOf(secret);
        if (nullifier == e.next) {
            uint64 most = _less(_notes[index].most);
            _notes[index].most = most;
            delete _escapes[index];
            // forge-lint: disable-next-line(reentrancy-events)
            emit Cancelled(index, secret, most);
        } else if (nullifier == e.current) {
            uint64 payout = _less(e.payout);
            (e.payout, e.current) = (payout, 0);
            // forge-lint: disable-next-line(reentrancy-events)
            emit Cut(index, secret, payout);
        } else {
            revert WrongSecret();
        }
    }

    /// @notice Pays an escape the server did not cancel in time. Anyone may call it.
    function finish(uint256 index) external {
        Escape storage e = _escapes[index];
        if (e.due == 0) revert NoEscape(index);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < e.due) revert TooEarly(e.due);
        _settle(index, _notes[index], e.payout);
    }

    /// @notice Gives the server a note its owner left past its expiry. An open escape comes first.
    function expire(uint256 index) external {
        Note storage n = _notes[index];
        if (n.owner == address(0)) revert NoNote(index);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp <= n.expiry) revert NotExpired(index);
        if (_escapes[index].due != 0) revert EscapeOpen(index);
        _settle(index, n, 0);
    }

    /// @notice Sends an owner what the token refused to when its note was settled. Anyone may call it.
    function claim(address owner) external {
        uint256 amount = owed[owner];
        owed[owner] = 0;
        emit Claimed(owner, amount);
        SafeTransferLib.safeTransfer(TOKEN, owner, amount);
    }

    /// @notice Sends the server what it earned. Anyone may call it.
    function collect() external {
        uint256 amount = earned;
        earned = 0;
        emit Collected(amount);
        SafeTransferLib.safeTransfer(TOKEN, SERVER, amount);
    }

    /// @notice Refuses every later deposit, for good. Notes already made keep all their rights.
    function stop() external {
        if (msg.sender != SERVER) revert NotServer();
        stopped = true;
        emit Stopped();
    }

    /// @dev The note is deleted before anything is sent. An owner the token will not pay is owed its payout, so it can
    /// hold up neither the note nor what the server earned on it.
    function _settle(uint256 index, Note storage n, uint64 payout) private {
        address owner = n.owner;
        uint64 spent = n.amount - payout;
        delete _notes[index];
        delete _escapes[index];
        earned += spent;
        emit Settled(index, owner, payout, spent);
        if (payout == 0) return;
        try IERC20Transfer(TOKEN).transfer(owner, payout) returns (bool sent) {
            if (sent) return;
        } catch {}
        owed[owner] += payout;
        // forge-lint: disable-next-line(reentrancy-events)
        emit Held(owner, payout);
    }

    function _owned(uint256 index) private view returns (Note storage n) {
        n = _notes[index];
        if (n.owner == address(0)) revert NoNote(index);
        if (n.owner != msg.sender) revert NotOwner(index);
    }

    function _verify(bytes memory context, bytes32 message, bytes calldata signature) private view {
        if (!VERIFIER.verify(abi.encodePacked(SIGNING_KEY), context, abi.encodePacked(message), signature)) {
            revert BadSignature();
        }
    }

    function _less(uint64 amount) private view returns (uint64) {
        return amount > CAP ? amount - CAP : 0;
    }

    /// @notice A note, all zero once it is settled.
    function noteOf(uint256 index) external view returns (Note memory) {
        return _notes[index];
    }

    /// @notice A note's open escape, all zero if it has none.
    function escapeOf(uint256 index) external view returns (Escape memory) {
        return _escapes[index];
    }

    function nullifierOf(bytes32 secret) public view returns (bytes32) {
        return Blake2s.hash(abi.encodePacked(NULLIFIER, DOMAIN, secret));
    }

    function startOf(bytes32 first, bytes32 second, bytes32 blind) public pure returns (bytes32) {
        return Blake2s.hash(abi.encodePacked(START, first, second, blind));
    }

    /// @notice The note's leaf in the tree the proofs open.
    function leafOf(uint256 index) public view returns (bytes32) {
        Note storage n = _notes[index];
        if (n.owner == address(0)) revert NoNote(index);
        bytes32 owner = bytes32(uint256(uint160(n.owner)));
        return Blake2s.hash(
            abi.encodePacked(
                LEAF, DOMAIN, owner, n.start, _le(n.amount), _le(n.expiry), _le(SafeCastLib.toUint64(index))
            )
        );
    }

    /// @notice What the server signs after a session, with both of its keys.
    function signedOf(bytes32 leaf, State calldata s) public view returns (bytes32) {
        bytes32 state = Blake2s.hash(abi.encodePacked(STATE, _le(s.amount), leaf, s.blind, s.current, s.next));
        return Blake2s.hash(abi.encodePacked(SIGNED, _le(s.cost), DOMAIN, state));
    }

    /// @notice What the server signs to close a note at `payout`.
    function closingOf(uint256 index, uint64 payout) public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN, index, payout));
    }

    function _le(uint64 value) private pure returns (bytes8) {
        return bytes8(bytes32(LibBit.reverseBytes(uint256(value))));
    }
}
