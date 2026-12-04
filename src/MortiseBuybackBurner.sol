// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {
    IPoolManagerV4,
    PoolKeyV4,
    SwapParamsV4,
    MIN_SQRT_PRICE_LIMIT,
    deltaAmounts
} from "./interfaces/IPoolManagerV4.sol";

interface IBurnable {
    function burn(uint256 amount) external;
}

/// @title MortiseBuybackBurner
/// @notice Buys MORTISE with the ETH it holds, in the one pool fixed at deploy, and burns every MORTISE it gets.
/// It has no way to send ETH or tokens anywhere else.
contract MortiseBuybackBurner is ReentrancyGuardTransient {
    IPoolManagerV4 public immutable POOL_MANAGER;
    address public immutable MORTISE;
    address public immutable HOOKS;
    uint24 public immutable FEE;
    int24 public immutable TICK_SPACING;

    address public owner;
    address public pendingOwner;

    event Burned(uint256 ethIn, uint256 bought, uint256 burned);
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPoolManager();
    error ZeroAddress();
    error ZeroAmount();
    error TooLittleOut(uint256 bought, uint256 minOut);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev The pool pairs native ETH (currency0) with MORTISE (currency1).
    constructor(address poolManager, address mortise, address hooks, uint24 fee, int24 tickSpacing, address owner_) {
        if (poolManager == address(0) || mortise == address(0) || hooks == address(0) || owner_ == address(0)) {
            revert ZeroAddress();
        }
        POOL_MANAGER = IPoolManagerV4(poolManager);
        MORTISE = mortise;
        HOOKS = hooks;
        FEE = fee;
        TICK_SPACING = tickSpacing;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    receive() external payable {}

    /// @notice The pool every buyback uses.
    function poolKey() public view returns (PoolKeyV4 memory) {
        return PoolKeyV4({currency0: address(0), currency1: MORTISE, fee: FEE, tickSpacing: TICK_SPACING, hooks: HOOKS});
    }

    /// @notice Buys MORTISE with `ethIn` and burns all MORTISE held. Reverts if fewer than `minOut` are bought.
    function buyAndBurn(uint256 ethIn, uint256 minOut) external nonReentrant onlyOwner {
        if (ethIn == 0) revert ZeroAmount();
        uint256 before = SafeTransferLib.balanceOf(MORTISE, address(this));
        // The callback returns nothing.
        // forge-lint: disable-next-line(unused-return)
        POOL_MANAGER.unlock(abi.encode(ethIn));
        uint256 held = SafeTransferLib.balanceOf(MORTISE, address(this));
        uint256 bought = held - before;
        if (bought < minOut) revert TooLittleOut(bought, minOut);
        // The swap before runs inside nonReentrant; MORTISE has no transfer hooks.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Burned(ethIn, bought, held);
        IBurnable(MORTISE).burn(held);
    }

    /// @notice Burns MORTISE sent here directly. Anyone can call it.
    function burnBalance() external nonReentrant {
        uint256 held = SafeTransferLib.balanceOf(MORTISE, address(this));
        if (held == 0) return;
        // The call before is a balance read.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Burned(0, 0, held);
        IBurnable(MORTISE).burn(held);
    }

    /// @dev Exact-input ETH-for-MORTISE swap with no price limit; the caller's minOut is the price check.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        uint256 ethIn = abi.decode(data, (uint256));
        int256 delta = POOL_MANAGER.swap(
            poolKey(),
            SwapParamsV4({
                zeroForOne: true, amountSpecified: -SafeCastLib.toInt256(ethIn), sqrtPriceLimitX96: MIN_SQRT_PRICE_LIMIT
            }),
            ""
        );
        (int256 ethDelta, int256 mortiseDelta) = deltaAmounts(delta);
        // The amount paid is the value sent.
        // forge-lint: disable-next-line(unused-return)
        if (ethDelta < 0) POOL_MANAGER.settle{value: SafeCastLib.toUint256(-ethDelta)}();
        if (mortiseDelta > 0) POOL_MANAGER.take(MORTISE, address(this), SafeCastLib.toUint256(mortiseDelta));
        return "";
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

    /// @dev Transient storage on every chain, like the rest of Mortise.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
