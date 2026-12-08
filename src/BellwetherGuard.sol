// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IBellwetherSignal {
    function signal() external view returns (uint8);
}

interface IPauseGuardWatcher {
    function pause(address vault) external;
}

/// @title BellwetherGuard
/// @notice Pauses Mortise vaults that opted in once the Bellwether signal reaches the level each chose. A vault opts
/// in from its root: it makes MortisePauseGuard its pauser, names this contract a watcher there, and calls setLevel.
/// Anyone can then call trigger. A pause stops every agent, lease and module of the vault; the root can still move
/// funds and is the only one that can lift the pause.
/// @dev No owner, no upgrade, no transfer. The only outside call is MortisePauseGuard.pause. Settings belong to the
/// calling vault. The signal never goes down, so each vault is paused at most once per signal level: after the root
/// lifts a pause, the vault is paused again only when the signal rises.
contract BellwetherGuard {
    /// @notice Pause at stage 2 by default; a vault may choose stage 1, never a later one.
    uint8 public constant PAUSE_AT_ALERT = 1;
    uint8 public constant PAUSE_AT_PAUSE = 2;

    IBellwetherSignal public immutable LADDER;
    IPauseGuardWatcher public immutable PAUSE_GUARD;

    /// @notice The signal level that pauses the vault; 0 means the vault has not opted in.
    mapping(address vault => uint8) public levelOf;
    /// @notice The signal level of the vault's last pause by this contract.
    mapping(address vault => uint8) public pausedAtSignal;

    event LevelSet(address indexed vault, uint8 level);
    event Triggered(address indexed vault, uint8 signal);

    error ZeroAddress();
    error BadLevel(uint8 level);
    error NotJoined(address vault);
    error NotTriggered(uint8 signal);

    constructor(IBellwetherSignal ladder, IPauseGuardWatcher pauseGuard) {
        if (address(ladder) == address(0) || address(pauseGuard) == address(0)) revert ZeroAddress();
        LADDER = ladder;
        PAUSE_GUARD = pauseGuard;
    }

    /// @notice Sets the signal level that pauses the calling vault: 1 or 2, or 0 to leave.
    function setLevel(uint8 level) external {
        if (level > PAUSE_AT_PAUSE) revert BadLevel(level);
        levelOf[msg.sender] = level;
        if (level == 0) delete pausedAtSignal[msg.sender];
        emit LevelSet(msg.sender, level);
    }

    /// @notice Pauses `vault` when the signal is at or above its level and higher than at its last pause.
    function trigger(address vault) external {
        uint8 level = levelOf[vault];
        if (level == 0) revert NotJoined(vault);
        uint8 s = LADDER.signal();
        if (s < level || s <= pausedAtSignal[vault]) revert NotTriggered(s);
        pausedAtSignal[vault] = s;
        emit Triggered(vault, s);
        PAUSE_GUARD.pause(vault);
    }

    /// @notice Whether trigger would pause `vault` now.
    function canTrigger(address vault) external view returns (bool) {
        uint8 level = levelOf[vault];
        if (level == 0) return false;
        uint8 s = LADDER.signal();
        return s >= level && s > pausedAtSignal[vault];
    }
}
