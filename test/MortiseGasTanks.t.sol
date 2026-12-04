// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib, ModeCode} from "erc7579/lib/ModeLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_HOOK} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {MortiseGasTanks, MortiseGasTank} from "../src/MortiseGasTanks.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";
import {Roots} from "./Roots.sol";

/// @notice Gas tanks on a Robinhood Chain fork, against the real EntryPoint, Safe and Safe7579: an ECDSA vault
/// from the old factory and a vault born with the quantum lock, each paying gas from its own tank.
contract MortiseGasTanksTest is QuantumLockBase {
    uint128 internal constant PER_OP = 0.01 ether;
    uint128 internal constant DAILY = 0.05 ether;

    MortiseGasTanks internal tanks;
    MortiseTimelock internal oldTimelock;
    address internal ecdsaVault;
    MortiseGasTank internal tank;
    uint32 internal today;

    function setUp() public override {
        super.setUp();
        MortiseSigner oldSigner = new MortiseSigner(address(oldValidator));
        oldTimelock =
            new MortiseTimelock(address(gate), address(oldValidator), address(subVaults), address(oldSigner));
        tanks = new MortiseGasTanks(
            address(gate), address(oldValidator), address(lock), address(oldTimelock), address(timelock)
        );
        ecdsaVault = oldFactory.createVault(Roots.ecdsa(root), 7);
        vm.deal(ecdsaVault, 1 ether);
        tank = MortiseGasTank(payable(tanks.createTank(ecdsaVault)));
        _fill(address(tank), 1 ether);
        today = uint32(block.timestamp / 1 days);
        // Before paymaster-only mode, the vault pays for its own setup.
        _ecdsaSelfPaid(_single(address(tanks), abi.encodeCall(MortiseGasTanks.setLimits, (PER_OP, DAILY))));
    }

    /*//////////////////////////////////////////////////////////////
                                 PAYING
    //////////////////////////////////////////////////////////////*/

    function test_TankPaysTheVaultsOp() public {
        address agent = makeAddr("agent");
        uint256 vaultEth = ecdsaVault.balance;
        uint256 tankEth = tank.balance();
        _tankRuns(ecdsaVault, _setAgent(agent), today);
        assertTrue(gate.isAgent(ecdsaVault, agent));
        assertEq(ecdsaVault.balance, vaultEth, "the vault paid gas");
        assertLt(tank.balance(), tankEth, "the tank did not pay");
        MortiseGasTanks.Tank memory t = tanks.tankOf(ecdsaVault);
        assertEq(t.day, today);
        assertEq(t.spent, _maxCost(_tankOp(ecdsaVault, _setAgent(agent), today)), "spent counts the op's max cost");
    }

    function test_PaysUnderPaymasterOnlyAndTimelock() public {
        _ecdsaSelfPaid(_single(address(oldValidator), abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (true))));
        _tankRuns(ecdsaVault, _installOldTimelock(new address[](0)), today);
        assertEq(IERC7579Account(ecdsaVault).isModuleInstalled(MODULE_TYPE_HOOK, address(oldTimelock), ""), true);
        // An op that tightens the vault runs at once, paid by the tank.
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.pause, (ecdsaVault))), today);
        assertTrue(gate.isPaused(ecdsaVault));
    }

    function test_RefusesAnotherVaultsOp() public {
        address other = oldFactory.createVault(Roots.ecdsa(root), 8);
        PackedUserOperation memory op = _opWith(other, address(oldValidator), _setAgent(makeAddr("a")));
        op.accountGasLimits = bytes32((uint256(400_000) << 128) | uint256(300_000));
        op.paymasterAndData = abi.encodePacked(address(tank), uint128(150_000), uint128(0), today);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, _aa33(abi.encodeWithSelector(MortiseGasTank.NotVault.selector, other)));
    }

    function test_RefusesOverPerOpCap() public {
        PackedUserOperation memory op = _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today);
        op.accountGasLimits = bytes32((uint256(5_000_000) << 128) | uint256(5_000_000));
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        uint256 cost = _maxCost(op);
        assertGt(cost, PER_OP);
        _handle(op, _aa33(abi.encodeWithSelector(MortiseGasTanks.OverOpCap.selector, cost, PER_OP)));
    }

    function test_DailyCapAndNextDay() public {
        PackedUserOperation memory first = _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today);
        uint256 cost = _maxCost(first);
        uint256 fits = DAILY / cost;
        for (uint256 i; i < fits; ++i) {
            _tankRuns(ecdsaVault, _setAgent(makeAddr(vm.toString(i))), today);
        }
        uint256 spent = tanks.tankOf(ecdsaVault).spent;
        assertEq(spent, fits * cost);
        PackedUserOperation memory over = _tankOp(ecdsaVault, _setAgent(makeAddr("over")), today);
        _handle(over, _aa33(abi.encodeWithSelector(MortiseGasTanks.OverDailyCap.selector, spent + cost, DAILY)));

        // A new day starts from zero.
        vm.warp((uint256(today) + 1) * 1 days + 60);
        _tankRuns(ecdsaVault, _setAgent(makeAddr("tomorrow")), today + 1);
        assertEq(tanks.tankOf(ecdsaVault).spent, cost);
        assertEq(tanks.tankOf(ecdsaVault).day, today + 1);
    }

    function test_DayIsEnforcedByTheEntryPoint() public {
        // Yesterday's or tomorrow's day is outside the op's valid window.
        _handle(_tankOp(ecdsaVault, _setAgent(makeAddr("a")), today - 1), _aa32());
        _handle(_tankOp(ecdsaVault, _setAgent(makeAddr("a")), today + 1), _aa32());
    }

    function test_StaleDayRefused() public {
        _tankRuns(ecdsaVault, _setAgent(makeAddr("a")), today);
        vm.prank(address(tank));
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.StaleDay.selector, today - 1, today));
        tanks.charge(ecdsaVault, today - 1, 1, false);
    }

    function test_OnlyTheTankCharges() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NotTank.selector, address(this)));
        tanks.charge(ecdsaVault, today, 1, false);
        PackedUserOperation memory op = _tankOp(ecdsaVault, "", today);
        vm.expectRevert(MortiseGasTank.NotEntryPoint.selector);
        tank.validatePaymasterUserOp(op, bytes32(0), 1);
    }

    function test_RefusesMalformedPaymasterDataAndDeploys() public {
        PackedUserOperation memory op = _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today);
        op.paymasterAndData = abi.encodePacked(address(tank), uint128(150_000), uint128(0), today, uint8(1));
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, _aa33(abi.encodeWithSelector(MortiseGasTank.BadPaymasterData.selector)));

        op = _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today);
        vm.prank(address(ENTRY_POINT));
        op.initCode = hex"01";
        vm.expectRevert(MortiseGasTank.NoDeploy.selector);
        tank.validatePaymasterUserOp(op, bytes32(0), 1);
    }

    function test_NoPostOpAndEmptyContext() public {
        vm.expectRevert(MortiseGasTank.NoPostOp.selector);
        tank.postOp(IPaymaster.PostOpMode.opSucceeded, "", 0, 0);
        PackedUserOperation memory op = _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today);
        vm.prank(address(ENTRY_POINT));
        (bytes memory context, uint256 data) = tank.validatePaymasterUserOp(op, bytes32(0), 1);
        assertEq(context.length, 0);
        assertEq(data & ((1 << 160) - 1), 0, "no signature failure, no aggregator");
        assertEq(uint48(data >> 160), uint48(today) * 1 days + 1 days - 1);
        assertEq(uint48(data >> 208), uint48(today) * 1 days);
    }

    function test_CreateTankOnceAtTheComputedAddress() public {
        address v = makeAddr("v");
        address expected = tanks.tankAddress(v);
        assertEq(tanks.createTank(v), expected);
        assertGt(expected.code.length, 0);
        assertEq(MortiseGasTank(payable(expected)).VAULT(), v);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.TankExists.selector, v));
        tanks.createTank(v);
        vm.expectRevert(MortiseGasTanks.ZeroAddress.selector);
        tanks.createTank(address(0));
    }

    function test_EthSentToTheTankIsDeposited() public {
        uint256 before = tank.balance();
        _fill(address(tank), 0.3 ether);
        assertEq(tank.balance(), before + 0.3 ether);
        assertEq(ENTRY_POINT.balanceOf(address(tank)), tank.balance());
        assertEq(address(tank).balance, 0, "ETH stays in the EntryPoint");
    }

    /*//////////////////////////////////////////////////////////////
                                 FREEZE
    //////////////////////////////////////////////////////////////*/

    function test_FreezeRules() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NotAllowed.selector, stranger));
        tanks.freeze(ecdsaVault);

        // The vault's pauser.
        address pauserAddr = makeAddr("pauser");
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.setPauser, (pauserAddr))), today);
        vm.prank(pauserAddr);
        tanks.freeze(ecdsaVault);
        assertTrue(tanks.tankOf(ecdsaVault).frozen);
    }

    function test_GuardianFreezes() public {
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        _tankRuns(
            ecdsaVault,
            _single(address(oldValidator), abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 1, 7 days))),
            today
        );
        vm.prank(guardian);
        tanks.freeze(ecdsaVault);
        assertTrue(tanks.tankOf(ecdsaVault).frozen);
    }

    function test_AnyoneFreezesWhilePaused() public {
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.pause, (ecdsaVault))), today);
        assertTrue(tanks.isHalted(ecdsaVault));
        vm.prank(makeAddr("anyone"));
        tanks.freeze(ecdsaVault);
        assertTrue(tanks.tankOf(ecdsaVault).frozen);
    }

    function test_FrozenTankPaysOnlyTheWayBack() public {
        vm.prank(ecdsaVault);
        tanks.freeze(ecdsaVault);
        _handle(
            _tankOp(ecdsaVault, _setAgent(makeAddr("a")), today),
            _aa33(abi.encodeWithSelector(MortiseGasTanks.TankFrozen.selector, ecdsaVault))
        );
        // A batch holding the way back is not the way back.
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(address(tanks), 0, abi.encodeCall(MortiseGasTanks.unfreeze, ()));
        _handle(
            _tankOp(ecdsaVault, _batch(calls), today),
            _aa33(abi.encodeWithSelector(MortiseGasTanks.TankFrozen.selector, ecdsaVault))
        );
        // Lifting the freeze is paid, and then the tank pays again.
        _tankRuns(ecdsaVault, _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ())), today);
        assertFalse(tanks.tankOf(ecdsaVault).frozen);
        _tankRuns(ecdsaVault, _setAgent(makeAddr("a")), today);
    }

    function test_UnfreezeWaitsForTheGate() public {
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.pause, (ecdsaVault))), today);
        tanks.freeze(ecdsaVault);
        vm.prank(ecdsaVault);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.StillHalted.selector, ecdsaVault));
        tanks.unfreeze();
        // Unpausing is on the way back, so a frozen tank pays for it.
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.unpause, ())), today);
        _tankRuns(ecdsaVault, _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ())), today);
        assertFalse(tanks.tankOf(ecdsaVault).frozen);
    }

    function test_WayBackStaysWithinTheCaps() public {
        vm.prank(ecdsaVault);
        tanks.freeze(ecdsaVault);
        _ecdsaSelfPaid(_single(address(tanks), abi.encodeCall(MortiseGasTanks.setLimits, (PER_OP, 0))));
        PackedUserOperation memory op =
            _tankOp(ecdsaVault, _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ())), today);
        _handle(op, _aa33(abi.encodeWithSelector(MortiseGasTanks.OverDailyCap.selector, _maxCost(op), 0)));
    }

    function test_WayBackShapes() public {
        vm.prank(ecdsaVault);
        tanks.freeze(ecdsaVault);
        bytes memory frozen = _aa33(abi.encodeWithSelector(MortiseGasTanks.TankFrozen.selector, ecdsaVault));
        // With value, to another target, with extra bytes, or another selector: not the way back.
        bytes memory unfreeze = abi.encodeCall(MortiseGasTanks.unfreeze, ());
        _handle(_tankOp(ecdsaVault, _exec(address(tanks), 1, unfreeze), today), frozen);
        _handle(_tankOp(ecdsaVault, _exec(address(gate), 0, unfreeze), today), frozen);
        _handle(_tankOp(ecdsaVault, _exec(address(tanks), 0, bytes.concat(unfreeze, hex"00")), today), frozen);
        _handle(
            _tankOp(ecdsaVault, _exec(address(oldTimelock), 0, abi.encodeCall(MortiseTimelock.setDelay, (1 days))), today),
            frozen
        );
        // A non-zero exec type (try) is not the way back either.
        bytes memory tryMode = abi.encodeCall(
            IERC7579Account.execute,
            (ModeCode.wrap(bytes32(uint256(1) << 240)), ExecutionLib.encodeSingle(address(tanks), 0, unfreeze))
        );
        _handle(_tankOp(ecdsaVault, tryMode, today), frozen);
        // Recovery cancels, new guardians, timelock schedules and emptying the tank are.
        _tankRuns(ecdsaVault, _exec(address(oldValidator), 0, abi.encodeCall(MortiseRootValidator.cancelRecovery, ())), today);
        address[] memory none = new address[](0);
        _tankRuns(
            ecdsaVault,
            _exec(address(oldValidator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (none, 0, 0))),
            today
        );
        _tankRuns(
            ecdsaVault, _exec(address(oldTimelock), 0, abi.encodeCall(MortiseTimelock.schedule, (bytes("x")))), today
        );
        uint256 vaultEth = ecdsaVault.balance;
        _tankRuns(ecdsaVault, _exec(address(tank), 0, abi.encodeCall(MortiseGasTank.transfer, (ecdsaVault, 0.1 ether))), today);
        assertEq(ecdsaVault.balance, vaultEth + 0.1 ether);
    }

    function test_GuardianOrPauserEmptiesTheTank() public {
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        _tankRuns(
            ecdsaVault,
            _single(address(oldValidator), abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 1, 7 days))),
            today
        );
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NotAllowed.selector, stranger));
        tanks.emptyTank(ecdsaVault);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTank.NotTanks.selector, address(this)));
        tank.returnToVault();

        uint256 inTank = tank.balance();
        uint256 vaultEth = ecdsaVault.balance;
        vm.prank(guardian);
        tanks.emptyTank(ecdsaVault);
        assertEq(tank.balance(), 0);
        assertEq(ecdsaVault.balance, vaultEth + inTank, "all of it went to the vault");
        assertTrue(tanks.tankOf(ecdsaVault).frozen);

        // While the vault is paused, anyone can empty it, the owner's wallet included.
        _fill(address(tank), 0.2 ether);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NotAllowed.selector, stranger));
        tanks.emptyTank(ecdsaVault);
        vm.prank(ecdsaVault);
        gate.pause(ecdsaVault);
        vm.prank(stranger);
        tanks.emptyTank(ecdsaVault);
        assertEq(tank.balance(), 0);

        address noTank = makeAddr("noTank");
        vm.prank(noTank);
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NoTank.selector, noTank));
        tanks.emptyTank(noTank);
    }

    /// @dev Found in review: a frozen tank still pays the way back up to the daily cap, every day, and a key holder
    /// acting as bundler keeps the fees. Emptying the tank ends it.
    function test_EmptyingEndsWhatAKeyHolderCanStillSpend() public {
        address pauserAddr = makeAddr("pauser");
        _tankRuns(ecdsaVault, _single(address(gate), abi.encodeCall(MortiseGate.setPauser, (pauserAddr))), today);
        vm.prank(pauserAddr);
        tanks.freeze(ecdsaVault);
        bytes memory burn = _exec(address(oldTimelock), 0, abi.encodeCall(MortiseTimelock.cancel, (bytes32(uint256(1)))));
        _tankRuns(ecdsaVault, burn, today);
        vm.prank(pauserAddr);
        tanks.emptyTank(ecdsaVault);
        _handle(
            _tankOp(ecdsaVault, burn, today),
            abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA31 paymaster deposit too low")
        );
    }

    /*//////////////////////////////////////////////////////////////
                        QUANTUM LOCK VAULT
    //////////////////////////////////////////////////////////////*/

    function test_QuantumVaultStopsWhileRecoveryPending() public {
        MortiseGasTank qtank = MortiseGasTank(payable(tanks.createTank(vault)));
        _fill(address(qtank), 1 ether);
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        _rootRuns(vault, _single(address(tanks), abi.encodeCall(MortiseGasTanks.setLimits, (PER_OP, DAILY))), "owner", 0, 0);
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            1
        );
        // The tank pays a hybrid-signed root op of the locked vault.
        uint256 before = qtank.balance();
        _quantumTankRuns(vault, address(qtank), _setAgent(makeAddr("a")), 0, 2, "");
        assertLt(qtank.balance(), before);

        // A guardian's approval stops the tank at once, with no freeze call.
        vm.prank(guardian);
        lock.approveRecovery(vault, _lockRoot(makeAddr("new"), "recovered"));
        assertTrue(tanks.isHalted(vault));
        _quantumTankRuns(
            vault,
            address(qtank),
            _setAgent(makeAddr("b")),
            0,
            3,
            _aa33(abi.encodeWithSelector(MortiseGasTanks.TankFrozen.selector, vault))
        );
        // The owner's cancel is on the way back and is paid.
        _quantumTankRuns(
            vault, address(qtank), _single(address(lock), abi.encodeCall(MortiseQuantumLock.cancelRecovery, ())), 0, 3, ""
        );
        assertFalse(tanks.isHalted(vault));
        _quantumTankRuns(vault, address(qtank), _setAgent(makeAddr("c")), 0, 4, "");

        // Found in review: one guardian approving again and again would stop the tank for good; replacing the
        // guardians is on the way back, and it voids the approval.
        vm.prank(guardian);
        lock.approveRecovery(vault, _lockRoot(makeAddr("new"), "recovered"));
        address[] memory others = new address[](1);
        others[0] = makeAddr("other guardian");
        _quantumTankRuns(
            vault,
            address(qtank),
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (others, 1, 7 days))),
            0,
            5,
            ""
        );
        assertFalse(tanks.isHalted(vault));
        assertFalse(lock.isTainted(vault), "tank-paid operations do not mark the vault");
    }

    /*//////////////////////////////////////////////////////////////
                               WITHDRAWALS
    //////////////////////////////////////////////////////////////*/

    function test_WithdrawToTheVaultWithoutTimelock() public {
        uint256 vaultEth = ecdsaVault.balance;
        _tankRuns(ecdsaVault, _single(address(tank), abi.encodeCall(MortiseGasTank.transfer, (ecdsaVault, 0.2 ether))), today);
        assertEq(ecdsaVault.balance, vaultEth + 0.2 ether);

        address elsewhere = makeAddr("elsewhere");
        _runsButFails(
            _tankOp(ecdsaVault, _single(address(tank), abi.encodeCall(MortiseGasTank.transfer, (elsewhere, 1))), today)
        );
        assertEq(elsewhere.balance, 0);

        vm.expectRevert(abi.encodeWithSelector(MortiseGasTank.NotVault.selector, address(this)));
        tank.transfer(address(this), 1);
    }

    function test_WithdrawUnderTimelock() public {
        address wallet = makeAddr("wallet");
        address[] memory destinations = new address[](1);
        destinations[0] = wallet;
        _ecdsaSelfPaid(_single(address(oldValidator), abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (true))));
        _tankRuns(ecdsaVault, _installOldTimelock(destinations), today);

        // To a registered destination: at once.
        _tankRuns(ecdsaVault, _single(address(tank), abi.encodeCall(MortiseGasTank.transfer, (wallet, 0.1 ether))), today);
        assertEq(wallet.balance, 0.1 ether);

        // To the vault itself, or changing the limits: refused until scheduled.
        uint256 vaultEth = ecdsaVault.balance;
        bytes memory toVault = _single(address(tank), abi.encodeCall(MortiseGasTank.transfer, (ecdsaVault, 0.1 ether)));
        _runsButFails(_tankOp(ecdsaVault, toVault, today));
        assertEq(ecdsaVault.balance, vaultEth);
        bytes memory raise = _single(address(tanks), abi.encodeCall(MortiseGasTanks.setLimits, (1 ether, 1 ether)));
        _runsButFails(_tankOp(ecdsaVault, raise, today));
        assertEq(tanks.tankOf(ecdsaVault).dailyCap, DAILY);

        // Scheduled, the raise runs after the delay.
        _tankRuns(ecdsaVault, _single(address(oldTimelock), abi.encodeCall(MortiseTimelock.schedule, (raise))), today);
        vm.warp(block.timestamp + 1 days + 1);
        uint32 later = uint32(block.timestamp / 1 days);
        _tankRuns(ecdsaVault, raise, later);
        assertEq(tanks.tankOf(ecdsaVault).dailyCap, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fill(address to, uint256 amount) internal {
        vm.deal(address(this), address(this).balance + amount);
        (bool ok,) = to.call{value: amount}("");
        assertTrue(ok, "fill failed");
    }

    function _installOldTimelock(address[] memory destinations) internal view returns (bytes memory) {
        return _single(
            ecdsaVault,
            abi.encodeCall(
                IERC7579Account.installModule,
                (MODULE_TYPE_HOOK, address(oldTimelock), abi.encode(uint32(1 days), destinations))
            )
        );
    }

    function _exec(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, value, data))
        );
    }

    function _tankOp(address v, bytes memory callData, uint32 day) internal view returns (PackedUserOperation memory op) {
        op = _opWith(v, address(oldValidator), callData);
        op.accountGasLimits = bytes32((uint256(400_000) << 128) | uint256(300_000));
        op.paymasterAndData = abi.encodePacked(tanks.tankOf(v).tank, uint128(150_000), uint128(0), day);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
    }

    function _tankRuns(address v, bytes memory callData, uint32 day) internal {
        _handle(_tankOp(v, callData, day), "");
    }

    function _quantumTankRuns(
        address v,
        address t,
        bytes memory callData,
        uint256 q0,
        uint256 q1,
        bytes memory expectedRevert
    ) internal {
        PackedUserOperation memory op = _op(v, callData);
        op.accountGasLimits = bytes32((uint256(1_500_000) << 128) | uint256(300_000));
        op.paymasterAndData = abi.encodePacked(t, uint128(150_000), uint128(0), today);
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign("owner", q0, q1, abi.encodePacked(h)), _sign(rootPk, ECDSA.toEthSignedMessageHash(h)));
        _handle(op, expectedRevert);
    }

    /// @dev The vault pays its own gas: only before paymaster-only mode.
    function _ecdsaSelfPaid(bytes memory callData) internal {
        PackedUserOperation memory op = _opWith(ecdsaVault, address(oldValidator), callData);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, "");
    }

    /// @dev The op is included and paid, but its call reverts, e.g. refused by the timelock.
    function _runsButFails(PackedUserOperation memory op) internal {
        vm.recordLogs();
        _handle(op, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = IEntryPoint.UserOperationEvent.selector;
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == topic) {
                (, bool success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                assertFalse(success, "the op's call succeeded");
                seen = true;
            }
        }
        assertTrue(seen, "no UserOperationEvent");
    }

    function _maxCost(PackedUserOperation memory op) internal pure returns (uint256) {
        uint256 limits = uint256(op.accountGasLimits);
        uint256 gas = (limits >> 128) + uint128(limits) + op.preVerificationGas + 150_000;
        return gas * uint128(uint256(op.gasFees));
    }

    function _aa32() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA32 paymaster expired or not due");
    }

    function _aa33(bytes memory inner) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOpWithRevert.selector, 0, "AA33 reverted", inner);
    }
}
