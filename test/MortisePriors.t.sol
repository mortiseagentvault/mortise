// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {LiveVault} from "./LiveVault.sol";
import {PriorsAdapter} from "../src/adapters/PriorsAdapter.sol";

interface IPriorsShares {
    function shares(address who) external view returns (uint256);
}

/// @notice PriorsAdapter against the live Gate and the real Priors credit pool on Robinhood Chain.
contract MortisePriorsForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128338933;

    PriorsAdapter internal priors;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        priors = new PriorsAdapter(address(GATE));
        deal(USDG, vault, 10_000e6);
        _enableAgent(address(priors));
        _listMarket(address(priors), priors.LEND());
        _listMarket(address(priors), priors.borrowOf(1));
        _setCap(USDG, type(uint128).max);
    }

    function test_LendAndWithdraw() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        _run(address(priors), abi.encode(PriorsAdapter.Op.Deposit, uint256(0), uint256(100e6), uint256(1), uint64(0)));
        assertEq(before - IERC20(USDG).balanceOf(vault), 100e6, "deposited");
        uint256 sh = IPriorsShares(priors.POOL()).shares(vault);
        assertGt(sh, 0, "shares to the vault");
        _run(address(priors), abi.encode(PriorsAdapter.Op.Withdraw, uint256(0), sh, uint256(0), uint64(0)));
        // Leaving inside the seven-day hold costs 0.5%, which stays with the other lenders.
        assertGe(IERC20(USDG).balanceOf(vault), before - 0.5e6 - 1, "back to the vault less the early exit fee");
        assertEq(IPriorsShares(priors.POOL()).shares(vault), 0, "no shares left");
    }

    function test_RevertWhen_RepaysSomeoneElsesLoan() public {
        vm.expectPartialRevert(PriorsAdapter.NotVaultLoan.selector);
        _run(address(priors), abi.encode(PriorsAdapter.Op.Repay, uint256(1), uint256(0), uint256(0), uint64(0)));
    }

    /// @dev A listed identity passes the adapter: the plan names its market. Borrowing itself needs an identity the
    /// vault owns, which this fork does not have.
    function test_ListedIdentityPlans() public view {
        bytes memory borrow =
            abi.encode(PriorsAdapter.Op.Borrow, uint256(1), uint256(5e6), uint256(1e6), uint64(1 days));
        assertEq(priors.plan(vault, borrow).market, priors.borrowOf(1), "listed identity planned");
    }

    /// @dev Each identity is its own market: identity 2 was never listed, and open markets do not add it, since
    /// anyone can hand the vault an identity.
    function test_RevertWhen_IdentityNotListed() public {
        bytes memory borrow =
            abi.encode(PriorsAdapter.Op.Borrow, uint256(2), uint256(5e6), uint256(1e6), uint64(1 days));
        vm.expectRevert(abi.encodeWithSelector(PriorsAdapter.NotListed.selector, uint256(2)));
        _run(address(priors), borrow);

        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(priors), true)));
        _rootBatch(s);
        vm.expectRevert(abi.encodeWithSelector(PriorsAdapter.NotListed.selector, uint256(2)));
        _run(address(priors), borrow);
    }
}
