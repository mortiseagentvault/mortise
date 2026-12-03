// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {LiveVault} from "./LiveVault.sol";
import {AaveV3Adapter} from "../src/adapters/AaveV3Adapter.sol";

/// @notice AaveV3Adapter against the live Gate and Kaskad, the Aave v3 deployment (pool revision 7) on Robinhood
/// Chain. Only USDG has a limit: the aToken is not declared, so withdrawing is not charged.
contract MortiseAaveV3ForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;
    address internal constant KASKAD_POOL = 0x91D1D9294a5e735746FA3e68BF88286cA6c485d5;
    address internal constant KASKAD_AUSDG = 0x297b91f20DB44c9063133C5bD27B42F24b1872fF;

    AaveV3Adapter internal aave;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        aave = new AaveV3Adapter(KASKAD_POOL);
        deal(USDG, vault, 10_000e6);
        _enableAgent(address(aave));
        _listMarket(address(aave), _addr(USDG));
        _setCap(USDG, type(uint128).max);
    }

    function test_SupplyAndWithdraw() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        _run(address(aave), abi.encode(AaveV3Adapter.Op.Supply, USDG, uint256(1000e6)));
        assertEq(before - IERC20(USDG).balanceOf(vault), 1000e6, "supplied");
        assertGe(IERC20(KASKAD_AUSDG).balanceOf(vault), 1000e6 - 1, "aUSDG to the vault");
        _run(address(aave), abi.encode(AaveV3Adapter.Op.Withdraw, USDG, type(uint256).max));
        assertGe(IERC20(USDG).balanceOf(vault), before - 1, "all back to the vault");
        assertEq(IERC20(KASKAD_AUSDG).balanceOf(vault), 0, "position closed");
    }

    function test_RevertWhen_AssetNotListed() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(aave), _addr(WETH)));
        _run(address(aave), abi.encode(AaveV3Adapter.Op.Supply, WETH, uint256(0.1 ether)));
    }
}
