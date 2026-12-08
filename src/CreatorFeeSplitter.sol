// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

interface IPonsFeeEscrow {
    function claim() external returns (uint256 amount);
    function claimToken(address token) external returns (uint256 amount);
    function balanceOf(address recipient) external view returns (uint256);
    function balanceOfToken(address recipient, address token) external view returns (uint256);
}

interface IPonsLaunchFactory {
    function transferCreatorFeeRecipient(address token, address newRecipient) external;
}

/// @title CreatorFeeSplitter
/// @notice The creator fee recipient of one Pons launch. Each claim from the Pons fee escrow is split on the spot:
/// 10% to the Bellwether pot and 90% to the launch wallet. Only the ETH claimed in that call is split, never ETH the
/// contract already held. Tokens the escrow credits go whole to the launch wallet. The launch wallet can hand the
/// recipient role to another address, but only 30 days after announcing it. There is no owner and no upgrade.
/// @dev A payee that refuses the ETH or runs out of the gas stipend gets its share recorded in `owed`, which anyone
/// can push to it later with all the gas it needs, so one payee never blocks the other.
contract CreatorFeeSplitter is ReentrancyGuardTransient {
    /// @notice The pot gets claimed / POT_DIVISOR, rounded down: 10%.
    uint256 public constant POT_DIVISOR = 10;
    uint256 public constant MOVE_DELAY = 30 days;
    uint256 public constant GAS_STIPEND = 100_000;

    IPonsFeeEscrow public immutable ESCROW;
    IPonsLaunchFactory public immutable FACTORY;
    address public immutable TOKEN;
    address public immutable LAUNCH;
    address public immutable POT;

    mapping(address payee => uint256) public owed;
    address public pendingRecipient;
    uint64 public moveAt;

    event Distributed(uint256 claimed, uint256 toPot, uint256 toLaunch);
    event Owed(address indexed payee, uint256 amount);
    event Released(address indexed payee, uint256 amount);
    event TokenForwarded(address indexed token, uint256 amount);
    event MoveAnnounced(address indexed newRecipient, uint64 moveAt);
    event MoveCancelled(address indexed newRecipient);
    event Moved(address indexed newRecipient);

    error ZeroAddress();
    error SamePayee();
    error NotEscrow();
    error NotLaunch();
    error NothingOwed();
    error NoMove();
    error TooEarly(uint64 moveAt);
    error BadRecipient();

    constructor(IPonsFeeEscrow escrow, IPonsLaunchFactory factory, address token, address launch, address pot) {
        if (
            address(escrow) == address(0) || address(factory) == address(0) || token == address(0)
                || launch == address(0) || pot == address(0)
        ) revert ZeroAddress();
        if (launch == pot) revert SamePayee();
        ESCROW = escrow;
        FACTORY = factory;
        TOKEN = token;
        LAUNCH = launch;
        POT = pot;
    }

    /// @notice ETH comes only from the escrow, so every wei split here was claimed from it.
    receive() external payable {
        if (msg.sender != address(ESCROW)) revert NotEscrow();
    }

    /// @notice Claims the whole ETH credit of this contract from the escrow and splits what arrived.
    function distribute() external nonReentrant returns (uint256 claimed) {
        // The escrow reverts a claim of zero, so an empty credit returns early.
        // forge-lint: disable-next-line(incorrect-strict-equality)
        if (ESCROW.balanceOf(address(this)) == 0) return 0;
        uint256 before = address(this).balance;
        // What arrived is measured from the balance, not taken from the escrow's answer.
        // forge-lint: disable-next-line(unused-return)
        ESCROW.claim();
        claimed = address(this).balance - before;
        (uint256 toPot, uint256 toLaunch) = splitOf(claimed);
        _pay(POT, toPot);
        _pay(LAUNCH, toLaunch);
        // nonReentrant, and the only calls were to the escrow and the two fixed payees.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Distributed(claimed, toPot, toLaunch);
    }

    /// @notice The pot's 10% (rounded down) and the launch wallet's rest of `claimed` wei.
    function splitOf(uint256 claimed) public pure returns (uint256 toPot, uint256 toLaunch) {
        toPot = claimed / POT_DIVISOR;
        toLaunch = claimed - toPot;
    }

    /// @notice Sends a payee the share a failed transfer left owed to it.
    function release(address payee) external nonReentrant {
        uint256 amount = owed[payee];
        if (amount == 0) revert NothingOwed();
        owed[payee] = 0;
        // Logged before the transfer, the only external call here.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Released(payee, amount);
        // Only the pot and the launch wallet are ever owed, so the payee is one of them.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(payee, amount);
    }

    /// @notice Claims this contract's credit of `token` from the escrow, if any, and sends its whole balance of
    /// `token` to the launch wallet.
    function forwardToken(address token) external nonReentrant returns (uint256 amount) {
        // The whole token balance is sent below, so the claimed amount itself is not needed.
        // forge-lint: disable-next-line(unused-return)
        if (ESCROW.balanceOfToken(address(this), token) != 0) ESCROW.claimToken(token);
        amount = SafeTransferLib.balanceOf(token, address(this));
        if (amount != 0) SafeTransferLib.safeTransfer(token, LAUNCH, amount);
        // nonReentrant; the token may run code, but it cannot reach this function again.
        // forge-lint: disable-next-line(reentrancy-events)
        emit TokenForwarded(token, amount);
    }

    /// @notice Starts the 30 days before the recipient role can move to `newRecipient`. Announcing again restarts it.
    function announceMove(address newRecipient) external {
        if (msg.sender != LAUNCH) revert NotLaunch();
        if (newRecipient == address(0) || newRecipient == address(this)) revert BadRecipient();
        // A unix time plus 30 days fits in 64 bits for billions of years.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 at = uint64(block.timestamp + MOVE_DELAY);
        pendingRecipient = newRecipient;
        moveAt = at;
        emit MoveAnnounced(newRecipient, at);
    }

    function cancelMove() external {
        if (msg.sender != LAUNCH) revert NotLaunch();
        address pending = pendingRecipient;
        if (pending == address(0)) revert NoMove();
        delete pendingRecipient;
        delete moveAt;
        emit MoveCancelled(pending);
    }

    /// @notice Hands the creator fee recipient role of the launch to the announced address. Credits the escrow
    /// already holds for this contract stay claimable through distribute.
    function executeMove() external {
        if (msg.sender != LAUNCH) revert NotLaunch();
        address pending = pendingRecipient;
        if (pending == address(0)) revert NoMove();
        // The wait is 30 days; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < moveAt) revert TooEarly(moveAt);
        delete pendingRecipient;
        delete moveAt;
        emit Moved(pending);
        FACTORY.transferCreatorFeeRecipient(TOKEN, pending);
    }

    function _pay(address payee, uint256 amount) private {
        if (amount == 0) return;
        // Called only with the pot or the launch wallet.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        if (!SafeTransferLib.trySafeTransferETH(payee, amount, GAS_STIPEND)) {
            owed[payee] += amount;
            // The transfer failed, so nothing ran that could reorder this log.
            // forge-lint: disable-next-line(reentrancy-events)
            emit Owed(payee, amount);
        }
    }

    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
