// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title RecentRoot
/// @notice The chain's own state root of a past block, from the block's header. The header is authentic when its hash
/// is the one the chain's history contract (EIP-2935) keeps for its number.
/// @dev Offsets are of a header's RLP: a list longer than 255 bytes, whose first seven fields have fixed sizes. Only a
/// header of the chain has a hash the history contract knows, so nothing read from a false one is ever used.
library RecentRoot {
    address internal constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    // Three bytes of the list's prefix, then parentHash, sha3Uncles (33 each) and miner (21), then stateRoot's prefix.
    uint256 private constant STATE_ROOT_AT = 91;
    // stateRoot (32 left), transactionsRoot, receiptsRoot (33 each) and logsBloom (259).
    uint256 private constant DIFFICULTY_AT = 448;

    /// @return ok Whether the header is of a block the history contract still knows.
    /// @return root The block's state root.
    /// @return timestamp The block's timestamp.
    function read(bytes calldata header) internal view returns (bool ok, bytes32 root, uint256 timestamp) {
        // The fields past the bloom up to the timestamp take at least a byte each.
        if (header.length < DIFFICULTY_AT + 5) return (ok, root, timestamp);
        uint256 at = DIFFICULTY_AT;
        uint256 number;
        (, at) = _integer(header, at);
        (number, at) = _integer(header, at);
        (, at) = _integer(header, at); // gasLimit
        (, at) = _integer(header, at); // gasUsed
        (timestamp, at) = _integer(header, at);
        if (at > header.length) return (ok, root, timestamp);

        (bool known, bytes memory hash) = HISTORY.staticcall(abi.encode(number));
        ok = known && hash.length == 32 && abi.decode(hash, (bytes32)) == keccak256(header);
        root = bytes32(header[STATE_ROOT_AT:STATE_ROOT_AT + 32]);
    }

    /// @dev The RLP integer at `at`, of eight bytes at most, and where the next item starts. Past the header's end it
    /// returns a place past it too.
    function _integer(bytes calldata header, uint256 at) private pure returns (uint256 value, uint256 next) {
        if (at >= header.length) return (0, header.length + 1);
        uint256 prefix = uint8(header[at]);
        if (prefix < 0x80) return (prefix, at + 1);
        uint256 length = prefix - 0x80;
        next = at + 1 + length;
        if (length > 8 || next > header.length) return (0, header.length + 1);
        for (uint256 i = at + 1; i < next; ++i) {
            value = value << 8 | uint8(header[i]);
        }
    }
}
