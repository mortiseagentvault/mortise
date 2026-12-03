// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {LiveVault} from "./LiveVault.sol";
import {WethAdapter} from "../src/adapters/WethAdapter.sol";

/// @notice MortisePauseGuard against the live Gate and the real Chainlink ETH/USD feed on Robinhood Chain.
contract MortisePauseGuardForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128560000;
    address internal constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;

    MortisePauseGuard internal guard;
    address internal watcher;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        guard = new MortisePauseGuard(address(GATE));
        watcher = makeAddr("watcher");
        // ETH between 100 and 100,000 USD, answered within a day.
        MortisePauseGuard.Trip[] memory trips = new MortisePauseGuard.Trip[](1);
        trips[0] = MortisePauseGuard.Trip(Feed(ETH_USD, 1 days, address(0)), 100e18, 100_000e18);
        Execution[] memory s = new Execution[](3);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setPauser, (address(guard))));
        s[1] = Execution(address(guard), 0, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, true)));
        s[2] = Execution(address(guard), 0, abi.encodeCall(MortisePauseGuard.setTrips, (trips)));
        _rootBatch(s);
    }

    function _setTrip(uint256 min, uint256 max) internal {
        MortisePauseGuard.Trip[] memory trips = new MortisePauseGuard.Trip[](1);
        trips[0] = MortisePauseGuard.Trip(Feed(ETH_USD, 1 days, address(0)), min, max);
        Execution[] memory s = new Execution[](1);
        s[0] = Execution(address(guard), 0, abi.encodeCall(MortisePauseGuard.setTrips, (trips)));
        _rootBatch(s);
    }

    function test_WatcherPausesAndOnlyTheRootUnpauses() public {
        WethAdapter weth = new WethAdapter();
        _enableAgent(address(weth));
        _listMarket(address(weth), _addr(WETH));
        _setCap(ETH, 1 ether);
        _run(address(weth), abi.encode(true, uint256(0.1 ether)));

        vm.prank(watcher);
        guard.pause(vault);
        assertTrue(GATE.isPaused(vault), "paused");
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault));
        _run(address(weth), abi.encode(true, uint256(0.1 ether)));

        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.unpause, ()));
        _rootBatch(s);
        assertFalse(GATE.isPaused(vault), "unpaused by the root");
    }

    function test_RevertWhen_NotWatcher() public {
        address stranger = makeAddr("stranger");
        // A stranger can name itself a watcher only of its own address, never of the vault.
        vm.prank(stranger);
        guard.setWatcher(stranger, true);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortisePauseGuard.NotWatcher.selector, stranger));
        guard.pause(vault);
    }

    function test_AnyoneTripsWhenPriceLeavesTheBounds() public {
        _setTrip(1_000_000e18, 0);
        vm.prank(makeAddr("anyone"));
        guard.trip(vault, 0);
        assertTrue(GATE.isPaused(vault), "paused by the trip");

        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.unpause, ()));
        _rootBatch(s);
        guard.trip(vault, 0);
        assertTrue(GATE.isPaused(vault), "trips again while the price is still out of bounds");
    }

    function test_RevertWhen_PriceInsideTheBounds() public {
        vm.expectPartialRevert(MortisePauseGuard.NotTripped.selector);
        guard.trip(vault, 0);
        assertFalse(GATE.isPaused(vault), "not paused");
    }

    function test_RevertWhen_TheFeedIsStale() public {
        _setTrip(1_000_000e18, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(abi.encodeWithSelector(MortisePauseGuard.NotTripped.selector, 0));
        guard.trip(vault, 0);
        assertFalse(GATE.isPaused(vault), "a quiet feed never trips");
        vm.prank(watcher);
        guard.pause(vault);
        assertTrue(GATE.isPaused(vault), "a watcher still can");
    }

    function test_RevertWhen_GuardIsNotThePauser() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setPauser, (makeAddr("other pauser"))));
        _rootBatch(s);
        vm.prank(watcher);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotPauser.selector, address(guard)));
        guard.pause(vault);
    }

    function test_RevertWhen_BadTrips() public {
        MortisePauseGuard.Trip[] memory trips = new MortisePauseGuard.Trip[](1);
        trips[0] = MortisePauseGuard.Trip(Feed(ETH_USD, 1 days, address(0)), 2000e18, 1000e18);
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortisePauseGuard.BadTrip.selector, 0));
        guard.setTrips(trips);

        trips = new MortisePauseGuard.Trip[](9);
        vm.prank(vault);
        vm.expectRevert(MortisePauseGuard.TooManyTrips.selector);
        guard.setTrips(trips);
    }
}
