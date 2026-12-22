// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Fork-only stand-in for the ArbSys precompile at 0x64: anvil answers arbBlockNumber but not arbBlockHash.
contract ArbSysForkStandIn {
    function arbBlockNumber() external view returns (uint256) {
        return block.number;
    }

    function arbBlockHash(uint256 n) external view returns (bytes32 h) {
        h = blockhash(n);
        require(h != bytes32(0), "invalid block number");
    }
}
