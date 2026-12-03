// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {LiveVault} from "./LiveVault.sol";
import {MarketParams} from "../src/adapters/MorphoBlueAdapter.sol";
import {MorphoBorrowAdapter, IMorphoBorrow} from "../src/adapters/MorphoBorrowAdapter.sol";

/// @notice MorphoBorrowAdapter against the live Gate and the real Morpho Blue market lending USDG against USDe
/// (LLTV 91.5%) on Robinhood Chain, with a 50% ceiling listed by the owner.
contract MortiseMorphoBorrowForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128560000;
    address internal constant USDE = 0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34;
    uint256 internal constant CEILING = 0.5e18;

    MorphoBorrowAdapter internal borrow;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        borrow = new MorphoBorrowAdapter(address(GATE));
        deal(USDE, vault, 1000e18);
        // USDG on hand to pay the interest when the whole debt is repaid.
        deal(USDG, vault, 10e6);
        _enableAgent(address(borrow));
        _listMarket(address(borrow), borrow.marketOf(_market(), CEILING));
        _setCap(USDE, 2000e18);
        _setCap(USDG, 2000e6);
    }

    function _market() internal pure returns (MarketParams memory) {
        return MarketParams({
            loanToken: USDG,
            collateralToken: USDE,
            oracle: 0xE64849bd4AD03DfaBbe02bb521de19997a19055f,
            irm: 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1,
            lltv: 0.915e18
        });
    }

    function _op(MorphoBorrowAdapter.Op op, uint256 amount, uint256 maxLtv) internal returns (bytes[][] memory) {
        return _run(address(borrow), abi.encode(op, _market(), amount, maxLtv));
    }

    function _position() internal view returns (uint128 shares, uint128 collateral) {
        (, shares, collateral) = IMorphoBorrow(borrow.MORPHO()).position(keccak256(abi.encode(_market())), vault);
    }

    function test_SupplyBorrowRepayWithdraw() public {
        _op(MorphoBorrowAdapter.Op.SupplyCollateral, 1000e18, CEILING);
        (, uint128 collateral) = _position();
        assertEq(collateral, 1000e18, "collateral held for the vault");
        assertEq(IERC20(USDE).allowance(vault, borrow.MORPHO()), 0, "no USDe allowance left");
        assertEq(GATE.cap(vault, agent, USDE).used, 1000e18, "collateral charged to the USDe cap");

        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _op(MorphoBorrowAdapter.Op.Borrow, 450e6, CEILING);
        assertEq(IERC20(USDG).balanceOf(vault) - usdgBefore, 450e6, "borrowed to the vault");
        assertLe(borrow.ltvOf(_market(), vault), CEILING, "within the ceiling");
        assertEq(GATE.cap(vault, agent, USDG).used, 0, "borrowing is not charged");

        vm.warp(block.timestamp + 1 days);
        _op(MorphoBorrowAdapter.Op.Repay, type(uint256).max, CEILING);
        (uint128 shares,) = _position();
        assertEq(shares, 0, "debt repaid in full, interest included");
        uint256 interest = usdgBefore - IERC20(USDG).balanceOf(vault);
        assertGt(interest, 0, "a day of interest paid");
        assertLt(interest, 1e6, "less than one USDG of interest");
        assertEq(IERC20(USDG).allowance(vault, borrow.MORPHO()), 0, "no USDG allowance left");

        _op(MorphoBorrowAdapter.Op.WithdrawCollateral, 1000e18, CEILING);
        assertEq(IERC20(USDE).balanceOf(vault), 1000e18, "collateral back to the vault");
    }

    function test_PartialRepay() public {
        _op(MorphoBorrowAdapter.Op.SupplyCollateral, 1000e18, CEILING);
        _op(MorphoBorrowAdapter.Op.Borrow, 400e6, CEILING);
        (uint128 before,) = _position();
        _op(MorphoBorrowAdapter.Op.Repay, 100e6, CEILING);
        (uint128 shares,) = _position();
        assertLt(shares, before, "debt reduced");
        assertGt(shares, before / 2, "only part repaid");
        assertEq(GATE.cap(vault, agent, USDG).used, 100e6, "repayment charged to the USDG cap");
        assertEq(IERC20(USDG).allowance(vault, borrow.MORPHO()), 0, "no USDG allowance left");
    }

    function test_RevertWhen_BorrowAboveCeiling() public {
        _op(MorphoBorrowAdapter.Op.SupplyCollateral, 1000e18, CEILING);
        // 60% is below the market's 91.5% LLTV, so only the owner's 50% ceiling stops it.
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _op(MorphoBorrowAdapter.Op.Borrow, 600e6, CEILING);
    }

    function test_RevertWhen_WithdrawAboveCeiling() public {
        _op(MorphoBorrowAdapter.Op.SupplyCollateral, 1000e18, CEILING);
        _op(MorphoBorrowAdapter.Op.Borrow, 400e6, CEILING);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _op(MorphoBorrowAdapter.Op.WithdrawCollateral, 300e18, CEILING);
        // Within the ceiling it goes through.
        _op(MorphoBorrowAdapter.Op.WithdrawCollateral, 100e18, CEILING);
    }

    function test_CheckLtvRevertsAboveCeiling() public {
        _op(MorphoBorrowAdapter.Op.SupplyCollateral, 1000e18, CEILING);
        _op(MorphoBorrowAdapter.Op.Borrow, 400e6, CEILING);
        uint256 ltv = borrow.ltvOf(_market(), vault);
        assertGt(ltv, 0.39e18, "about 40%");
        vm.expectRevert(abi.encodeWithSelector(MorphoBorrowAdapter.LtvAboveCeiling.selector, ltv, 0.3e18));
        borrow.checkLtv(_market(), vault, 0.3e18);
    }

    function test_RevertWhen_CeilingNotListed() public {
        bytes32 market = borrow.marketOf(_market(), 0.8e18);
        vm.expectRevert(abi.encodeWithSelector(MorphoBorrowAdapter.NotListed.selector, market));
        _op(MorphoBorrowAdapter.Op.Borrow, 1e6, 0.8e18);

        // Open markets do not add a ceiling either.
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(borrow), true)));
        _rootBatch(s);
        vm.expectRevert(abi.encodeWithSelector(MorphoBorrowAdapter.NotListed.selector, market));
        _op(MorphoBorrowAdapter.Op.Borrow, 1e6, 0.8e18);
    }

    function test_RevertWhen_CeilingAtOrAboveLltv() public {
        vm.expectRevert(abi.encodeWithSelector(MorphoBorrowAdapter.BadCeiling.selector, 0.915e18, 0.915e18));
        _op(MorphoBorrowAdapter.Op.Borrow, 1e6, 0.915e18);
    }

    function test_RevertWhen_RepayWithoutDebt() public {
        vm.expectRevert(MorphoBorrowAdapter.NoDebt.selector);
        _op(MorphoBorrowAdapter.Op.Repay, type(uint256).max, CEILING);
    }
}
