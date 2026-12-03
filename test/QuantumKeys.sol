// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";

/// @notice HSS test signer over test/fixtures/quantum-keys.json, written by tools/lms/make_quantum_keys.py. The
/// top level of each signature comes from the fixture, the bottom level is signed here. Its output is checked byte
/// for byte against tools/lms/lms.py in MortiseQuantumLockTest.
abstract contract QuantumKeys is Test {
    string internal quantumJson;

    function _loadQuantumKeys() internal {
        quantumJson = vm.readFile("test/fixtures/quantum-keys.json");
    }

    function _keyPath(string memory name) internal view returns (string memory) {
        for (uint256 k; k < 8; ++k) {
            string memory path = string.concat(".keys[", vm.toString(k), "]");
            if (
                keccak256(bytes(vm.parseJsonString(quantumJson, string.concat(path, ".name"))))
                    == keccak256(bytes(name))
            ) {
                return path;
            }
        }
        revert("no such test key");
    }

    function _quantumKey(string memory name) internal view returns (bytes16 id, bytes32 root) {
        string memory path = _keyPath(name);
        id = bytes16(vm.parseJsonBytes(quantumJson, string.concat(path, ".id")));
        root = vm.parseJsonBytes32(quantumJson, string.concat(path, ".root"));
    }

    /// @notice Install data for MortiseQuantumLock: one ECDSA key and the named HSS key.
    function _lockRoot(address signer, string memory name) internal view returns (bytes memory) {
        MortiseQuantumLock.Member[] memory members = new MortiseQuantumLock.Member[](1);
        members[0] = MortiseQuantumLock.Member(MortiseQuantumLock.KeyType.Ecdsa, signer, bytes32(0), bytes32(0));
        (bytes16 id, bytes32 root) = _quantumKey(name);
        return abi.encode(members, uint256(1), id, root);
    }

    /// @notice The HSS signature of key `name` at leaf index q0 * 1024 + q1 on `message`.
    function _hssSign(string memory name, uint256 q0, uint256 q1, bytes memory message)
        internal
        view
        returns (bytes memory)
    {
        string memory key = _keyPath(name);
        for (uint256 j; j < 4; ++j) {
            string memory b = string.concat(key, ".bottoms[", vm.toString(j), "]");
            if (vm.parseJsonUint(quantumJson, string.concat(b, ".q0")) != q0) continue;
            bytes memory top = vm.parseJsonBytes(quantumJson, string.concat(b, ".top"));
            bytes16 id = bytes16(vm.parseJsonBytes(quantumJson, string.concat(b, ".id")));
            bytes32 seed = vm.parseJsonBytes32(quantumJson, string.concat(b, ".seed"));
            bytes32[] memory leaves = vm.parseJsonBytes32Array(quantumJson, string.concat(b, ".leaves"));
            return bytes.concat(top, _lmsSign(id, seed, leaves, q1, message));
        }
        revert("no such bottom tree");
    }

    /// @dev LMS_SHA256_M32_H10 / LMOTS_SHA256_N32_W4 signature (RFC 8554 algorithms 3 and 5).
    function _lmsSign(bytes16 id, bytes32 seed, bytes32[] memory leaves, uint256 q, bytes memory message)
        internal
        pure
        returns (bytes memory)
    {
        return bytes.concat(_otsSign(id, seed, q, message), abi.encodePacked(uint32(6)), _authPath(id, leaves, q));
    }

    /// @dev u32str(q) || LM-OTS signature, with C = H(SEED || u32str(q) || message).
    function _otsSign(bytes16 id, bytes32 seed, uint256 q, bytes memory message)
        internal
        pure
        returns (bytes memory sig)
    {
        bytes32 c = sha256(abi.encodePacked(seed, uint32(q), message));
        uint256[] memory a = _digits(uint256(sha256(abi.encodePacked(id, uint32(q), bytes2(0x8181), c, message))));
        sig = abi.encodePacked(uint32(q), uint32(3), c);
        for (uint256 i; i < 67; ++i) {
            sig = bytes.concat(sig, _chain(id, seed, q, i, a[i]));
        }
    }

    function _digits(uint256 digest) internal pure returns (uint256[] memory a) {
        a = new uint256[](67);
        uint256 sum;
        for (uint256 i; i < 64; ++i) {
            a[i] = (digest >> (252 - 4 * i)) & 15;
            sum += 15 - a[i];
        }
        uint256 checksum = (sum << 4) & 0xffff;
        for (uint256 i; i < 3; ++i) {
            a[64 + i] = (checksum >> (12 - 4 * i)) & 15;
        }
    }

    function _chain(bytes16 id, bytes32 seed, uint256 q, uint256 i, uint256 steps) internal pure returns (bytes32 x) {
        x = sha256(abi.encodePacked(id, uint32(q), uint16(i), uint8(0xff), seed));
        for (uint256 j; j < steps; ++j) {
            x = sha256(abi.encodePacked(id, uint32(q), uint16(i), uint8(j), x));
        }
    }

    function _authPath(bytes16 id, bytes32[] memory leaves, uint256 q) internal pure returns (bytes memory path) {
        bytes32[] memory nodes = new bytes32[](2048);
        for (uint256 i; i < 1024; ++i) {
            nodes[1024 + i] = leaves[i];
        }
        for (uint256 r = 1023; r > 0; --r) {
            nodes[r] = sha256(abi.encodePacked(id, uint32(r), bytes2(0x8383), nodes[2 * r], nodes[2 * r + 1]));
        }
        for (uint256 r = 1024 + q; r > 1; r >>= 1) {
            path = bytes.concat(path, nodes[r ^ 1]);
        }
    }
}
