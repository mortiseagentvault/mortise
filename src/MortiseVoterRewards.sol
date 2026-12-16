// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

interface ICreatorFeeSplitter {
    function LAUNCH() external view returns (address);
    function POT_DIVISOR() external view returns (uint256);
    function distribute() external returns (uint256 claimed);
}

/// @title MortiseVoterRewards
/// @notice Pays the wallets that vote on Mortise Bench a share of the MORTISE creator fees equal to the Bellwether
/// pot's: claimed / 10 of every claim made through `run`. The launch wallet keeps a reserve here, and each claim moves
/// that share from the reserve into the pot. When a vote closes, the operator posts the voters and their counted
/// MORTISE as a Merkle root; the launch wallet can void it for one day, then anyone can pay each voter their part of
/// the pot. ETH here leaves only to voters, or as reserve back to the launch wallet. There is no owner and no upgrade.
/// @dev A voter whose transfer fails within the gas stipend gets the amount recorded in `owed`, which anyone can push
/// later with all the gas it needs.
contract MortiseVoterRewards is ReentrancyGuardTransient {
    /// @notice Voters get claimed / SHARE_DIVISOR of each claim, rounded down: the same 10% the Bellwether pot gets.
    uint256 public constant SHARE_DIVISOR = 10;
    uint256 public constant VETO_WINDOW = 1 days;
    /// @notice After this long, what a vote's voters were not paid goes back to the pot for the next vote.
    uint256 public constant PAY_WINDOW = 30 days;
    uint256 public constant GAS_STIPEND = 100_000;

    ICreatorFeeSplitter public immutable SPLITTER;
    address public immutable LAUNCH;

    address public operator;
    /// @notice ETH the launch wallet put here to cover the voter share of future claims.
    uint256 public reserve;
    /// @notice Voter share of past claims the reserve did not cover yet.
    uint256 public shortfall;
    /// @notice ETH waiting for the next closed vote.
    uint256 public pot;

    struct Round {
        bytes32 root;
        uint256 totalWeight;
        uint256 amount;
        uint256 paid;
        uint64 payableAt;
        bool expired;
    }

    mapping(bytes32 proposal => Round) internal _rounds;
    mapping(bytes32 proposal => mapping(address voter => bool)) public isPaid;
    mapping(address voter => uint256) public owed;
    /// @notice Splitter claims made outside `run` whose voter share the launch wallet already added, by claim id.
    mapping(bytes32 claim => bool) public shareAdded;

    event Funded(uint256 amount, uint256 reserve);
    event ReserveWithdrawn(uint256 amount, uint256 reserve);
    event ShareAdded(uint256 claimed, uint256 share);
    event OutsideClaimAdded(bytes32 indexed claim);
    event ShortfallReduced(uint256 amount, uint256 shortfall);
    event Covered(uint256 amount, uint256 pot, uint256 shortfall);
    event Proposed(bytes32 indexed proposal, bytes32 root, uint256 totalWeight, uint256 amount, uint64 payableAt);
    event Vetoed(bytes32 indexed proposal, uint256 amount);
    event Paid(bytes32 indexed proposal, address indexed voter, uint256 weight, uint256 amount);
    event Owed(address indexed voter, uint256 amount);
    event Released(address indexed voter, address to, uint256 amount);
    event Expired(bytes32 indexed proposal, uint256 unpaid);
    event OperatorSet(address operator);

    error ZeroAddress();
    error WrongSplitter();
    error NotLaunch();
    error NotOperator();
    error NothingToPay();
    error RoundExists();
    error NoRound();
    error TooLate();
    error TooEarly(uint64 at);
    error RoundExpired();
    error AlreadyPaid();
    error BadProof();
    error OverPaid();
    error NothingOwed();
    error ReserveTooLow();
    error ClaimAlreadyAdded();
    error ShortfallTooLow();

    modifier onlyLaunch() {
        if (msg.sender != LAUNCH) revert NotLaunch();
        _;
    }

    constructor(ICreatorFeeSplitter splitter, address operator_) {
        if (address(splitter) == address(0) || operator_ == address(0)) revert ZeroAddress();
        if (splitter.POT_DIVISOR() != SHARE_DIVISOR) revert WrongSplitter();
        SPLITTER = splitter;
        LAUNCH = splitter.LAUNCH();
        operator = operator_;
        emit OperatorSet(operator_);
    }

    /// @notice ETH from the launch wallet adds to the reserve; nobody else sends ETH here.
    receive() external payable onlyLaunch {
        _fund();
    }

    function fund() external payable onlyLaunch {
        _fund();
    }

    /// @notice Claims the splitter's creator fees and moves the voter share, the same as the pot's, from the reserve.
    function run() external nonReentrant returns (uint256 claimed, uint256 share) {
        claimed = SPLITTER.distribute();
        share = claimed / SHARE_DIVISOR;
        if (share != 0) {
            shortfall += share;
            // nonReentrant; distribute pays the pot and the launch wallet, and neither can reach run again.
            // forge-lint: disable-next-line(reentrancy-events)
            emit ShareAdded(claimed, share);
        }
        _cover();
    }

    /// @notice Adds the voter share of a claim someone made by calling the splitter directly instead of `run`.
    /// `claim` names that claim (the hash of the transaction that emitted the splitter's Distributed event and the
    /// event's log index) so the same claim cannot be added twice. The share is only recorded here; the next `run` or
    /// deposit moves it from the reserve, so `reduceShortfall` can still correct a wrong amount until then.
    function addShare(bytes32 claim, uint256 claimed) external onlyLaunch {
        if (shareAdded[claim]) revert ClaimAlreadyAdded();
        shareAdded[claim] = true;
        emit OutsideClaimAdded(claim);
        uint256 share = claimed / SHARE_DIVISOR;
        shortfall += share;
        emit ShareAdded(claimed, share);
    }

    /// @notice Corrects a shortfall that a wrong `addShare` amount recorded, before the next `run` or deposit covers it.
    function reduceShortfall(uint256 amount) external onlyLaunch {
        if (amount > shortfall) revert ShortfallTooLow();
        shortfall -= amount;
        emit ShortfallReduced(amount, shortfall);
    }

    function withdrawReserve(uint256 amount) external nonReentrant onlyLaunch {
        if (amount > reserve) revert ReserveTooLow();
        reserve -= amount;
        // forge-lint: disable-next-line(reentrancy-events)
        emit ReserveWithdrawn(amount, reserve);
        SafeTransferLib.safeTransferETH(LAUNCH, amount);
    }

    function setOperator(address operator_) external onlyLaunch {
        if (operator_ == address(0)) revert ZeroAddress();
        operator = operator_;
        emit OperatorSet(operator_);
    }

    /// @notice Assigns the whole pot to a closed vote. `root` commits to (proposal, voter, weight) leaves, where weight
    /// is the MORTISE the vote counted for that voter; each voter gets amount * weight / totalWeight.
    function propose(bytes32 proposal, bytes32 root, uint256 totalWeight) external {
        if (msg.sender != operator) revert NotOperator();
        if (root == bytes32(0) || totalWeight == 0) revert NothingToPay();
        Round storage r = _rounds[proposal];
        if (r.root != bytes32(0) || r.expired) revert RoundExists();
        uint256 amount = pot;
        if (amount == 0) revert NothingToPay();
        pot = 0;
        // A unix time plus one day fits in 64 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 at = uint64(block.timestamp + VETO_WINDOW);
        r.root = root;
        r.totalWeight = totalWeight;
        r.amount = amount;
        r.payableAt = at;
        emit Proposed(proposal, root, totalWeight, amount, at);
    }

    /// @notice Voids a proposed payout before it can be paid; its amount goes back to the pot.
    function veto(bytes32 proposal) external onlyLaunch {
        Round storage r = _rounds[proposal];
        if (r.root == bytes32(0)) revert NoRound();
        // The window is one day; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= r.payableAt) revert TooLate();
        uint256 amount = r.amount;
        delete _rounds[proposal];
        pot += amount;
        emit Vetoed(proposal, amount);
    }

    /// @notice Pays one voter of a closed vote. Anyone can call it once the veto window is over.
    function pay(bytes32 proposal, address voter, uint256 weight, bytes32[] calldata proof) external nonReentrant {
        Round storage r = _rounds[proposal];
        if (r.root == bytes32(0)) revert NoRound();
        if (r.expired) revert RoundExpired();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < r.payableAt) revert TooEarly(r.payableAt);
        if (isPaid[proposal][voter]) revert AlreadyPaid();
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(proposal, voter, weight))));
        if (!MerkleProofLib.verifyCalldata(proof, r.root, leaf)) revert BadProof();
        uint256 amount = r.amount * weight / r.totalWeight;
        if (r.paid + amount > r.amount) revert OverPaid();
        isPaid[proposal][voter] = true;
        r.paid += amount;
        // nonReentrant; the only external call is the transfer below.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Paid(proposal, voter, weight, amount);
        // The voter and weight are proven against the root the operator posted and the launch wallet let stand.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        if (amount != 0 && !SafeTransferLib.trySafeTransferETH(voter, amount, GAS_STIPEND)) {
            owed[voter] += amount;
            // forge-lint: disable-next-line(reentrancy-events)
            emit Owed(voter, amount);
        }
    }

    /// @notice Sends a voter what a failed transfer left owed to them, with all the gas it needs.
    function release(address voter) external nonReentrant {
        _release(voter, voter);
    }

    /// @notice Lets a voter that cannot take ETH at its own address (a contract without receive) take what it is owed
    /// at another address.
    function releaseTo(address to) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        _release(msg.sender, to);
    }

    /// @notice After the pay window, what a vote did not pay out (rounding dust included) goes back to the pot.
    function expire(bytes32 proposal) external {
        Round storage r = _rounds[proposal];
        if (r.root == bytes32(0)) revert NoRound();
        if (r.expired) revert RoundExpired();
        // PAY_WINDOW is 30 days.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 end = r.payableAt + uint64(PAY_WINDOW);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < end) revert TooEarly(end);
        uint256 unpaid = r.amount - r.paid;
        r.expired = true;
        pot += unpaid;
        emit Expired(proposal, unpaid);
    }

    function roundOf(bytes32 proposal) external view returns (Round memory) {
        return _rounds[proposal];
    }

    /// @notice What `voter` with `weight` gets from a proposed vote.
    function shareOf(bytes32 proposal, uint256 weight) external view returns (uint256) {
        Round storage r = _rounds[proposal];
        if (r.totalWeight == 0 || r.expired) return 0;
        return r.amount * weight / r.totalWeight;
    }

    function _fund() private {
        reserve += msg.value;
        _cover();
        emit Funded(msg.value, reserve);
    }

    function _release(address voter, address to) private {
        uint256 amount = owed[voter];
        if (amount == 0) revert NothingOwed();
        owed[voter] = 0;
        // forge-lint: disable-next-line(reentrancy-events)
        emit Released(voter, to, amount);
        // Only an amount `pay` recorded for this voter, to the voter or where the voter itself asked.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(to, amount);
    }

    /// @dev Moves as much of the shortfall as the reserve holds into the pot.
    function _cover() private {
        uint256 amount = shortfall < reserve ? shortfall : reserve;
        if (amount == 0) return;
        reserve -= amount;
        shortfall -= amount;
        pot += amount;
        // Reached after an external call only from run, which is nonReentrant.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Covered(amount, pot, shortfall);
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
