// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {LiveVault} from "./LiveVault.sol";
import {ListaLendingAdapter, MoolahMarketParams} from "../src/adapters/ListaLendingAdapter.sol";

/// @notice ListaLendingAdapter against the live Gate and the real Lista Lending (Moolah) USDG market with WETH
/// collateral (LLTV 86%, no supplier whitelist) on Robinhood Chain.
contract MortiseListaLendingForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;
    address internal constant MOOLAH_ORACLE = 0x5Cd69B255b262630C016C8374CdDF2fd242fcD3a;
    address internal constant MOOLAH_IRM = 0xA2525f5d495aDfc370F5674CD39365d0233d95Fc;

    ListaLendingAdapter internal lista;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        lista = new ListaLendingAdapter(address(GATE));
        deal(USDG, vault, 10_000e6);
        _enableAgent(address(lista));
        _listMarket(address(lista), keccak256(abi.encode(_moolah())));
        _setCap(USDG, type(uint128).max);
    }

    function _moolah() internal pure returns (MoolahMarketParams memory) {
        return MoolahMarketParams(USDG, WETH, MOOLAH_ORACLE, MOOLAH_IRM, 0.86e18);
    }

    function test_SupplyAndWithdraw() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        _run(address(lista), abi.encode(ListaLendingAdapter.Op.Supply, _moolah(), uint256(1000e6), uint256(0)));
        assertEq(before - IERC20(USDG).balanceOf(vault), 1000e6, "supplied");
        assertEq(IERC20(USDG).allowance(vault, lista.MOOLAH()), 0, "no allowance left");
        _run(address(lista), abi.encode(ListaLendingAdapter.Op.Withdraw, _moolah(), uint256(999e6), uint256(0)));
        assertEq(before - IERC20(USDG).balanceOf(vault), 1e6, "withdrawn to the vault");
    }

    function test_RevertWhen_MarketNotListed() public {
        MoolahMarketParams memory other = _moolah();
        other.lltv = 0.77e18;
        bytes32 id = keccak256(abi.encode(other));
        vm.expectRevert(abi.encodeWithSelector(ListaLendingAdapter.NotListed.selector, id));
        _run(address(lista), abi.encode(ListaLendingAdapter.Op.Supply, other, uint256(1e6), uint256(0)));
    }
}
