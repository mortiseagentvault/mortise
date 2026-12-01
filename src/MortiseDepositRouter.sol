// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";

interface IGateInstalled {
    function installed(address vault) external view returns (bool);
}

/// @notice Same ABI as Chainlink's AggregatorV3Interface.latestRoundData.
interface IChainlinkFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Robinhood stock tokens report a paused oracle during corporate actions.
interface IStockToken {
    function oraclePaused() external view returns (bool);
}

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// @title MortiseDepositRouter
/// @notice The front door for deposits into Mortise vaults. It takes a fee in the deposited token and, while a
/// cap is set, limits how much value each vault receives through it. It never holds funds: the deposit goes
/// from the sender straight to the vault and the fee straight to the fee recipient.
/// @dev The cap counts tokens with a Chainlink feed, valued in USD with 18 decimals; their price cannot be set
/// by a depositor, so no one can fill another vault's cap with a token priced in a pool they made. Any other
/// token is accepted, pays the fee and is not counted. A token whose feed has no usable price right now (too
/// old, or a stock token whose oracle is paused) waits until it has one. Direct transfers to a vault skip the
/// router, its fee and its cap.
contract MortiseDepositRouter is ReentrancyGuardTransient {
    using FixedPointMathLib for uint256;

    /// @notice A token's Chainlink feed. maxAge is the oldest answer the router accepts: a day for feeds that
    /// update around the clock, longer for stock feeds that stop over weekends and market holidays.
    struct Feed {
        address feed;
        uint32 maxAge;
        bool stock;
    }

    uint256 public constant MAX_FEE_BPS = 50;
    uint256 public constant FEE_RAISE_DELAY = 7 days;
    /// @notice How long a raise stays applicable once ready; after that it lapses and must be scheduled again.
    uint256 public constant FEE_APPLY_WINDOW = 7 days;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    address public immutable GATE;

    address public owner;
    address public pendingOwner;
    address public feeRecipient;
    uint256 public feeBps;
    uint256 public pendingFeeBps;
    uint256 public pendingFeeAt;
    /// @notice Most USD (18 decimals) a vault may receive through the router; 0 means no cap.
    uint256 public capUsd;
    mapping(address vault => uint256) public depositedUsd;
    mapping(address token => Feed) private _feeds;

    /// @param usd The value counted toward the vault's cap; 0 for a token without a feed or while no cap is set.
    event Deposited(
        address indexed vault, address indexed token, address indexed sender, uint256 amount, uint256 fee, uint256 usd
    );
    event FeeSet(uint256 feeBps);
    event FeeRaiseScheduled(uint256 feeBps, uint256 at);
    event FeeRecipientSet(address feeRecipient);
    event CapSet(uint256 capUsd);
    event FeedSet(address indexed token, address indexed feed, uint32 maxAge, bool stock);
    event FeedRemoved(address indexed token);
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotVault(address vault);
    error ZeroAmount();
    error ZeroAddress();
    error FeeTooHigh();
    error FeeNotReady();
    error FeeRaiseLapsed();
    error CapExceeded(uint256 deposited, uint256 cap);
    error NoPrice(address token);
    error BadFeedList();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param feedTokens Tokens with a Chainlink feed; address(0) is ETH. No feed is added later; the owner can
    /// only remove one.
    constructor(
        address gate,
        address owner_,
        address feeRecipient_,
        uint256 feeBps_,
        uint256 capUsd_,
        address[] memory feedTokens,
        Feed[] memory feeds
    ) {
        if (gate == address(0) || owner_ == address(0) || feeRecipient_ == address(0)) {
            revert ZeroAddress();
        }
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        if (feedTokens.length != feeds.length) revert BadFeedList();
        GATE = gate;
        owner = owner_;
        feeRecipient = feeRecipient_;
        feeBps = feeBps_;
        capUsd = capUsd_;
        for (uint256 i; i < feeds.length; ++i) {
            // WETH is looked up as ETH, and the price maths assumes a feed with at most 18 decimals.
            if (
                feeds[i].feed == address(0) || feeds[i].maxAge == 0 || feedTokens[i] == WETH
                    || IDecimals(feeds[i].feed).decimals() > 18
            ) revert BadFeedList();
            _feeds[feedTokens[i]] = feeds[i];
            emit FeedSet(feedTokens[i], feeds[i].feed, feeds[i].maxAge, feeds[i].stock);
        }
        emit OwnershipTransferred(address(0), owner_);
        emit FeeSet(feeBps_);
        emit FeeRecipientSet(feeRecipient_);
        emit CapSet(capUsd_);
    }

    /*//////////////////////////////////////////////////////////////
                                DEPOSITS
    //////////////////////////////////////////////////////////////*/

    /// @notice Deposits ETH into `vault`, less the fee.
    function depositETH(address vault) external payable nonReentrant {
        uint256 fee = _take(vault, address(0), msg.value);
        // The vault is checked to be a Mortise vault, and the fee recipient is set by the owner.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(vault, msg.value - fee);
        // forge-lint: disable-next-line(arbitrary-send-eth)
        if (fee != 0) SafeTransferLib.safeTransferETH(feeRecipient, fee);
    }

    /// @notice Deposits `amount` of `token` from the sender into `vault`, less the fee. The sender approves
    /// the router for `amount` first.
    function deposit(address vault, address token, uint256 amount) external nonReentrant {
        if (token == address(0)) revert ZeroAddress();
        uint256 fee = _take(vault, token, amount);
        SafeTransferLib.safeTransferFrom(token, msg.sender, vault, amount - fee);
        if (fee != 0) SafeTransferLib.safeTransferFrom(token, msg.sender, feeRecipient, fee);
    }

    /// @dev Checks the vault and the cap, records the value and returns the fee. The vault check reads the
    /// Gate's install flag: it stops deposits to plain addresses, not to a contract that installed itself.
    function _take(address vault, address token, uint256 amount) private returns (uint256 fee) {
        if (amount == 0) revert ZeroAmount();
        if (!IGateInstalled(GATE).installed(vault)) revert NotVault(vault);
        fee = amount * feeBps / 10_000;
        // With no cap there is nothing to count, so a feed without a price never stops a deposit.
        uint256 usd = capUsd == 0 ? 0 : valueOf(token, amount - fee);
        if (usd != 0) {
            uint256 total = depositedUsd[vault] + usd;
            if (capUsd != 0 && total > capUsd) revert CapExceeded(total, capUsd);
            depositedUsd[vault] = total;
        }
        // The calls before are views of the Gate and the feeds; nonReentrant guards the deposit.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Deposited(vault, token, msg.sender, amount, fee, usd);
    }

    /*//////////////////////////////////////////////////////////////
                                 VALUES
    //////////////////////////////////////////////////////////////*/

    /// @notice USD value (18 decimals) of `amount` of `token` by its feed; 0 for a token without a feed.
    /// Reverts with NoPrice when the token has a feed but no usable price right now.
    function valueOf(address token, uint256 amount) public view returns (uint256) {
        Feed memory f = _feeds[token == WETH ? address(0) : token];
        if (f.feed == address(0)) return 0;
        if (f.stock && IStockToken(token).oraclePaused()) revert NoPrice(token);
        // Only the answer and its time are needed.
        // forge-lint: disable-next-line(unused-return)
        (, int256 answer,, uint256 updatedAt,) = IChainlinkFeed(f.feed).latestRoundData();
        // Ages are hours or days; seconds of drift do not matter. updatedAt can be a few seconds ahead of the
        // block time on this chain, which counts as fresh.
        // forge-lint: disable-next-line(block-timestamp)
        if (answer <= 0 || updatedAt + f.maxAge < block.timestamp) revert NoPrice(token);
        // A positive int256 always fits in uint256.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 price = uint256(answer) * 10 ** (18 - uint256(IDecimals(f.feed).decimals()));
        uint256 decimals = token == address(0) ? 18 : IDecimals(token).decimals();
        return amount.fullMulDiv(price, 10 ** decimals);
    }

    /// @notice The feed of `token`, if it has one.
    function feedOf(address token) external view returns (Feed memory) {
        return _feeds[token == WETH ? address(0) : token];
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    /// @notice Lowers the fee at once; a higher fee (never above MAX_FEE_BPS) is scheduled and applies through
    /// applyFee after FEE_RAISE_DELAY, within FEE_APPLY_WINDOW. A new setFee replaces a waiting raise.
    function setFee(uint256 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        if (newFeeBps <= feeBps) {
            feeBps = newFeeBps;
            pendingFeeAt = 0;
            emit FeeSet(newFeeBps);
        } else {
            pendingFeeBps = newFeeBps;
            pendingFeeAt = block.timestamp + FEE_RAISE_DELAY;
            emit FeeRaiseScheduled(newFeeBps, pendingFeeAt);
        }
    }

    /// @notice Applies a scheduled raise once its delay has passed and before it lapses. Anyone may call it.
    function applyFee() external {
        // A raise waits days; seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (pendingFeeAt == 0 || block.timestamp < pendingFeeAt) revert FeeNotReady();
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > pendingFeeAt + FEE_APPLY_WINDOW) revert FeeRaiseLapsed();
        feeBps = pendingFeeBps;
        pendingFeeAt = 0;
        emit FeeSet(feeBps);
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        feeRecipient = newRecipient;
        emit FeeRecipientSet(newRecipient);
    }

    /// @notice Drops the feed of `token` (address(0) for ETH and WETH) for good, for a feed that stopped working:
    /// the token is then accepted without being counted. No feed can be added after deployment.
    function removeFeed(address token) external onlyOwner {
        if (_feeds[token].feed == address(0)) revert BadFeedList();
        delete _feeds[token];
        emit FeedRemoved(token);
    }

    /// @notice Sets the per-vault cap in USD (18 decimals); 0 removes it. A vault's count never goes down: the
    /// cap bounds what it receives through the router over its life.
    function setCap(uint256 newCapUsd) external onlyOwner {
        capUsd = newCapUsd;
        emit CapSet(newCapUsd);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        address previous = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(previous, msg.sender);
    }

    /// @dev Robinhood Chain supports TSTORE (checked 29 Nov 2026), so the guard uses transient storage.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
