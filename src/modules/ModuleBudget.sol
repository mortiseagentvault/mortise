// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @notice A spending cap as MortiseGate.cap returns it.
struct GateCap {
    uint128 limit;
    uint128 used;
    uint64 period;
    uint64 windowStart;
}

interface IGateCaps {
    function cap(address vault, address actor, address token) external view returns (GateCap memory);
}

/// @notice What a module plans to spend during one trigger, per token.
struct Budget {
    address gate;
    address vault;
    address[] tokens;
    uint256[] spent;
    uint256 n;
}

/// @title ModuleBudget
/// @notice Keeps a module's proposal inside what the Gate will let it spend, so one oversized amount does not
/// revert the whole trigger: each amount is limited by the vault's balance and by the module's cap left in the
/// Gate, less what earlier actions of the same trigger plan to spend of that token.
library ModuleBudget {
    function create(address gate, address vault, uint256 size) internal pure returns (Budget memory b) {
        b.gate = gate;
        b.vault = vault;
        b.tokens = new address[](size);
        b.spent = new uint256[](size);
    }

    /// @notice The balance of `token` and the cap left for the calling module, both less what the trigger
    /// already plans to spend plus `pending`. A token with no cap set has nothing left to spend.
    function available(Budget memory b, address token, uint256 pending)
        internal
        view
        returns (uint256 balance, uint256 capLeft)
    {
        uint256 used = spentOf(b, token) + pending;
        balance = token == address(0) ? b.vault.balance : SafeTransferLib.balanceOf(token, b.vault);
        balance = balance > used ? balance - used : 0;
        GateCap memory c = IGateCaps(b.gate).cap(b.vault, address(this), token);
        if (c.period == 0) return (balance, 0);
        // Caps are time windows of hours or days, as in the Gate.
        // forge-lint: disable-next-line(block-timestamp)
        bool fresh = block.timestamp >= uint256(c.windowStart) + c.period;
        uint256 left = fresh ? c.limit : (c.used < c.limit ? c.limit - c.used : 0);
        capLeft = left > used ? left - used : 0;
    }

    function spentOf(Budget memory b, address token) internal pure returns (uint256) {
        for (uint256 i; i < b.n; ++i) {
            if (b.tokens[i] == token) return b.spent[i];
        }
        return 0;
    }

    function use(Budget memory b, address token, uint256 amount) internal pure {
        for (uint256 i; i < b.n; ++i) {
            if (b.tokens[i] == token) {
                b.spent[i] += amount;
                return;
            }
        }
        b.tokens[b.n] = token;
        b.spent[b.n] = amount;
        ++b.n;
    }
}
