// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";

/// @notice SLH-DSA-SHA2-128s against the NIST ACVP sigVer vectors for FIPS 205 (usnistgov/ACVP-Server,
/// SLH-DSA-sigVer-FIPS205: the 128s test groups, internal and external pure interfaces), plus malformed inputs.
contract SlhDsaVerifierTest is Test {
    uint256 internal constant CASES = 14;

    SlhDsaVerifier internal slh;

    function setUp() public {
        slh = new SlhDsaVerifier(63, 7, 12, 14, 4, 30);
    }

    function _run(string memory name, bool internalInterface) internal view {
        string memory json = vm.readFile(string.concat("test/fixtures/slh-dsa/", name, ".json"));
        uint256 valid;
        for (uint256 i; i < CASES; ++i) {
            string memory at = string.concat(".[", vm.toString(i), "]");
            bytes memory pk = vm.parseJsonBytes(json, string.concat(at, ".d_pk"));
            bytes memory message = vm.parseJsonBytes(json, string.concat(at, ".b_message"));
            bytes memory signature = vm.parseJsonBytes(json, string.concat(at, ".e_signature"));
            bool expected = vm.parseJsonBool(json, string.concat(at, ".c_ok"));
            bool got = internalInterface
                ? slh.verifyInternal(pk, message, signature)
                : slh.verify(pk, vm.parseJsonBytes(json, string.concat(at, ".a_ctx")), message, signature);
            uint256 tcId = vm.parseJsonUint(json, string.concat(at, ".f_tcId"));
            assertEq(got, expected, string.concat(name, " tcId ", vm.toString(tcId)));
            if (expected) ++valid;
        }
        assertGt(valid, 0, "some vectors are valid");
        assertLt(valid, CASES, "some vectors are invalid");
    }

    function test_Acvp128sInternal() public view {
        _run("128s_internal", true);
    }

    function test_Acvp128sExternalPure() public view {
        _run("128s_external", false);
    }

    function test_Parameters() public view {
        assertEq(slh.SIGNATURE_BYTES(), 7856, "FIPS 205 Table 2");
        assertEq(slh.H(), 63, "h");
        assertEq(slh.D(), 7, "d");
    }

    function test_MalformedInputsAreRejected() public view {
        string memory json = vm.readFile("test/fixtures/slh-dsa/128s_internal.json");
        uint256 i;
        while (!vm.parseJsonBool(json, string.concat(".[", vm.toString(i), "].c_ok"))) ++i;
        string memory at = string.concat(".[", vm.toString(i), "]");
        bytes memory pk = vm.parseJsonBytes(json, string.concat(at, ".d_pk"));
        bytes memory message = vm.parseJsonBytes(json, string.concat(at, ".b_message"));
        bytes memory signature = vm.parseJsonBytes(json, string.concat(at, ".e_signature"));
        assertTrue(slh.verifyInternal(pk, message, signature), "valid");

        assertFalse(slh.verifyInternal(bytes.concat(pk, hex"00"), message, signature), "long key");
        assertFalse(slh.verifyInternal(pk, message, bytes.concat(signature, hex"00")), "long signature");
        assertFalse(slh.verifyInternal(pk, message, ""), "empty signature");
        assertFalse(slh.verifyInternal("", message, signature), "empty key");
        assertFalse(slh.verify(pk, new bytes(256), message, signature), "context over 255 bytes");

        signature[signature.length - 1] ^= 0x01;
        assertFalse(slh.verifyInternal(pk, message, signature), "last byte flipped");
        signature[signature.length - 1] ^= 0x01;
        signature[0] ^= 0x01;
        assertFalse(slh.verifyInternal(pk, message, signature), "randomizer flipped");
        signature[0] ^= 0x01;
        pk[31] ^= 0x01;
        assertFalse(slh.verifyInternal(pk, message, signature), "root flipped");
    }

    function test_RevertWhen_ParametersAreNotSupported() public {
        vm.expectRevert(SlhDsaVerifier.BadParameters.selector);
        new SlhDsaVerifier(63, 7, 12, 14, 8, 30);
        vm.expectRevert(SlhDsaVerifier.BadParameters.selector);
        new SlhDsaVerifier(63, 7, 12, 14, 4, 31);
        // FORS indices past 32 bits.
        vm.expectRevert(SlhDsaVerifier.BadParameters.selector);
        new SlhDsaVerifier(63, 7, 32, 8, 4, 32 + 7 + 1);
    }
}
