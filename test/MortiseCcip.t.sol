// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {BridgeVault} from "./BridgeVault.sol";
import {CcipAdapter} from "../src/adapters/CcipAdapter.sol";

/// @notice CcipAdapter against the live Gate and the real Chainlink CCIP router on Robinhood Chain, sending LINK
/// (a burn and mint pool) to Ethereum. Delivery on Ethereum is outside a fork.
contract MortiseCcipForkTest is BridgeVault {
    uint256 internal constant FORK_BLOCK = 128506235;
    address internal constant LINK = 0x492641F648a4986844848E0beFE66D14817bCE34;
    uint64 internal constant ETHEREUM_SELECTOR = 5009297550715157269;

    CcipAdapter internal ccip;
    address internal receiver;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        ccip = new CcipAdapter(address(GATE));
        receiver = makeAddr("receiver on Ethereum");
        deal(LINK, vault, 10 ether);
        _enableAgent(address(ccip));
        _listMarket(address(ccip), ccip.routeOf(ETHEREUM_SELECTOR, receiver, LINK, 0.01 ether));
        _setCap(LINK, 5 ether);
        _setCap(ETH, 0.1 ether);
    }

    function test_SendLink() public {
        uint256 ethBefore = vault.balance;
        vm.recordLogs();
        _run(address(ccip), abi.encode(ETHEREUM_SELECTOR, receiver, LINK, uint256(0.01 ether), uint256(1 ether)));
        assertEq(IERC20(LINK).balanceOf(vault), 9 ether, "LINK sent");
        assertEq(IERC20(LINK).allowance(vault, ccip.ROUTER()), 0, "no allowance left");
        uint256 fee = ethBefore - vault.balance;
        assertGt(fee, 0, "fee paid in ETH");
        assertEq(GATE.cap(vault, agent, ETH).used, fee, "fee charged to the ETH cap");
        assertTrue(_logged(abi.encode(receiver)), "message carries the listed recipient");
    }

    function test_RevertWhen_RouteNotListed() public {
        bytes32 route = ccip.routeOf(ETHEREUM_SELECTOR, agent, LINK, 0.01 ether);
        vm.expectRevert(abi.encodeWithSelector(CcipAdapter.NotListed.selector, route));
        _run(address(ccip), abi.encode(ETHEREUM_SELECTOR, agent, LINK, uint256(0.01 ether), uint256(1 ether)));
    }

    function test_RevertWhen_FeeAboveRouteMaximum() public {
        _listMarket(address(ccip), ccip.routeOf(ETHEREUM_SELECTOR, receiver, LINK, 1));
        vm.expectPartialRevert(CcipAdapter.FeeTooHigh.selector);
        _run(address(ccip), abi.encode(ETHEREUM_SELECTOR, receiver, LINK, uint256(1), uint256(1 ether)));
    }

    function test_RevertWhen_OverCap() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, LINK, 6 ether, 5 ether));
        _run(address(ccip), abi.encode(ETHEREUM_SELECTOR, receiver, LINK, uint256(0.01 ether), uint256(6 ether)));
    }
}
