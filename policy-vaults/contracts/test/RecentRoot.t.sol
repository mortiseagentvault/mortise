// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RecentRoot} from "../src/RecentRoot.sol";
import {PolicyVaultBase} from "./PolicyVaultBase.sol";

contract RecentRootTest is PolicyVaultBase {
    function read(bytes calldata header) external view returns (bool ok, bytes32 root, uint256 timestamp) {
        return RecentRoot.read(header);
    }

    function test_live_headers_are_read() public view {
        for (uint256 i; i < headers.length; ++i) {
            (bool ok, bytes32 root, uint256 timestamp) = this.read(headers[i].rlp);
            assertTrue(ok);
            assertEq(root, headers[i].stateRoot);
            assertEq(timestamp, headers[i].timestamp);
        }
    }

    function test_a_header_with_any_byte_changed_is_no_block_s() public view {
        bytes memory header = headers[0].rlp;
        for (uint256 i; i < header.length; ++i) {
            bytes1 was = header[i];
            header[i] = was ^ bytes1(uint8(1 << (i % 8)));
            (bool ok,,) = this.read(header);
            assertFalse(ok);
            header[i] = was;
        }
    }

    function test_a_header_cut_or_grown_is_no_block_s() public view {
        bytes memory header = headers[0].rlp;
        for (uint256 length; length < header.length; ++length) {
            (bool cut,,) = this.read(_first(header, length));
            assertFalse(cut);
        }
        (bool grown,,) = this.read(abi.encodePacked(header, uint8(0)));
        assertFalse(grown);
    }

    function test_a_block_the_history_forgot_or_never_saw_is_refused() public {
        // Its place is taken by the block 393,168 later.
        vm.roll(headers[0].number + 393168 + 1);
        (bool ok,,) = this.read(headers[0].rlp);
        assertFalse(ok);
        // The block itself, before any other followed.
        vm.roll(headers[0].number);
        (ok,,) = this.read(headers[0].rlp);
        assertFalse(ok);
        vm.roll(headers[0].number + 1);
        (ok,,) = this.read(headers[0].rlp);
        assertTrue(ok);
    }

    function testFuzz_no_bytes_are_a_header_or_revert(bytes calldata header) public view {
        (bool ok,,) = this.read(header);
        assertFalse(ok);
    }

    /// @dev Bytes long enough to be read, whose integers' lengths are any.
    function testFuzz_no_long_bytes_are_a_header_or_revert(bytes32 seed, uint8 more) public view {
        bytes memory header = new bytes(448 + uint256(more));
        for (uint256 i; i < header.length; i += 32) {
            bytes32 word = keccak256(abi.encode(seed, i));
            for (uint256 j; j < 32 && i + j < header.length; ++j) {
                header[i + j] = word[j];
            }
        }
        (bool ok,,) = this.read(header);
        assertFalse(ok);
    }

    function _first(bytes memory data, uint256 length) private pure returns (bytes memory out) {
        out = new bytes(length);
        for (uint256 i; i < length; ++i) {
            out[i] = data[i];
        }
    }
}
