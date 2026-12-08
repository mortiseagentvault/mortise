// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BellwetherCheck} from "../src/BellwetherCheck.sol";

/// @notice Differential test of the answer checker against vectors computed in Python from the paper's curves:
/// correct answers, the next scalar, the negated point, scalars outside [1, n) and points off the curve.
contract BellwetherCheckTest is Test {
    function test_MatchesPythonOnEveryVector() public {
        string memory json = vm.readFile("test/fixtures/bellwether-check-cases.json");
        uint256[] memory p = vm.parseJsonUintArray(json, ".p");
        uint256[] memory n = vm.parseJsonUintArray(json, ".n");
        uint256[] memory gx = vm.parseJsonUintArray(json, ".gx");
        uint256[] memory gy = vm.parseJsonUintArray(json, ".gy");
        uint256[] memory px = vm.parseJsonUintArray(json, ".px");
        uint256[] memory py = vm.parseJsonUintArray(json, ".py");
        uint256[] memory k = vm.parseJsonUintArray(json, ".k");
        bool[] memory ok = vm.parseJsonBoolArray(json, ".ok");
        assertEq(p.length, 3128, "vector count");
        uint256 accepted;
        for (uint256 i; i < p.length; ++i) {
            bool got = BellwetherCheck.check(p[i], n[i], gx[i], gy[i], px[i], py[i], k[i]);
            if (got != ok[i]) {
                emit log_named_uint("failing vector", i);
                fail();
            }
            if (got) ++accepted;
        }
        assertEq(accepted, 1020, "accepted count");
    }

    /// With n set too large, scalars n, n+1 and n+2 reach the point at infinity or a doubling of equal points.
    /// The checker must refuse them for a target that is not 0*G, 1*G or 2*G.
    function test_WrongOrderNeverAcceptsAnyTarget() public view {
        string memory json = vm.readFile("test/fixtures/bellwether-wrong-order-cases.json");
        uint256[] memory p = vm.parseJsonUintArray(json, ".p");
        uint256[] memory n = vm.parseJsonUintArray(json, ".n");
        uint256[] memory gx = vm.parseJsonUintArray(json, ".gx");
        uint256[] memory gy = vm.parseJsonUintArray(json, ".gy");
        uint256[] memory px = vm.parseJsonUintArray(json, ".px");
        uint256[] memory py = vm.parseJsonUintArray(json, ".py");
        uint256[] memory k = vm.parseJsonUintArray(json, ".k");
        assertEq(p.length, 51, "vector count");
        for (uint256 i; i < p.length; ++i) {
            assertFalse(BellwetherCheck.check(p[i], n[i], gx[i], gy[i], px[i], py[i], k[i]), vm.toString(i));
        }
    }
}
