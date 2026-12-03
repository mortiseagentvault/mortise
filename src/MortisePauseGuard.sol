// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ChainlinkPrice, Feed} from "./modules/ChainlinkPrice.sol";

interface IGatePause {
    function pause(address vault) external;
}

/// @title MortisePauseGuard
/// @notice A circuit breaker for Mortise vaults. The Gate has one pauser per vault; a vault that sets this
/// contract as its pauser can name several wallets that may pause it at any time, and price bounds on Chainlink
/// feeds that let anyone pause it once a fresh price leaves them. A pause freezes every agent and module of the
/// vault, stop-loss tasks included. This contract can only pause: unpausing stays with the vault's root.
/// @dev Settings are per vault and set by the vault itself, through its root; they are kept if the vault later
/// reinstalls the Gate. A trip's bounds are USD prices with 18 decimals; max 0 means no upper bound. A feed with
/// no usable answer (older than maxAge, broken, or a stock whose oracle is paused) never trips, so nobody can
/// freeze a vault because a feed went quiet; watchers cover that case. With MortiseTimelock installed, pause runs
/// at once but unpause and changes to this guard's settings wait for the timelock delay: send them together, or
/// a price still out of bounds trips the vault again.
contract MortisePauseGuard {
    using ChainlinkPrice for Feed;

    struct Trip {
        Feed feed;
        uint256 min;
        uint256 max;
    }

    uint256 public constant MAX_TRIPS = 8;

    address public immutable GATE;

    mapping(address vault => mapping(address wallet => bool)) public isWatcher;
    mapping(address vault => Trip[]) private _trips;

    event WatcherSet(address indexed vault, address indexed wallet, bool allowed);
    event TripsSet(address indexed vault, uint256 count);
    event PausedBy(address indexed vault, address indexed caller, uint256 tripIndex, uint256 price);

    error ZeroAddress();
    error NotWatcher(address caller);
    error TooManyTrips();
    error BadTrip(uint256 index);
    error NotTripped(uint256 price);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice Lets `wallet` pause the calling vault, or stops it.
    function setWatcher(address wallet, bool allowed) external {
        if (wallet == address(0)) revert ZeroAddress();
        isWatcher[msg.sender][wallet] = allowed;
        emit WatcherSet(msg.sender, wallet, allowed);
    }

    /// @notice Replaces the calling vault's price bounds.
    function setTrips(Trip[] calldata trips) external {
        if (trips.length > MAX_TRIPS) revert TooManyTrips();
        delete _trips[msg.sender];
        for (uint256 i; i < trips.length; ++i) {
            Trip calldata t = trips[i];
            if (t.feed.feed == address(0) || t.feed.maxAge == 0 || (t.max != 0 && t.max <= t.min)) revert BadTrip(i);
            _trips[msg.sender].push(t);
        }
        emit TripsSet(msg.sender, trips.length);
    }

    /// @notice Pauses `vault`, for a wallet the vault named.
    function pause(address vault) external {
        if (!isWatcher[vault][msg.sender]) revert NotWatcher(msg.sender);
        emit PausedBy(vault, msg.sender, type(uint256).max, 0);
        IGatePause(GATE).pause(vault);
    }

    /// @notice Pauses `vault` for anyone, once trip `index`'s feed gives a usable price outside its bounds.
    function trip(address vault, uint256 index) external {
        Trip memory t = _trips[vault][index];
        uint256 price = t.feed.read();
        if (price == 0 || (price >= t.min && (t.max == 0 || price <= t.max))) revert NotTripped(price);
        emit PausedBy(vault, msg.sender, index, price);
        IGatePause(GATE).pause(vault);
    }

    function tripsOf(address vault) external view returns (Trip[] memory) {
        return _trips[vault];
    }
}
