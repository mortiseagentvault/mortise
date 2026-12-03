// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {LmsVerifier} from "../src/LmsVerifier.sol";

contract LmsHarness {
    function hss(bytes calldata pub, bytes calldata message, bytes calldata sig)
        external
        view
        returns (bool ok, uint256 index)
    {
        require(pub.length == 60, "public key length");
        LmsVerifier.Key memory key = LmsVerifier.Key(
            uint32(bytes4(pub[4:8])), uint32(bytes4(pub[8:12])), bytes16(pub[12:28]), bytes32(pub[28:60])
        );
        return LmsVerifier.verifyHss(uint32(bytes4(pub[0:4])), key, message, sig);
    }
}

/// @notice The verifier against the RFC 8554 Appendix F test cases (taken from Cisco's hash-sigs, the RFC
/// authors' code, and matched against RustCrypto's KAT), and against HSS vectors at candidate Mortise parameters
/// from tools/lms/lms.py, which reproduces RFC 8554 test case 2 byte for byte from its seeds.
contract MortiseLmsTest is Test {
    struct Vector {
        string name;
        bytes pub;
        bytes message;
        bytes sig;
        uint256[] q;
    }

    LmsHarness internal harness;
    string internal json;
    uint256 internal constant COUNT = 6;

    function setUp() public {
        harness = new LmsHarness();
        json = vm.readFile("test/fixtures/lms.json");
    }

    function _vector(uint256 i) internal view returns (Vector memory v) {
        string memory k = string.concat(".[", vm.toString(i), "]");
        v.name = vm.parseJsonString(json, string.concat(k, ".name"));
        v.pub = vm.parseJsonBytes(json, string.concat(k, ".public_key"));
        v.message = vm.parseJsonBytes(json, string.concat(k, ".message"));
        v.sig = vm.parseJsonBytes(json, string.concat(k, ".signature"));
        v.q = vm.parseJsonUintArray(json, string.concat(k, ".q"));
    }

    function test_rfc8554TestCasesVerify() public view {
        for (uint256 i; i < 2; ++i) {
            Vector memory v = _vector(i);
            (bool ok,) = harness.hss(v.pub, v.message, v.sig);
            assertTrue(ok, v.name);
        }
    }

    function test_candidateParametersVerifyAndReportGas() public view {
        for (uint256 i; i < COUNT; ++i) {
            Vector memory v = _vector(i);
            uint256 before = gasleft();
            (bool ok, uint256 index) = harness.hss(v.pub, v.message, v.sig);
            uint256 used = before - gasleft();
            assertTrue(ok, v.name);
            console.log(v.name, v.sig.length, used);
            if (v.q.length != 0) {
                uint256 expected;
                uint256 levels = v.q.length;
                for (uint256 l; l < levels; ++l) {
                    uint256 h = LmsVerifier.lmsHeight(uint32(bytes4(_lmsTypeAt(v, l))));
                    expected = (expected << h) | v.q[l];
                }
                assertEq(index, expected, string.concat(v.name, " index"));
            }
        }
    }

    function test_rejectsWrongMessageKeyAndShape() public view {
        for (uint256 i; i < COUNT; ++i) {
            Vector memory v = _vector(i);
            _assertRejected(v.pub, bytes.concat(v.message, hex"00"), v.sig, "message");

            bytes memory pub = bytes.concat(v.pub);
            pub[59] ^= 0x01;
            _assertRejected(pub, v.message, v.sig, "root");
            pub = bytes.concat(v.pub);
            pub[20] ^= 0x01;
            _assertRejected(pub, v.message, v.sig, "identifier");
            pub = bytes.concat(v.pub);
            pub[3] = bytes1(uint8(pub[3]) + 1);
            _assertRejected(pub, v.message, v.sig, "levels");

            _assertRejected(v.pub, v.message, bytes.concat(v.sig, hex"00"), "trailing byte");
            _assertRejected(v.pub, v.message, _cut(v.sig, v.sig.length - 1), "truncated");
            _assertRejected(v.pub, v.message, _cut(v.sig, 3), "too short");
            _assertRejected(v.pub, v.message, "", "empty");
        }
    }

    function test_rejectsEveryFlippedByteSample() public view {
        Vector memory v = _vector(2);
        for (uint256 at; at < v.sig.length; at += 5) {
            bytes memory sig = bytes.concat(v.sig);
            sig[at] ^= 0x80;
            (bool ok,) = harness.hss(v.pub, v.message, sig);
            assertFalse(ok, vm.toString(at));
        }
    }

    function test_rejectsLeafIndexOutOfRange() public view {
        Vector memory v = _vector(4);
        bytes memory sig = bytes.concat(v.sig);
        // Single level H10: q = 1024 is one past the last leaf.
        sig[4] = 0x00;
        sig[5] = 0x00;
        sig[6] = 0x04;
        sig[7] = 0x00;
        _assertRejected(v.pub, v.message, sig, "q out of range");
    }

    function testFuzz_rejectsAnyBitFlip(uint256 at, uint8 bit) public view {
        Vector memory v = _vector(2);
        at = bound(at, 0, v.sig.length - 1);
        bytes memory sig = bytes.concat(v.sig);
        sig[at] ^= bytes1(uint8(1) << (bit % 8));
        (bool ok,) = harness.hss(v.pub, v.message, sig);
        assertFalse(ok);
    }

    function _assertRejected(bytes memory pub, bytes memory message, bytes memory sig, string memory what)
        internal
        view
    {
        (bool ok, uint256 index) = harness.hss(pub, message, sig);
        assertFalse(ok, what);
        assertEq(index, 0, what);
    }

    function _cut(bytes memory b, uint256 len) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out[i] = b[i];
        }
    }

    /// @dev The LMS type word of level `l`: from the public key for level 0, else from the signed public key
    /// that precedes level `l` in the signature.
    function _lmsTypeAt(Vector memory v, uint256 l) internal pure returns (bytes memory word) {
        word = new bytes(4);
        if (l == 0) {
            for (uint256 k; k < 4; ++k) {
                word[k] = v.pub[4 + k];
            }
            return word;
        }
        uint256 at = 4;
        uint256 lmsType = uint32(bytes4(_slice4(v.pub, 4)));
        uint256 otsType = uint32(bytes4(_slice4(v.pub, 8)));
        for (uint256 level; level < l; ++level) {
            (, uint256 p,) = LmsVerifier.otsParams(otsType);
            at += 44 + 32 * (p + LmsVerifier.lmsHeight(lmsType));
            lmsType = uint32(bytes4(_slice4(v.sig, at)));
            otsType = uint32(bytes4(_slice4(v.sig, at + 4)));
            if (level + 1 == l) {
                for (uint256 k; k < 4; ++k) {
                    word[k] = v.sig[at + k];
                }
            }
            at += 56;
        }
    }

    function _slice4(bytes memory b, uint256 at) internal pure returns (bytes memory w) {
        w = new bytes(4);
        for (uint256 k; k < 4; ++k) {
            w[k] = b[at + k];
        }
    }
}
