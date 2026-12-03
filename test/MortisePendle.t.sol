// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {LiveVault} from "./LiveVault.sol";
import {PendleAdapter} from "../src/adapters/PendleAdapter.sol";

/// @notice PendleAdapter against the live Gate and the real Pendle USDG market (expiry 25 Mar 2027) on Robinhood
/// Chain.
contract MortisePendleForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;
    address internal constant PENDLE_MARKET = 0xC2B89e6EcA583e2c232201ac557E9bE58AF55f4c;
    address internal constant PENDLE_PT = 0x6982e39521A070a3C40782548bfBED6Dc8F566ef; // 6 decimals
    uint256 internal constant PENDLE_EXPIRY = 1805932800;
    // The Pendle PFE market on the same factory, never listed.
    address internal constant PFE_MARKET = 0x892DeFBf510D9baA96dBd2a51B13E879A857a79b;
    // Aero CL WETH/USDG, a real contract that is not a Pendle market.
    address internal constant AERO_POOL = 0x7615926023bb149f36095645C2a81DC367d39750;

    PendleAdapter internal pendle;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        pendle = new PendleAdapter(address(GATE));
        deal(USDG, vault, 10_000e6);
        _enableAgent(address(pendle));
        _listMarket(address(pendle), _addr(PENDLE_MARKET));
        _setCap(USDG, type(uint128).max);
        _setCap(PENDLE_PT, type(uint128).max);
        // PT is bought below par and sold or redeemed near it.
        _setRate(USDG, PENDLE_PT, 1e36);
        _setRate(PENDLE_PT, USDG, 0.9e36);
    }

    function test_BuySellAndRedeem() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        _run(address(pendle), abi.encode(PendleAdapter.Op.Buy, PENDLE_MARKET, USDG, uint256(1000e6), uint256(0)));
        uint256 pt = IERC20(PENDLE_PT).balanceOf(vault);
        assertGe(pt, 1000e6, "PT at a discount, at least the floor");
        assertEq(before - IERC20(USDG).balanceOf(vault), 1000e6, "USDG paid");
        assertEq(IERC20(USDG).allowance(vault, pendle.ROUTER()), 0, "no allowance left");

        _run(address(pendle), abi.encode(PendleAdapter.Op.Sell, PENDLE_MARKET, USDG, pt / 2, uint256(0)));
        assertEq(IERC20(PENDLE_PT).allowance(vault, pendle.ROUTER()), 0, "no PT allowance left");

        // After maturity a PT redeems one to one for the underlying.
        vm.warp(PENDLE_EXPIRY + 1);
        uint256 rest = IERC20(PENDLE_PT).balanceOf(vault);
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(pendle), abi.encode(PendleAdapter.Op.Redeem, PENDLE_MARKET, USDG, rest, uint256(0)));
        assertEq(IERC20(PENDLE_PT).balanceOf(vault), 0, "PT redeemed");
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, rest * 99 / 100, "about one USDG per PT");
    }

    function test_RevertWhen_RedeemBeforeExpiry() public {
        vm.expectRevert(abi.encodeWithSelector(PendleAdapter.NotExpired.selector, PENDLE_MARKET));
        _run(address(pendle), abi.encode(PendleAdapter.Op.Redeem, PENDLE_MARKET, USDG, uint256(1e6), uint256(0)));
    }

    function test_RevertWhen_NotAPendleMarket() public {
        vm.expectRevert(abi.encodeWithSelector(PendleAdapter.NotPendleMarket.selector, AERO_POOL));
        _run(address(pendle), abi.encode(PendleAdapter.Op.Buy, AERO_POOL, USDG, uint256(1e6), uint256(0)));
    }

    function test_RevertWhen_MarketNotListed() public {
        vm.expectRevert(abi.encodeWithSelector(PendleAdapter.NotListed.selector, PFE_MARKET));
        _run(address(pendle), abi.encode(PendleAdapter.Op.Buy, PFE_MARKET, USDG, uint256(1e6), uint256(0)));
    }
}
