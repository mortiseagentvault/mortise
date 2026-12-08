// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title BellwetherCheck
/// @notice Is k * G == P on y^2 = x^3 + 7 over F_p? Jacobian coordinates, no inversion: compares X == x * Z^2 and
/// Y == y * Z^3. Checked against an independent Python implementation (tools/bellwether/vectors.py) on 3,128 vectors
/// and with Halmos for its input guards.
library BellwetherCheck {
    function onCurve(uint256 p, uint256 x, uint256 y) internal pure returns (bool) {
        if (x >= p || y >= p) return false;
        return mulmod(y, y, p) == addmod(mulmod(mulmod(x, x, p), x, p), 7, p);
    }

    function check(uint256 p, uint256 n, uint256 gx, uint256 gy, uint256 px, uint256 py, uint256 k)
        internal
        pure
        returns (bool)
    {
        if (k == 0 || k >= n) return false;
        if (!onCurve(p, px, py) || !onCurve(p, gx, gy)) return false;
        (uint256 x, uint256 y, uint256 z) = _mul(p, gx, gy, k);
        return _equals(p, x, y, z, px, py);
    }

    function _equals(uint256 p, uint256 x, uint256 y, uint256 z, uint256 px, uint256 py) private pure returns (bool) {
        // Z = 0 is the point at infinity, never a valid answer. Unreachable for 1 <= k < n when n is the prime order
        // of G; refused anyway so a wrong n cannot make every target match.
        if (z == 0) return false;
        uint256 zz = mulmod(z, z, p);
        return x == mulmod(px, zz, p) && y == mulmod(py, mulmod(zz, z, p), p);
    }

    // Left-to-right double-and-add. Doubling dbl-2009-l (a = 0), addition madd-2007-bl.
    // For 1 <= k < n the accumulator never equals +-G or infinity, so no special cases.
    function _mul(uint256 p, uint256 gx, uint256 gy, uint256 k) private pure returns (uint256 x, uint256 y, uint256 z) {
        assembly ("memory-safe") {
            let bit := 255
            for {} iszero(and(shr(bit, k), 1)) {} { bit := sub(bit, 1) }
            x := gx
            y := gy
            z := 1
            for {} gt(bit, 0) {} {
                bit := sub(bit, 1)
                {
                    let a := mulmod(x, x, p)
                    let c := mulmod(y, y, p)
                    z := mulmod(mulmod(2, y, p), z, p)
                    let d := addmod(x, c, p)
                    c := mulmod(c, c, p)
                    d := mulmod(2, addmod(mulmod(d, d, p), sub(p, addmod(a, c, p)), p), p)
                    a := mulmod(3, a, p)
                    x := addmod(mulmod(a, a, p), sub(p, mulmod(2, d, p)), p)
                    y := addmod(mulmod(a, addmod(d, sub(p, x), p), p), sub(p, mulmod(8, c, p)), p)
                }
                if and(shr(bit, k), 1) {
                    let zz := mulmod(z, z, p)
                    let h := addmod(mulmod(gx, zz, p), sub(p, x), p)
                    let r := mulmod(2, addmod(mulmod(mulmod(gy, z, p), zz, p), sub(p, y), p), p)
                    z := addmod(z, h, p)
                    let hh := mulmod(h, h, p)
                    z := addmod(addmod(mulmod(z, z, p), sub(p, zz), p), sub(p, hh), p)
                    hh := mulmod(4, hh, p)
                    let j := mulmod(h, hh, p)
                    let v := mulmod(x, hh, p)
                    x := addmod(addmod(mulmod(r, r, p), sub(p, j), p), sub(p, mulmod(2, v, p)), p)
                    y := addmod(mulmod(r, addmod(v, sub(p, x), p), p), sub(p, mulmod(mulmod(2, y, p), j, p)), p)
                }
            }
        }
    }
}
