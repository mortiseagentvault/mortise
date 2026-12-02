// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {SwapVault} from "./SwapVault.sol";
import {AeroSlipstreamAdapter, AeroSwap} from "../src/adapters/AeroSlipstreamAdapter.sol";

/// @notice AeroSlipstreamAdapter against the live Gate and the real Aero CL WETH/USDG pool (tick spacing 50) on
/// Robinhood Chain.
contract MortiseAeroSlipstreamForkTest is SwapVault {
    uint256 internal constant FORK_BLOCK = 128318583;
    address internal constant AERO_CL_WETH_USDG = 0x7615926023bb149f36095645C2a81DC367d39750;

    AeroSlipstreamAdapter internal aero;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        aero = new AeroSlipstreamAdapter(address(GATE));
        _setUpSwapAgent();
        _allow(address(aero), _addr(AERO_CL_WETH_USDG));
    }

    function test_EthToUsdgAndBack() public {
        _roundTrip(
            address(aero),
            abi.encode(AeroSwap(ETH, USDG, 50, 0.1 ether, 0)),
            abi.encode(AeroSwap(USDG, ETH, 50, 100e6, 0)),
            0.1 ether,
            100e6,
            aero.SWAP_ROUTER()
        );
        assertEq(aero.SWAP_ROUTER().balance, 0, "router keeps no ETH");
        assertEq(IERC20(WETH).balanceOf(aero.SWAP_ROUTER()), 0, "router keeps no WETH");
    }

    /// @dev ETH parked in the router must not pay for the vault's WETH, or the vault's approval stays unspent.
    function test_WethInWithEthParkedInRouter() public {
        _priceWeth();
        deal(WETH, vault, 1 ether);
        vm.deal(address(this), 1 ether);
        (bool ok,) =
            aero.SWAP_ROUTER().call{value: 1 ether}(abi.encodeWithSignature("multicall(bytes[])", new bytes[](0)));
        assertTrue(ok, "ETH parked");
        uint256 ethBefore = vault.balance;
        _run(address(aero), abi.encode(AeroSwap(WETH, USDG, 50, 0.1 ether, 0)));
        assertEq(IERC20(WETH).allowance(vault, aero.SWAP_ROUTER()), 0, "WETH approval spent");
        assertEq(vault.balance - ethBefore, 1 ether, "parked ETH went to the vault");
        assertEq(aero.SWAP_ROUTER().balance, 0, "router keeps no ETH");
    }

    function test_RevertWhen_BelowFloor() public {
        _raiseFloor(ETH);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(aero), abi.encode(AeroSwap(ETH, USDG, 50, 0.1 ether, 0)));
    }

    function test_RevertWhen_PoolNotListed() public {
        address unlisted = 0x482F6152b3aD15146a3d60A5071673503a8f6070; // Aero CL WETH/USDG, tick spacing 100
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(aero), _addr(unlisted)));
        _run(address(aero), abi.encode(AeroSwap(ETH, USDG, 100, 0.1 ether, 0)));
    }
}
