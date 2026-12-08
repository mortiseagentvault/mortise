// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {ChainlinkPrice, Feed} from "./modules/ChainlinkPrice.sol";
import {BellwetherCheck} from "./BellwetherCheck.sol";
import {BellwetherCurves} from "./BellwetherCurves.sol";

interface IArbSys {
    function arbBlockNumber() external view returns (uint256);
    function arbBlockHash(uint256 blockNumber) external view returns (bytes32);
}

/// @title BellwetherLadder
/// @notice A public measure of how large an elliptic curve discrete logarithm anyone can solve, with a reward pot.
/// Rungs are the 20 challenges of "Brace for impact" (arXiv 2508.14011), 6 to 256 bits; every solution is recorded
/// for good and rungs from 144 bits pay a share of the pot. Speed tests give a fresh point on a 144, 160 or 176 bit
/// curve and record how long the answer took. signal() turns both into a level from 0 to 3 that anyone can read.
/// @dev No owner, no upgrade. ETH leaves only as a reward to the recipient a solver committed to. Answers go through
/// commit and reveal: a commitment binds the answer and its recipient, so an answer seen in a reveal cannot be taken.
/// Block numbers are L2 numbers from ArbSys; on Robinhood Chain block.number is an L1 estimate.
contract BellwetherLadder is ReentrancyGuardTransient {
    using ChainlinkPrice for Feed;

    struct Commitment {
        uint64 seq;
        uint64 l2Block;
    }

    /// @dev k is 0 until the rung falls. The winner is the earliest commitment revealed before finalAt.
    struct Rung {
        uint256 k;
        address recipient;
        uint64 winnerSeq;
        uint64 fellAt;
        uint64 finalAt;
        bool claimed;
    }

    struct SpeedTest {
        uint16 bits;
        uint8 curve;
        uint64 openBlock;
        uint64 openedAt;
        uint64 sealSeq;
        uint64 sealedAt;
        uint64 took;
        address solver;
        uint256 qx;
        uint256 qy;
    }

    IArbSys internal constant ARB_SYS = IArbSys(address(0x64));

    /// @notice A later reveal of an earlier commitment takes the rung for one day after it falls.
    uint64 public constant REVEAL_WINDOW = 1 days;
    /// @notice A speed test must be answered within one day of its opening. The clock starts at the opening, not
    /// the seal: the point is fixed once the seed block exists, so a late seal would hide time spent solving.
    uint256 public constant ANSWER_WINDOW = 1 days;
    /// @notice The speed-test point comes from the hash of the L2 block this many blocks after the opening.
    uint256 public constant SEED_DELAY = 4;
    /// @notice ArbSys gives the hash of the last 256 L2 blocks only; a test not sealed in time expires.
    uint256 public constant HASH_WINDOW = 256;
    /// @notice Reward caps in USD with 18 decimals: 1% of the classical cost with a 100x margin.
    uint256 public constant CAP_144_USD = 904e18;
    uint256 public constant CAP_160_USD = 231_000e18;
    uint256 public constant GAS_STIPEND = 100_000;

    bytes32 internal constant RUNG_TAG = keccak256("bellwether.rung");
    bytes32 internal constant SPEED_TAG = keccak256("bellwether.speed");

    Feed internal _ethUsd;

    uint64 public sequence;
    uint256 public speedTestCount;
    uint256 public totalOwed;
    uint256 public highestFallenBits;
    uint8 internal _speedLevel;

    mapping(bytes32 hash => Commitment) public commitments;
    mapping(uint256 index => Rung) internal _rungs;
    mapping(uint256 id => SpeedTest) internal _tests;
    /// @notice Fastest passed speed test per size, in seconds from opening to answer; fastestSolver is zero when
    /// none passed.
    mapping(uint256 bits => uint64) public fastestSeconds;
    mapping(uint256 bits => address) public fastestSolver;
    mapping(address payee => uint256) public owed;

    event Received(address indexed from, uint256 amount);
    event Committed(bytes32 indexed hash, uint64 seq, uint64 l2Block);
    event RungFell(uint256 indexed index, uint256 bits, uint256 k, address indexed recipient, uint64 seq);
    event RungWinnerReplaced(uint256 indexed index, address indexed recipient, uint64 seq);
    event RewardPaid(uint256 indexed index, address indexed recipient, uint256 amount);
    event Owed(address indexed payee, uint256 amount);
    event Released(address indexed payee, uint256 amount);
    event TestOpened(uint256 indexed id, uint256 bits, uint64 openBlock);
    event TestSealed(uint256 indexed id, uint256 curve, uint256 qx, uint256 qy);
    event TestPassed(uint256 indexed id, uint256 bits, address indexed solver, uint64 took);

    error ZeroAddress();
    error BadFeed();
    error BadCurve(uint256 id);
    error AlreadyCommitted();
    error NoCommitment();
    error SameBlock();
    error WrongAnswer();
    error RungFinal(uint256 index);
    error NotFallen(uint256 index);
    error NotFinal(uint64 finalAt);
    error AlreadyClaimed(uint256 index);
    error NoReward(uint256 index);
    error NoPrice();
    error NothingOwed();
    error BadSize(uint256 bits);
    error NoSuchTest(uint256 id);
    error TooSoon();
    error Expired();
    error AlreadySealed();
    error NotSealed();
    error BadPoint();
    error CommittedBeforeSeal();
    error AlreadyPassed();

    /// @param ethUsd The Chainlink ETH/USD feed, read for the 144 and 160 bit caps, and the oldest answer accepted.
    /// @dev Every rung and speed-test curve is checked here: base and challenge points on the curve and n * base = O.
    constructor(Feed memory ethUsd) {
        if (ethUsd.feed == address(0) || ethUsd.maxAge == 0 || ethUsd.stockToken != address(0)) revert BadFeed();
        _ethUsd = ethUsd;
        for (uint256 i; i < BellwetherCurves.RUNGS; ++i) {
            (uint256 p, uint256 n, uint256 px, uint256 py, uint256 qx, uint256 qy) = BellwetherCurves.rung(i);
            if (!BellwetherCheck.onCurve(p, qx, qy) || !_primeOrder(p, n, px, py)) revert BadCurve(i);
        }
        for (uint256 b = 144; b <= 176; b += 16) {
            for (uint256 j; j < BellwetherCurves.SPEED_CURVES; ++j) {
                (uint256 p, uint256 n, uint256 gx, uint256 gy) = BellwetherCurves.speedCurve(b, j);
                if (!_primeOrder(p, n, gx, gy)) revert BadCurve(b * 100 + j);
            }
        }
    }

    /// @notice Donations and the splitter's share. Accepted from anyone, always.
    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    function donate() external payable {
        emit Received(msg.sender, msg.value);
    }

    /*//////////////////////////////////////////////////////////////
                               COMMITMENTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Records a commitment: rungHash or speedHash of the answer. Reveal it in a later L2 block.
    function commit(bytes32 hash) external {
        if (commitments[hash].seq != 0) revert AlreadyCommitted();
        uint64 seq = ++sequence;
        uint64 l2Block = _l2Block();
        commitments[hash] = Commitment(seq, l2Block);
        emit Committed(hash, seq, l2Block);
    }

    function rungHash(uint256 index, uint256 k, address recipient, bytes32 salt) public view returns (bytes32) {
        return keccak256(abi.encode(RUNG_TAG, address(this), index, k, recipient, salt));
    }

    function speedHash(uint256 id, uint256 k, address solver, bytes32 salt) public view returns (bytes32) {
        return keccak256(abi.encode(SPEED_TAG, address(this), id, k, solver, salt));
    }

    /*//////////////////////////////////////////////////////////////
                                  RUNGS
    //////////////////////////////////////////////////////////////*/

    /// @notice Reveals the answer k of rung `index`: k * P == Q. The first correct reveal makes the rung fall; for
    /// REVEAL_WINDOW after that, a reveal of an earlier commitment to the same k takes the rung.
    function revealRung(uint256 index, uint256 k, address recipient, bytes32 salt) external {
        if (recipient == address(0)) revert ZeroAddress();
        Commitment memory c = _committed(rungHash(index, k, recipient, salt));
        Rung storage r = _rungs[index];
        if (r.k == 0) {
            if (!_isRungAnswer(index, k)) revert WrongAnswer();
            r.k = k;
            r.recipient = recipient;
            r.winnerSeq = c.seq;
            r.fellAt = _now();
            r.finalAt = _now() + REVEAL_WINDOW;
            uint256 bits = BellwetherCurves.rungBits(index);
            if (bits > highestFallenBits) highestFallenBits = bits;
            // The only calls before this are reads (ArbSys).
            // forge-lint: disable-next-line(reentrancy-events)
            emit RungFell(index, bits, k, recipient, c.seq);
            return;
        }
        // The answer is unique in [1, n), so a match with the recorded k is a correct answer.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= r.finalAt) revert RungFinal(index);
        if (k != r.k) revert WrongAnswer();
        if (c.seq < r.winnerSeq) {
            r.recipient = recipient;
            r.winnerSeq = c.seq;
            emit RungWinnerReplaced(index, recipient, c.seq);
        }
    }

    /// @notice Pays the reward of a fallen rung to its winner, once REVEAL_WINDOW has passed. Anyone can call it.
    function claimReward(uint256 index) external nonReentrant returns (uint256 amount) {
        Rung storage r = _rungs[index];
        if (r.k == 0) revert NotFallen(index);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < r.finalAt) revert NotFinal(r.finalAt);
        if (r.claimed) revert AlreadyClaimed(index);
        amount = rewardOf(index);
        if (amount == 0) revert NoReward(index);
        r.claimed = true;
        address recipient = r.recipient;
        // The only call before this reads the price feed; the transfer comes after.
        // forge-lint: disable-next-line(reentrancy-events)
        emit RewardPaid(index, recipient, amount);
        _pay(recipient, amount);
    }

    /// @notice What rung `index` would pay now: its share of the pot, capped in USD at 144 and 160 bits.
    function rewardOf(uint256 index) public view returns (uint256 amount) {
        uint256 bits = BellwetherCurves.rungBits(index);
        uint256 percent = sharePercent(bits);
        if (percent == 0) return 0;
        amount = potBalance() * percent / 100;
        if (amount == 0) return 0;
        uint256 capUsd = bits == 144 ? CAP_144_USD : bits == 160 ? CAP_160_USD : 0;
        if (capUsd != 0) {
            uint256 price = _ethUsd.read();
            if (price == 0) revert NoPrice();
            uint256 cap = capUsd * 1e18 / price;
            if (amount > cap) amount = cap;
        }
    }

    /// @notice Share of the pot paid for a rung of `bits` bits. Below 144 and at 256 a rung is recorded only.
    function sharePercent(uint256 bits) public pure returns (uint256) {
        if (bits == 144) return 5;
        if (bits == 160) return 10;
        if (bits == 176) return 15;
        if (bits == 192) return 20;
        if (bits == 208) return 30;
        if (bits == 224 || bits == 240) return 100;
        return 0;
    }

    /// @notice ETH that rewards can still draw on: the balance less what failed transfers left owed.
    function potBalance() public view returns (uint256) {
        return address(this).balance - totalOwed;
    }

    function rungOf(uint256 index) external view returns (Rung memory) {
        return _rungs[index];
    }

    /*//////////////////////////////////////////////////////////////
                               SPEED TESTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Opens a speed test of 144, 160 or 176 bits. Seal it after SEED_DELAY blocks and within HASH_WINDOW.
    function openTest(uint256 bits) external returns (uint256 id) {
        if (bits != 144 && bits != 160 && bits != 176) revert BadSize(bits);
        id = ++speedTestCount;
        uint64 openBlock = _l2Block();
        SpeedTest storage t = _tests[id];
        // forge-lint: disable-next-line(unsafe-typecast)
        t.bits = uint16(bits);
        t.openBlock = openBlock;
        t.openedAt = _now();
        emit TestOpened(id, bits, openBlock);
    }

    /// @notice Seals test `id`: the hash of L2 block openBlock + SEED_DELAY picks one of the 8 curves of the size and
    /// a point on it. x is the first of h, h + 1, ... (h from the seed, mod p) with x^3 + 7 a square; the caller
    /// gives y, either root, and the root at most (p - 1) / 2 is kept.
    function sealTest(uint256 id, uint256 y) external {
        SpeedTest storage t = _tests[id];
        if (t.bits == 0) revert NoSuchTest(id);
        if (t.sealSeq != 0) revert AlreadySealed();
        uint256 target = uint256(t.openBlock) + SEED_DELAY;
        uint256 current = _l2Block();
        if (current <= target) revert TooSoon();
        if (current - target > HASH_WINDOW) revert Expired();
        bytes32 seed = keccak256(abi.encode(SPEED_TAG, address(this), id, ARB_SYS.arbBlockHash(target)));
        uint256 curve = uint256(seed) % BellwetherCurves.SPEED_CURVES;
        (uint256 p,,,) = BellwetherCurves.speedCurve(t.bits, curve);
        (uint256 qx, uint256 qy) = _pointFromSeed(p, uint256(seed), y);
        // forge-lint: disable-next-line(unsafe-typecast)
        t.curve = uint8(curve);
        t.qx = qx;
        t.qy = qy;
        t.sealSeq = ++sequence;
        t.sealedAt = _now();
        emit TestSealed(id, curve, qx, qy);
    }

    /// @notice Reveals the answer of test `id` for `solver`: k * G == Q. The commitment must come after the seal,
    /// and the reveal within ANSWER_WINDOW of the opening. The first correct reveal passes the test and names the
    /// solver; whoever orders transactions could put a copied reveal first, which changes the name, not the signal.
    function answerTest(uint256 id, uint256 k, address solver, bytes32 salt) external {
        if (solver == address(0)) revert ZeroAddress();
        SpeedTest storage t = _tests[id];
        if (t.sealSeq == 0) revert NotSealed();
        if (t.solver != address(0)) revert AlreadyPassed();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > uint256(t.openedAt) + ANSWER_WINDOW) revert Expired();
        Commitment memory c = _committed(speedHash(id, k, solver, salt));
        if (c.seq < t.sealSeq) revert CommittedBeforeSeal();
        (uint256 p, uint256 n, uint256 gx, uint256 gy) = BellwetherCurves.speedCurve(t.bits, t.curve);
        if (!BellwetherCheck.check(p, n, gx, gy, t.qx, t.qy, k)) revert WrongAnswer();
        uint64 took = _now() - t.openedAt;
        t.solver = solver;
        t.took = took;
        uint256 bits = t.bits;
        // Durations, not deadlines: a few seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (fastestSolver[bits] == address(0) || took < fastestSeconds[bits]) {
            fastestSeconds[bits] = took;
            fastestSolver[bits] = solver;
        }
        uint8 level = bits == 176 ? 3 : bits == 160 ? 2 : 1;
        if (level > _speedLevel) _speedLevel = level;
        // The only calls before this are reads (ArbSys).
        // forge-lint: disable-next-line(reentrancy-events)
        emit TestPassed(id, bits, solver, took);
    }

    function testOf(uint256 id) external view returns (SpeedTest memory) {
        return _tests[id];
    }

    /*//////////////////////////////////////////////////////////////
                                 SIGNAL
    //////////////////////////////////////////////////////////////*/

    /// @notice 0 none; 1 a rung of 160 bits or a 144 bit speed test; 2 176 bits or a 160 bit test; 3 192 bits or a
    /// 176 bit test. Rungs below 160 bits never raise it. It never goes down.
    function signal() external view returns (uint8) {
        uint256 b = highestFallenBits;
        uint8 fromRungs = b >= 192 ? 3 : b >= 176 ? 2 : b >= 160 ? 1 : 0;
        return fromRungs > _speedLevel ? fromRungs : _speedLevel;
    }

    /*//////////////////////////////////////////////////////////////
                                 PAYMENTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Sends a payee what a failed reward transfer left owed to it, with all the gas it needs.
    function release(address payee) external nonReentrant {
        uint256 amount = owed[payee];
        if (amount == 0) revert NothingOwed();
        owed[payee] = 0;
        totalOwed -= amount;
        // forge-lint: disable-next-line(reentrancy-events)
        emit Released(payee, amount);
        // Only reward winners are ever owed.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(payee, amount);
    }

    function _pay(address payee, uint256 amount) private {
        // Paid only to the recipient a winning commitment named.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        if (!SafeTransferLib.trySafeTransferETH(payee, amount, GAS_STIPEND)) {
            owed[payee] += amount;
            totalOwed += amount;
            // forge-lint: disable-next-line(reentrancy-events)
            emit Owed(payee, amount);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 INTERNAL
    //////////////////////////////////////////////////////////////*/

    function _isRungAnswer(uint256 index, uint256 k) private pure returns (bool) {
        (uint256 p, uint256 n, uint256 px, uint256 py, uint256 qx, uint256 qy) = BellwetherCurves.rung(index);
        return BellwetherCheck.check(p, n, px, py, qx, qy, k);
    }

    function _committed(bytes32 hash) private view returns (Commitment memory c) {
        c = commitments[hash];
        if (c.seq == 0) revert NoCommitment();
        if (c.l2Block >= _l2Block()) revert SameBlock();
    }

    function _now() private view returns (uint64) {
        // A unix time fits in 64 bits for billions of years.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(block.timestamp);
    }

    function _l2Block() private view returns (uint64) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(ARB_SYS.arbBlockNumber());
    }

    /// @dev n is prime and (n - 1) * G == -G, so G is on the curve, not infinity, and n * G = O.
    function _primeOrder(uint256 p, uint256 n, uint256 gx, uint256 gy) internal pure returns (bool) {
        if (gy == 0 || gy >= p) return false;
        return BellwetherCheck.check(p, n, gx, gy, gx, p - gy, n - 1);
    }

    function _pointFromSeed(uint256 p, uint256 seed, uint256 y) private view returns (uint256 x, uint256 yKept) {
        if (y >= p) revert BadPoint();
        uint256 h = seed % p;
        for (uint256 d = 0;; ++d) {
            x = addmod(h, d, p);
            uint256 rhs = addmod(mulmod(mulmod(x, x, p), x, p), 7, p);
            // Euler's criterion; rhs is never 0 on a curve of odd prime order.
            if (_modExp(rhs, (p - 1) / 2, p) == 1) {
                if (mulmod(y, y, p) != rhs) revert BadPoint();
                yKept = y > (p - 1) / 2 ? p - y : y;
                return (x, yKept);
            }
        }
    }

    function _modExp(uint256 base, uint256 e, uint256 m) private view returns (uint256 r) {
        (bool ok, bytes memory ret) =
            address(0x05).staticcall(abi.encode(uint256(32), uint256(32), uint256(32), base, e, m));
        if (!ok || ret.length != 32) revert BadPoint();
        r = abi.decode(ret, (uint256));
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
