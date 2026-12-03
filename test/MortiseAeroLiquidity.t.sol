// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {LiveVault} from "./LiveVault.sol";
import {AeroLiquidityAdapter, IAeroClPoolSlot0} from "../src/adapters/AeroLiquidityAdapter.sol";

interface IAeroPositions {
    function balanceOf(address owner) external view returns (uint256);
    function tokenOfOwnerByIndex(address owner, uint256 index) external view returns (uint256);
    function positions(uint256 tokenId)
        external
        view
        returns (uint96, address, address, address, int24, int24, int24, uint128, uint256, uint256, uint128, uint128);
}

/// @notice AeroLiquidityAdapter against the live Gate and the real Aero CL WETH/USDG pool (tick spacing 50) on
/// Robinhood Chain. The pair's two swap rates set the price band every change needs.
contract MortiseAeroLiquidityForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;
    address internal constant AERO_POOL = 0x7615926023bb149f36095645C2a81DC367d39750;
    address internal constant AERO_POOL_100 = 0x482F6152b3aD15146a3d60A5071673503a8f6070; // tick spacing 100

    AeroLiquidityAdapter internal aeroLp;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        aeroLp = new AeroLiquidityAdapter(address(GATE));
        deal(USDG, vault, 10_000e6);
        deal(WETH, vault, 2 ether);
        _enableAgent(address(aeroLp));
        _listMarket(address(aeroLp), _addr(AERO_POOL));
        _setCap(USDG, type(uint128).max);
        _setCap(WETH, type(uint128).max);
        _setRate(WETH, USDG, 1000e24); // at least 1000 USDG per WETH
        _setRate(USDG, WETH, 1e54 / 5000e6); // at least 1 WETH per 5000 USDG
    }

    function _band(address pool, int24 spacing) internal view returns (int24 lower, int24 upper) {
        (, int24 tick,,,,) = IAeroClPoolSlot0(pool).slot0();
        lower = (tick / spacing - 20) * spacing;
        upper = (tick / spacing + 20) * spacing;
    }

    function test_MintDecreaseBurn() public {
        (int24 lower, int24 upper) = _band(AERO_POOL, 50);
        AeroLiquidityAdapter.Mint memory m =
            AeroLiquidityAdapter.Mint(WETH, USDG, 50, lower, upper, 0.1 ether, 300e6, 0, 0);
        _run(address(aeroLp), abi.encode(AeroLiquidityAdapter.Op.Mint, abi.encode(m)));
        IAeroPositions npm = IAeroPositions(aeroLp.POSITION_MANAGER());
        assertEq(npm.balanceOf(vault), 1, "position owned by the vault");
        uint256 tokenId = npm.tokenOfOwnerByIndex(vault, 0);
        assertEq(IERC20(WETH).allowance(vault, address(npm)), 0, "no WETH allowance left");
        assertEq(IERC20(USDG).allowance(vault, address(npm)), 0, "no USDG allowance left");

        (,,,,,,, uint128 liquidity,,,,) = npm.positions(tokenId);
        AeroLiquidityAdapter.Change memory c = AeroLiquidityAdapter.Change(tokenId, liquidity, 0, 0, 0, 0);
        _run(address(aeroLp), abi.encode(AeroLiquidityAdapter.Op.Decrease, abi.encode(c)));
        _run(address(aeroLp), abi.encode(AeroLiquidityAdapter.Op.Burn, abi.encode(tokenId)));
        assertEq(npm.balanceOf(vault), 0, "position burned");
    }

    function test_RevertWhen_PoolNotListed() public {
        (int24 lower, int24 upper) = _band(AERO_POOL_100, 100);
        AeroLiquidityAdapter.Mint memory m =
            AeroLiquidityAdapter.Mint(WETH, USDG, 100, lower, upper, 0.1 ether, 300e6, 0, 0);
        vm.expectRevert(
            abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(aeroLp), _addr(AERO_POOL_100))
        );
        _run(address(aeroLp), abi.encode(AeroLiquidityAdapter.Op.Mint, abi.encode(m)));
    }
}
