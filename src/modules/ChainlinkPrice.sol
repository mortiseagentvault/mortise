// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IChainlinkFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);

    function decimals() external view returns (uint8);
}

interface IStockOracle {
    function oraclePaused() external view returns (bool);
}

/// @notice A Chainlink USD feed with the oldest answer it accepts. `stockToken` is the Robinhood stock token
/// whose own oracle can be paused (address(0) for any other asset); a paused stock has no usable price.
struct Feed {
    address feed;
    uint32 maxAge;
    address stockToken;
}

/// @title ChainlinkPrice
/// @notice Reads a USD price with 18 decimals under the rules of the deposit router: a positive answer, no older
/// than maxAge, and not while the stock token's oracle is paused. 0 means there is no usable price, which includes
/// a feed or stock token that reverts or answers malformed data, so a broken oracle makes a module wait instead of
/// reverting the trigger. Robinhood Chain has no Chainlink sequencer uptime feed, so maxAge is the only guard
/// against answers left over from a sequencer outage.
library ChainlinkPrice {
    function read(Feed memory f) internal view returns (uint256 price) {
        bool ok;
        bytes memory ret;
        if (f.stockToken != address(0)) {
            (ok, ret) = _call(f.stockToken, abi.encodeCall(IStockOracle.oraclePaused, ()), 1);
            if (!ok || _at(ret, 0) != 0) return 0;
        }
        (ok, ret) = _call(f.feed, abi.encodeCall(IChainlinkFeed.decimals, ()), 1);
        if (!ok || _at(ret, 0) > 18) return 0;
        uint256 scale = 10 ** (18 - _at(ret, 0));
        (ok, ret) = _call(f.feed, abi.encodeCall(IChainlinkFeed.latestRoundData, ()), 5);
        if (!ok) return 0;
        uint256 answer = _at(ret, 1);
        uint256 updatedAt = _at(ret, 3);
        // A negative int256 answer reads as a word with the top bit set.
        if (answer == 0 || answer >> 255 != 0 || answer > type(uint256).max / scale) return 0;
        // Ages are minutes to days; seconds of drift do not matter. As in the router, an answer a few seconds ahead
        // of the block time counts as fresh.
        // forge-lint: disable-next-line(block-timestamp)
        if (updatedAt < block.timestamp && block.timestamp - updatedAt > f.maxAge) return 0;
        price = answer * scale;
    }

    /// @dev Calls `target` without reverting; ok is false when the call fails or returns fewer than `words` words.
    function _call(address target, bytes memory data, uint256 words) private view returns (bool ok, bytes memory ret) {
        (ok, ret) = target.staticcall(data);
        if (ret.length < 32 * words) ok = false;
    }

    function _at(bytes memory ret, uint256 index) private pure returns (uint256 word) {
        uint256 offset = 32 * (index + 1);
        assembly ("memory-safe") {
            word := mload(add(ret, offset))
        }
    }
}
