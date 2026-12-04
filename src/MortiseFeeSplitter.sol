// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {
    IPoolManagerV4,
    PoolKeyV4,
    SwapParamsV4,
    MAX_SQRT_PRICE_LIMIT,
    deltaAmounts
} from "./interfaces/IPoolManagerV4.sol";

interface IRouterValue {
    function valueOf(address token, uint256 amount) external view returns (uint256);
}

interface IWETH {
    function withdraw(uint256 amount) external;
}

interface IBurner {
    function burnBalance() external;
}

/// @title MortiseFeeSplitter
/// @notice Receives the deposit router's fees and splits them: 70% of its ETH to the buyback burner, 30% to the
/// research vault. Both are fixed at deploy. Other fee tokens can only be swapped to ETH inside this contract: at
/// no less than 97% of their Chainlink value when the router has a feed; when it has none, only in the token's
/// Pons pool and above the owner's minimum. MORTISE fees are never sold; they go to the burner.
contract MortiseFeeSplitter is ReentrancyGuardTransient {
    uint256 public constant BURN_BPS = 7_000;
    uint256 public constant MIN_VALUE_BPS = 9_700;
    address public constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;

    IPoolManagerV4 public immutable POOL_MANAGER;
    IRouterValue public immutable ROUTER;
    address public immutable BURNER;
    address public immutable RESEARCH;
    address public immutable MORTISE;
    /// @notice The Pons hook. Pons pools are created only by the Pons factory, one per token, so a token without
    /// a feed is sold where it actually trades and not in a pool the owner made.
    address public immutable PONS_HOOK;

    address public owner;
    address public pendingOwner;

    event Distributed(uint256 toBurner, uint256 toResearch);
    event Converted(address indexed token, uint256 amountIn, uint256 ethOut);
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error NotPoolManager();
    error ZeroAddress();
    error ZeroAmount();
    error BadPool();
    error MinOutRequired();
    error TooLittleOut(uint256 ethOut, uint256 minEthOut);
    error BelowValue(uint256 usdOut, uint256 usdIn);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address poolManager,
        address router,
        address burner,
        address research,
        address mortise,
        address ponsHook,
        address owner_
    ) {
        if (
            poolManager == address(0) || router == address(0) || burner == address(0) || research == address(0)
                || mortise == address(0) || ponsHook == address(0) || owner_ == address(0)
        ) revert ZeroAddress();
        POOL_MANAGER = IPoolManagerV4(poolManager);
        ROUTER = IRouterValue(router);
        BURNER = burner;
        RESEARCH = research;
        MORTISE = mortise;
        PONS_HOOK = ponsHook;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    receive() external payable {}

    /// @notice Sends 70% of the ETH held to the burner and the rest to the research vault. Anyone can call it.
    function distribute() external nonReentrant {
        uint256 balance = address(this).balance;
        if (balance == 0) return;
        uint256 toBurner = balance * BURN_BPS / 10_000;
        uint256 toResearch = balance - toBurner;
        // No external call comes before this event; the lint reads the balance check as one.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Distributed(toBurner, toResearch);
        // Both destinations are fixed at deploy.
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(BURNER, toBurner);
        // forge-lint: disable-next-line(arbitrary-send-eth)
        SafeTransferLib.safeTransferETH(RESEARCH, toResearch);
    }

    /// @notice Turns the WETH held into ETH. Anyone can call it.
    function unwrap() external nonReentrant {
        uint256 amount = SafeTransferLib.balanceOf(WETH, address(this));
        if (amount != 0) IWETH(WETH).withdraw(amount);
    }

    /// @notice Sends the MORTISE held to the burner and burns it there. Anyone can call it.
    function burnMortise() external nonReentrant {
        uint256 amount = SafeTransferLib.balanceOf(MORTISE, address(this));
        if (amount == 0) return;
        SafeTransferLib.safeTransfer(MORTISE, BURNER, amount);
        IBurner(BURNER).burnBalance();
    }

    /// @notice Swaps `amount` of a fee token to ETH in a Uniswap v4 pool paired with ETH; the ETH stays here. A token
    /// with a Chainlink feed in the deposit router must return at least 97% of its value. A token without one has
    /// no on-chain price: it can only be sold in its Pons pool, and the owner's `minEthOut`, quoted from that pool,
    /// must be set.
    function convert(address token, uint256 amount, PoolKeyV4 calldata key, uint256 minEthOut)
        external
        nonReentrant
        onlyOwner
    {
        if (amount == 0) revert ZeroAmount();
        if (
            token == address(0) || token == WETH || token == MORTISE || key.currency0 != address(0)
                || key.currency1 != token
        ) revert BadPool();
        uint256 usdIn = ROUTER.valueOf(token, amount);
        if (usdIn == 0) {
            if (minEthOut == 0) revert MinOutRequired();
            if (key.hooks != PONS_HOOK) revert BadPool();
        }
        uint256 before = address(this).balance;
        // ETH reaches this contract only from the PoolManager's take inside this call and nonReentrant blocks
        // any other entry, so the balance change is the swap's output. The callback returns nothing.
        // forge-lint: disable-next-line(reentrancy-balance, unused-return)
        POOL_MANAGER.unlock(abi.encode(token, amount, key));
        uint256 ethOut = address(this).balance - before;
        if (ethOut < minEthOut) revert TooLittleOut(ethOut, minEthOut);
        if (usdIn != 0) {
            uint256 usdOut = ROUTER.valueOf(address(0), ethOut);
            if (usdOut * 10_000 < usdIn * MIN_VALUE_BPS) revert BelowValue(usdOut, usdIn);
        }
        // The calls before are the swap inside nonReentrant and views of the router.
        // forge-lint: disable-next-line(reentrancy-events)
        emit Converted(token, amount, ethOut);
    }

    /// @dev Exact-input token-for-ETH swap: pays the token the pool asks for and takes the ETH it owes.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        (address token, uint256 amount, PoolKeyV4 memory key) = abi.decode(data, (address, uint256, PoolKeyV4));
        int256 delta = POOL_MANAGER.swap(
            key,
            SwapParamsV4({
                zeroForOne: false,
                amountSpecified: -SafeCastLib.toInt256(amount),
                sqrtPriceLimitX96: MAX_SQRT_PRICE_LIMIT
            }),
            ""
        );
        (int256 ethDelta, int256 tokenDelta) = deltaAmounts(delta);
        if (tokenDelta < 0) {
            POOL_MANAGER.sync(token);
            SafeTransferLib.safeTransfer(token, address(POOL_MANAGER), SafeCastLib.toUint256(-tokenDelta));
            // The amount paid is the transfer above.
            // forge-lint: disable-next-line(unused-return)
            POOL_MANAGER.settle();
        }
        if (ethDelta > 0) POOL_MANAGER.take(address(0), address(this), SafeCastLib.toUint256(ethDelta));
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
