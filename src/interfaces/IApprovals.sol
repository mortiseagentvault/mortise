// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

interface IERC20Approve {
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IPermit2Approve {
    /// @dev An expiration of 0 lasts until the end of the current block.
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}
