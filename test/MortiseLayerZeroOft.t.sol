// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {BridgeVault} from "./BridgeVault.sol";
import {LayerZeroOftAdapter} from "../src/adapters/LayerZeroOftAdapter.sol";

/// @notice LayerZeroOftAdapter against the live Gate and USDG's real LayerZero OFT (mint and burn) on Robinhood
/// Chain, sending to Ethereum. Delivery on Ethereum is outside a fork.
contract MortiseLayerZeroOftForkTest is BridgeVault {
    uint256 internal constant FORK_BLOCK = 128506235;
    address internal constant USDG_OFT = 0x0d54755f5106BfdB43f7a35f5D49a23F940628d1;
    uint32 internal constant ETHEREUM_EID = 30101;

    LayerZeroOftAdapter internal lz;
    address internal receiver;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        lz = new LayerZeroOftAdapter(address(GATE), USDG_OFT);
        receiver = makeAddr("receiver on Ethereum");
        deal(USDG, vault, 1000e6);
        _enableAgent(address(lz));
        _listMarket(address(lz), lz.routeOf(ETHEREUM_EID, _addr(receiver), 0.99e36, 0.01 ether));
        _setCap(USDG, 500e6);
        _setCap(ETH, 0.1 ether);
    }

    function _send(bytes32 to, uint256 maxFee, uint256 amount) internal returns (bytes[][] memory) {
        return _run(address(lz), abi.encode(ETHEREUM_EID, to, uint256(0.99e36), maxFee, amount, uint256(0)));
    }

    function test_SendUsdg() public {
        uint256 ethBefore = vault.balance;
        vm.recordLogs();
        _send(_addr(receiver), 0.01 ether, 100e6);
        assertEq(IERC20(USDG).balanceOf(vault), 900e6, "USDG sent");
        uint256 fee = ethBefore - vault.balance;
        assertGt(fee, 0, "fee paid in ETH");
        assertEq(GATE.cap(vault, agent, ETH).used, fee, "fee charged to the ETH cap");
        assertEq(GATE.cap(vault, agent, USDG).used, 100e6, "charged to the USDG cap");
        assertTrue(_logged(abi.encodePacked(_addr(receiver))), "packet carries the listed recipient");
    }

    function test_RevertWhen_RouteNotListed() public {
        bytes32 route = lz.routeOf(ETHEREUM_EID, _addr(agent), 0.99e36, 0.01 ether);
        vm.expectRevert(abi.encodeWithSelector(LayerZeroOftAdapter.NotListed.selector, route));
        _send(_addr(agent), 0.01 ether, 100e6);
    }

    function test_RevertWhen_FeeAboveRouteMaximum() public {
        _listMarket(address(lz), lz.routeOf(ETHEREUM_EID, _addr(receiver), 0.99e36, 1));
        vm.expectPartialRevert(LayerZeroOftAdapter.FeeTooHigh.selector);
        _send(_addr(receiver), 1, 100e6);
    }

    function test_RevertWhen_OverCap() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 600e6, 500e6));
        _send(_addr(receiver), 0.01 ether, 600e6);
    }
}
