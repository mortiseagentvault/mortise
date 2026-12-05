// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {MortiseGasTanks} from "../src/MortiseGasTanks.sol";
import {MortiseExitTanks, MortiseExitTank} from "../src/MortiseExitTanks.sol";

/// @notice Symbolic proofs with Halmos for MortiseExitTanks and MortiseExitTank. The charge properties hold from any
/// state a tank's day and spending can be in; the call properties hold for every value of the arguments, with one
/// registered destination.
contract MortiseHalmosExitTankTest is Test {
    address internal constant GATE = address(0x1001);
    address internal constant SUB_VAULTS = address(0x1002);
    address internal constant ROOT_VALIDATOR = address(0x1003);
    address internal constant QUANTUM_LOCK = address(0x1004);
    address internal constant TIMELOCK = address(0x1005);
    address internal constant QUANTUM_TIMELOCK = address(0x1006);
    address internal constant GAS_TANKS = address(0x1007);
    address internal constant PAUSE_GUARD = address(0x1008);
    address internal constant VAULT = address(0x3003);
    address internal constant DEST = address(0x5005);

    MortiseExitTanks internal tanks;
    MortiseExitTank internal tank;

    function setUp() public {
        tanks = new MortiseExitTanks(
            GATE, SUB_VAULTS, ROOT_VALIDATOR, QUANTUM_LOCK, TIMELOCK, QUANTUM_TIMELOCK, GAS_TANKS, PAUSE_GUARD
        );
        tank = MortiseExitTank(payable(tanks.createTank(VAULT)));
        // _isDestination is slot 1, keyed by destination, then vault.
        vm.store(
            address(tanks), keccak256(abi.encode(VAULT, keccak256(abi.encode(DEST, uint256(1))))), bytes32(uint256(1))
        );
        assert(tanks.isDestination(VAULT, DEST));
    }

    function _single(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, value, data))
        );
    }

    /// @dev A target that is none of the contracts the tank treats apart.
    function _plain(address target) internal pure returns (bool) {
        return target != GATE && target != SUB_VAULTS && target != ROOT_VALIDATOR && target != QUANTUM_LOCK
            && target != TIMELOCK && target != QUANTUM_TIMELOCK && target != GAS_TANKS && target != PAUSE_GUARD
            && target != VAULT && target != 0x7579d6Dd6F1e9F57729a59049174ed6Fd7fC0003;
    }

    /*//////////////////////////////////////////////////////////////
                                 CHARGE
    //////////////////////////////////////////////////////////////*/

    /// @notice From any day and spending, a charge succeeds exactly when it fits both caps and its day is not
    /// earlier, and then it counts the cost against the day named.
    function check_chargeFitsTheCaps(
        uint128 perOp,
        uint128 daily,
        uint32 day0,
        uint128 spent0,
        uint32 day,
        uint256 maxCost
    ) public {
        vm.prank(VAULT);
        tanks.setLimits(perOp, daily);
        bytes32 base = keccak256(abi.encode(VAULT, uint256(0)));
        // Slot 0 of the struct: tank (20 bytes), then day; slot 1: spent, then dailyCap.
        vm.store(address(tanks), base, bytes32((uint256(day0) << 160) | uint256(uint160(address(tank)))));
        vm.store(address(tanks), bytes32(uint256(base) + 1), bytes32((uint256(daily) << 128) | uint256(spent0)));
        MortiseExitTanks.Tank memory before = tanks.tankOf(VAULT);
        assert(before.day == day0 && before.spent == spent0 && before.dailyCap == daily && before.perOpCap == perOp);

        // maxCost is checked against perOp, a uint128, before it is added, so the sum cannot overflow.
        uint256 expected = maxCost <= perOp ? (day == day0 ? uint256(spent0) : 0) + maxCost : 0;
        bool fits = maxCost <= perOp && day >= day0 && expected <= daily;
        vm.prank(address(tank));
        (bool ok,) = address(tanks).call(abi.encodeCall(MortiseExitTanks.charge, (VAULT, day, maxCost)));
        assert(ok == fits);
        if (ok) {
            MortiseExitTanks.Tank memory t = tanks.tankOf(VAULT);
            assert(t.day == day && t.spent == expected && t.spent <= daily);
        }
    }

    /// @notice Only the vault's own exit tank charges.
    function check_onlyTheTankCharges(address caller, uint32 day, uint256 maxCost) public {
        vm.assume(caller != address(tank));
        vm.prank(caller);
        (bool ok,) = address(tanks).call(abi.encodeCall(MortiseExitTanks.charge, (VAULT, day, maxCost)));
        assert(!ok);
    }

    /// @notice A caller sets only its own limits, and only the vault takes ETH out of its tank.
    function check_onlyTheVaultSetsItsLimitsAndWithdraws(address caller, uint128 perOp, uint128 daily, uint256 amount)
        public
    {
        vm.assume(caller != VAULT);
        MortiseExitTanks.Tank memory before = tanks.tankOf(VAULT);
        vm.prank(caller);
        tanks.setLimits(perOp, daily);
        MortiseExitTanks.Tank memory t = tanks.tankOf(VAULT);
        assert(t.perOpCap == before.perOpCap && t.dailyCap == before.dailyCap);
        vm.prank(caller);
        (bool ok,) = address(tank).call(abi.encodeCall(MortiseExitTank.withdraw, (amount)));
        assert(!ok);
    }

    /*//////////////////////////////////////////////////////////////
                                 CALLS
    //////////////////////////////////////////////////////////////*/

    /// @notice ETH goes out only to a registered destination.
    function check_ethOnlyToTheDestination(address to, uint256 value) public view {
        assert(tank.isExit(_single(to, value, "")) == (to == DEST));
    }

    /// @notice A token goes out only to a registered destination, without ETH.
    function check_tokenOnlyToTheDestination(address token, uint256 value, uint256 to, uint256 amount) public view {
        vm.assume(_plain(token));
        bytes memory data = abi.encodePacked(bytes4(0xa9059cbb), to, amount);
        assert(tank.isExit(_single(token, value, data)) == (value == 0 && to == uint256(uint160(DEST))));
    }

    /// @notice An ERC-721 goes out only from the vault to a registered destination.
    function check_nftOnlyFromTheVaultToTheDestination(address nft, uint256 from, uint256 to, uint256 id) public view {
        vm.assume(_plain(nft));
        bytes memory data = abi.encodePacked(bytes4(0x23b872dd), from, to, id);
        assert(tank.isExit(_single(nft, 0, data)) == (from == uint256(uint160(VAULT)) && to == uint256(uint160(DEST))));
    }

    /// @notice The Gate pays only for pausing this vault, never another.
    function check_pauseOnlyThisVault(uint256 v) public view {
        bytes memory data = abi.encodePacked(MortiseGate.pause.selector, v);
        assert(tank.isExit(_single(GATE, 0, data)) == (v == uint256(uint160(VAULT))));
    }

    /// @notice An agent can only be cut off, and only the pauser can only be removed.
    function check_agentOffAndPauserRemovedOnly(uint256 agent, uint256 until, uint256 pauser) public view {
        bytes memory setAgent = abi.encodePacked(MortiseGate.setAgent.selector, agent, until);
        assert(tank.isExit(_single(GATE, 0, setAgent)) == (until == 0));
        bytes memory setPauser = abi.encodePacked(MortiseGate.setPauser.selector, pauser);
        assert(tank.isExit(_single(GATE, 0, setPauser)) == (pauser == 0));
    }

    /// @notice A watcher can only be removed, never added.
    function check_watcherOnlyRemoved(uint256 wallet, uint256 allowed) public view {
        bytes memory data = abi.encodePacked(MortisePauseGuard.setWatcher.selector, wallet, allowed);
        assert(tank.isExit(_single(PAUSE_GUARD, 0, data)) == (wallet >> 160 == 0 && allowed == 0));
    }

    /// @notice Nothing but a plain withdrawal carries ETH.
    function check_noEthWithACall(uint256 value) public view {
        vm.assume(value != 0);
        assert(!tank.isExit(_single(GATE, value, abi.encodeCall(MortiseGate.unpause, ()))));
        assert(!tank.isExit(_single(GAS_TANKS, value, abi.encodeCall(MortiseGasTanks.unfreeze, ()))));
        assert(!tank.isExit(_single(QUANTUM_TIMELOCK, value, abi.encodeCall(MortiseTimelock.cancelAll, ()))));
        assert(!tank.isExit(_single(QUANTUM_LOCK, value, abi.encodePacked(bytes4(keccak256("cancelRecovery()"))))));
        bytes memory noGuardians = abi.encodePacked(
            bytes4(keccak256("setGuardians(address[],uint256,uint256)")),
            uint256(0x60),
            uint256(0),
            uint256(0),
            uint256(0)
        );
        assert(!tank.isExit(_single(ROOT_VALIDATOR, value, noGuardians)));
    }

    /// @notice Of the guardian calls, only removing every guardian is paid, and only in its canonical encoding, both
    /// on its own and scheduled.
    function check_guardiansOnlyRemoved(uint256 w0, uint256 w1, uint256 w2, uint256 w3) public view {
        bytes memory data =
            abi.encodePacked(bytes4(keccak256("setGuardians(address[],uint256,uint256)")), w0, w1, w2, w3);
        if (tank.isExit(_single(QUANTUM_LOCK, 0, data))) assert(w0 == 0x60 && w1 == 0 && w2 == 0 && w3 == 0);
        if (tank.isExit(_single(ROOT_VALIDATOR, 0, data))) assert(w0 == 0x60 && w1 == 0 && w2 == 0 && w3 == 0);
        bytes memory scheduled = abi.encodeCall(MortiseTimelock.schedule, (_single(QUANTUM_LOCK, 0, data)));
        if (tank.isExit(_single(TIMELOCK, 0, scheduled))) assert(w0 == 0x60 && w1 == 0 && w2 == 0 && w3 == 0);
        assert(
            tank.isExit(
                _single(
                    QUANTUM_LOCK, 0, abi.encodePacked(bytes4(data), uint256(0x60), uint256(0), uint256(0), uint256(0))
                )
            )
        );
    }

    /// @notice A schedule is paid only for an operation that ends a pause or a recovery: never for sending ETH,
    /// whoever receives it, and never for pausing.
    function check_scheduleOnlyEndsAPauseOrARecovery(address to, uint256 value) public view {
        bytes memory send = abi.encodeCall(MortiseTimelock.schedule, (_single(to, value, "")));
        assert(!tank.isExit(_single(QUANTUM_TIMELOCK, 0, send)));
        bytes memory pause = abi.encodeCall(
            MortiseTimelock.schedule,
            (_single(GATE, 0, abi.encodePacked(MortiseGate.pause.selector, uint256(uint160(VAULT)))))
        );
        assert(!tank.isExit(_single(TIMELOCK, 0, pause)));
        bytes memory unpause =
            abi.encodeCall(MortiseTimelock.schedule, (_single(GATE, 0, abi.encodeCall(MortiseGate.unpause, ()))));
        assert(tank.isExit(_single(TIMELOCK, 0, unpause)));
        bytes4 cancelRecovery = bytes4(keccak256("cancelRecovery()"));
        bytes memory cancel =
            abi.encodeCall(MortiseTimelock.schedule, (_single(QUANTUM_LOCK, 0, abi.encodePacked(cancelRecovery))));
        assert(tank.isExit(_single(TIMELOCK, 0, cancel)));
        bytes memory longer = abi.encodeCall(
            MortiseTimelock.schedule, (_single(ROOT_VALIDATOR, 0, abi.encodePacked(cancelRecovery, uint256(0))))
        );
        assert(!tank.isExit(_single(QUANTUM_TIMELOCK, 0, longer)));
    }
}
