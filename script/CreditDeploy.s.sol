// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";
import {CreditAdapter} from "../src/adapters/CreditAdapter.sol";

/// @title CreditDeploy
/// @notice Deploys the credit pool and its adapter on Robinhood Chain through the Safe singleton factory, as
/// MortiseDeploy does the rest: an address depends on the code and its arguments, and what is there is skipped.
/// @dev forge script script/CreditDeploy.s.sol --rpc-url <url> --broadcast, with CREDIT_SIGNING_KEY and
/// CREDIT_PROOF_KEY as `creditd keygen` prints them, and CREDIT_SERVER, the vault that receives what notes spend and
/// may stop new deposits. None of them can be changed afterwards.
contract CreditDeploy is Script {
    address public constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 public constant SALT = keccak256("mortise.v1");
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    /// @notice The SLH-DSA-SHA2-128s verifier of Lock v2.
    address public constant SLH_DSA = 0x69f2f5a002ACF42e49c2e3A785576ba1c4A6A4b3;
    uint64 public constant CAP = 2e6;
    uint64 public constant LIMIT = 25e6;
    uint48 public constant TERM = 30 days;
    uint48 public constant WINDOW = 7 days;

    error NoCode(address needed);
    error DeployFailed(address addr);

    function run() external returns (MortiseCreditPool pool, CreditAdapter adapter) {
        vm.startBroadcast();
        (pool, adapter) = deploy(
            vm.envAddress("CREDIT_SERVER"), vm.envBytes32("CREDIT_SIGNING_KEY"), vm.envBytes32("CREDIT_PROOF_KEY")
        );
        vm.stopBroadcast();
        console2.log("Server", pool.SERVER());
        console2.log("MortiseCreditPool", address(pool));
        console2.log("CreditAdapter", address(adapter));
    }

    function deploy(address server, bytes32 signingKey, bytes32 proofKey)
        public
        returns (MortiseCreditPool pool, CreditAdapter adapter)
    {
        if (USDG.code.length == 0) revert NoCode(USDG);
        if (SLH_DSA.code.length == 0) revert NoCode(SLH_DSA);
        // A mistyped address has no code, and could not be corrected.
        if (server.code.length == 0) revert NoCode(server);
        bytes memory terms = abi.encode(USDG, SLH_DSA, server, signingKey, proofKey, CAP, LIMIT, TERM, WINDOW);
        pool = MortiseCreditPool(_create2(abi.encodePacked(type(MortiseCreditPool).creationCode, terms)));
        adapter = CreditAdapter(_create2(abi.encodePacked(type(CreditAdapter).creationCode, abi.encode(pool))));
    }

    function _create2(bytes memory initCode) internal returns (address addr) {
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), SINGLETON_FACTORY, SALT, keccak256(initCode)));
        addr = address(uint160(uint256(hash)));
        if (addr.code.length != 0) return addr;
        (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SALT, initCode));
        if (!ok || addr.code.length == 0) revert DeployFailed(addr);
    }
}
