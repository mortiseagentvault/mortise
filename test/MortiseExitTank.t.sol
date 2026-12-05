// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA} from "solady/utils/ECDSA.sol";
import {Vm} from "forge-std/Vm.sol";
import {ModeLib, ModeCode} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_HOOK} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {MortiseGasTanks, MortiseGasTank} from "../src/MortiseGasTanks.sol";
import {MortiseExitTanks, MortiseExitTank} from "../src/MortiseExitTanks.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";

interface IWeth {
    function deposit() external payable;
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @notice The owner's exit during a pause, on a Robinhood Chain fork, against the live Gate, quantum lock, quantum
/// factory, timelocks, sub-vault manager, pause guard and gas tanks: a vault born locked, in paymaster-only mode with
/// the timelock, paying gas from its own gas tank, first without and then with an exit tank.
contract MortiseExitTankForkTest is QuantumLockBase {
    address internal constant LIVE_GATE = 0x5713DF62cFa2dACe935fc207543817dd6348b567;
    address internal constant LIVE_LOCK = 0x5fB0b325d51849ddDA549f4FE893581a30ce1664;
    address internal constant LIVE_QUANTUM_FACTORY = 0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A;
    address internal constant LIVE_QUANTUM_TIMELOCK = 0x033cb237C9884E61f8629Ec1CB20a53A4Bf51993;
    address internal constant LIVE_PAUSE_GUARD = 0x0a880ce9c5D521AC35Dd7215238a84EB715e8eb0;
    address internal constant LIVE_GAS_TANKS = 0xDE7e58b3a3e28Cb52b89430a568E4f374DBF273A;
    address internal constant LIVE_ROOT_VALIDATOR = 0xD10b7D017C00f078F4b39c348Ba50Af9422FC6cC;
    address internal constant LIVE_TIMELOCK = 0x45d02022232D78AA78716B837DDD63fb57Af40Be;
    address internal constant LIVE_SUB_VAULTS = 0x7d42FD334B2e342234eb47c0Caf4b3012260F81b;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    uint128 internal constant PER_OP = 0.01 ether;
    uint128 internal constant DAILY = 0.2 ether;
    uint32 internal constant DELAY = 1 days;

    MortiseGasTanks internal tanks;
    MortisePauseGuard internal guard;
    MortiseGasTank internal tank;
    MortiseExitTanks internal exitTanks;
    MortiseExitTank internal exitTank;
    address internal safeWallet;
    address internal watcher;
    // The next HSS leaf of the owner key: q0 * 1024 + q1.
    uint256 internal nextLeaf;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _loadQuantumKeys();
        gate = MortiseGate(LIVE_GATE);
        lock = MortiseQuantumLock(LIVE_LOCK);
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        subVaults = MortiseSubVaults(lock.SUB_VAULTS());
        factory = MortiseFactory(LIVE_QUANTUM_FACTORY);
        tanks = MortiseGasTanks(LIVE_GAS_TANKS);
        guard = MortisePauseGuard(LIVE_PAUSE_GUARD);
        assertEq(address(timelock), LIVE_QUANTUM_TIMELOCK, "lock wired to the live quantum timelock");
        assertEq(tanks.QUANTUM_LOCK(), LIVE_LOCK, "tanks wired to the live lock");
        assertEq(tanks.QUANTUM_TIMELOCK(), LIVE_QUANTUM_TIMELOCK, "tanks wired to the live quantum timelock");
        assertEq(tanks.GATE(), LIVE_GATE, "tanks wired to the live Gate");
        assertEq(guard.GATE(), LIVE_GATE, "guard wired to the live Gate");
        assertEq(address(subVaults), LIVE_SUB_VAULTS, "lock wired to the live sub-vault manager");
        assertEq(tanks.TIMELOCK(), LIVE_TIMELOCK, "tanks wired to the live timelock");
        assertEq(tanks.ROOT_VALIDATOR(), LIVE_ROOT_VALIDATOR, "tanks wired to the live root validator");
        exitTanks = new MortiseExitTanks(
            LIVE_GATE,
            LIVE_SUB_VAULTS,
            LIVE_ROOT_VALIDATOR,
            LIVE_LOCK,
            LIVE_TIMELOCK,
            LIVE_QUANTUM_TIMELOCK,
            LIVE_GAS_TANKS,
            LIVE_PAUSE_GUARD
        );

        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        safeWallet = makeAddr("safe wallet");
        watcher = makeAddr("watcher");
        vault = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("mortise exit tank test")));
        vm.deal(vault, 10 ether);
        tank = MortiseGasTank(payable(tanks.createTank(vault)));
        _fill(address(tank), 1 ether);
        exitTank = MortiseExitTank(payable(exitTanks.createTank(vault)));
        _fill(address(exitTank), 1 ether);

        // Before paymaster-only mode the vault pays for its own setup: both tanks' limits, a watcher through the
        // pause guard, and paymaster-only mode.
        Execution[] memory setup = new Execution[](5);
        setup[0] = Execution(address(tanks), 0, abi.encodeCall(MortiseGasTanks.setLimits, (PER_OP, DAILY)));
        setup[1] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setPauser, (LIVE_PAUSE_GUARD)));
        setup[2] = Execution(LIVE_PAUSE_GUARD, 0, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, true)));
        setup[3] = Execution(LIVE_LOCK, 0, abi.encodeCall(MortiseQuantumLock.setPaymasterOnly, (true)));
        setup[4] = Execution(address(exitTanks), 0, abi.encodeCall(MortiseExitTanks.setLimits, (PER_OP, DAILY)));
        _rootRunsBatch(vault, setup, "owner", 0, nextLeaf++);
        // The timelock, with the owner's own wallet as the registered destination, paid by the tank.
        address[] memory destinations = new address[](1);
        destinations[0] = safeWallet;
        _paid(
            "install the timelock",
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.installModule,
                    (MODULE_TYPE_HOOK, address(timelock), abi.encode(DELAY, destinations))
                )
            )
        );
        assertTrue(lock.isPaymasterOnly(vault));
        assertTrue(timelock.isDestination(vault, safeWallet));
        assertEq(timelock.delayOf(vault), DELAY);
        // Anyone copies the registered destination to the exit tanks.
        vm.prank(makeAddr("anyone"));
        exitTanks.syncDestination(vault, safeWallet);
        assertTrue(exitTanks.isDestination(vault, safeWallet));
    }

    /*//////////////////////////////////////////////////////////////
                    R1: A PAUSE STRANDS THE TANK'S EXIT
    //////////////////////////////////////////////////////////////*/

    /// @dev The owner pauses the vault in an emergency. Anyone may then empty the tank, and from then on the tank
    /// pays the owner's withdrawal to the registered wallet only after a scheduled unpause and a scheduled unfreeze
    /// mature: under the timelock, lifting the freeze is not immediate either.
    function test_R1_OwnersOwnPauseStrandsTheExit() public {
        _paid("exit before the pause", _exit(1 ether));
        assertEq(safeWallet.balance, 1 ether);
        _paid("pause", _single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (vault))));
        assertTrue(gate.isPaused(vault));
        _strand();

        // Unpause and unfreeze wait for the timelock: each has to be scheduled, which a frozen tank pays.
        bytes memory unpause = _single(LIVE_GATE, abi.encodeCall(MortiseGate.unpause, ()));
        bytes memory unfreeze = _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ()));
        _notScheduled("unpause, not scheduled", unpause);
        _paid("schedule unpause", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (unpause))));
        _paid("schedule unfreeze", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (unfreeze))));
        uint256 readyAt = timelock.readyAtOf(vault, keccak256(unpause));
        assertEq(readyAt, block.timestamp + DELAY);
        assertEq(timelock.readyAtOf(vault, keccak256(unfreeze)), readyAt);

        vm.warp(readyAt - 1);
        _paidButFails("unpause, one second early", unpause);
        assertTrue(gate.isPaused(vault), "unpaused early");
        _refusedFrozen(_exit(1 ether));

        vm.warp(readyAt);
        _paid("matured unpause", unpause);
        assertFalse(gate.isPaused(vault));
        _paid("matured unfreeze", unfreeze);
        assertFalse(tanks.tankOf(vault).frozen);
        _paid("exit after the delay", _exit(1 ether));
        assertEq(safeWallet.balance, 2 ether, "the exit ran only after the delay");
    }

    /// @dev A watcher key the owner named (stolen now, or broken later) pauses the vault and pauses it again after
    /// every matured unpause, so the matured unfreeze keeps failing. Removing the watcher is not on the tank's way
    /// back, so the tank never pays it.
    function test_R1_HostileWatcherKeepsTheExitStranded() public {
        vm.prank(watcher);
        guard.pause(vault);
        assertTrue(gate.isPaused(vault));
        _strand();

        bytes memory unpause = _single(LIVE_GATE, abi.encodeCall(MortiseGate.unpause, ()));
        bytes memory unfreeze = _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ()));
        bytes memory dropWatcher =
            _single(LIVE_PAUSE_GUARD, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, false)));
        _paid("schedule unpause", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (unpause))));
        _paid("schedule unfreeze", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (unfreeze))));
        _paid(
            "schedule watcher removal",
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (dropWatcher)))
        );
        uint256 readyAt = timelock.readyAtOf(vault, keccak256(unfreeze));
        vm.warp(block.timestamp + DELAY);

        // The matured removal of the watcher is not the way back: the frozen tank refuses it.
        _refusedFrozen(dropWatcher);
        assertTrue(guard.isWatcher(vault, watcher));
        // The matured unpause is paid, the watcher pauses again, and the matured unfreeze runs and fails.
        _paid("matured unpause", unpause);
        vm.prank(watcher);
        guard.pause(vault);
        assertTrue(tanks.isHalted(vault));
        _paidButFails("matured unfreeze while paused again", unfreeze);
        assertTrue(tanks.tankOf(vault).frozen);
        // The failed call reverts the whole op, the hook's check included, so the schedule stays for another try.
        assertEq(timelock.readyAtOf(vault, keccak256(unfreeze)), readyAt, "the unfreeze schedule stays");
        _refusedFrozen(_exit(1 ether));
        assertEq(safeWallet.balance, 0, "the owner never got out through the tank");
    }

    /*//////////////////////////////////////////////////////////////
                    THE EXIT TANK PAYS THE WAY OUT
    //////////////////////////////////////////////////////////////*/

    /// @dev The same strand as above, with an exit tank: the owner's withdrawals of ETH and a token to the registered
    /// wallet, and a call that tightens the vault, are paid at once during the pause.
    function test_ExitTankPaysTheExitDuringAPause() public {
        address agent = makeAddr("agent");
        _wethTo(vault, 2 ether);
        _paid("pause", _single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (vault))));
        vm.prank(makeAddr("stranger"));
        tanks.emptyTank(vault);
        _refused(_signed(_exit(1 ether), _tankData()), _aa31());

        uint256 inExitTank = exitTank.balance();
        _exitPaid("ETH to the wallet", _exit(1 ether));
        assertEq(safeWallet.balance, 1 ether);
        _exitPaid("WETH to the wallet", _single(WETH, abi.encodeCall(IWeth.transfer, (safeWallet, 2 ether))));
        assertEq(IWeth(WETH).balanceOf(safeWallet), 2 ether);
        _exitPaid("drop the agent", _single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (agent, 0))));
        assertLt(exitTank.balance(), inExitTank, "the exit tank paid");
        assertTrue(gate.isPaused(vault), "still paused");

        // Nobody else can stop or drain it: there is no freeze, and only the vault withdraws, to itself.
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTank.NotVault.selector, address(this)));
        exitTank.withdraw(1);
    }

    /// @dev A hostile watcher pauses again after every unpause. The exit tank pays the exits meanwhile, pays for
    /// scheduling one operation that removes the watcher and the pauser, unpauses and unfreezes the gas tank, and
    /// pays that operation once it matures, so the watcher has no gap to pause in.
    function test_ExitTankEndsAHostileWatcherInOneOperation() public {
        vm.prank(watcher);
        guard.pause(vault);
        vm.prank(makeAddr("stranger"));
        tanks.emptyTank(vault);
        _exitPaid("ETH to the wallet while paused", _exit(1 ether));

        // One operation removes the watcher and the pauser, unpauses and unfreezes the gas tank.
        bytes memory resumeOp = _resumeBatch();
        _exitPaidButFails("resume before it is scheduled", resumeOp);
        _exitPaid(
            "schedule the resume", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (resumeOp)))
        );
        vm.warp(block.timestamp + DELAY);
        _exitPaid("matured resume", resumeOp);

        assertFalse(gate.isPaused(vault));
        assertFalse(tanks.tankOf(vault).frozen);
        assertFalse(guard.isWatcher(vault, watcher));
        assertEq(gate.pauser(vault), address(0));
        vm.prank(watcher);
        vm.expectRevert(abi.encodeWithSelector(MortisePauseGuard.NotWatcher.selector, watcher));
        guard.pause(vault);
        // The gas tank, refilled from the owner's wallet, pays any root operation again.
        _refreshTank();
        _paid("exit through the gas tank again", _exit(1 ether));
        assertEq(safeWallet.balance, 2 ether);
    }

    /// @dev Someone holding the wallet key and the phrase gets nothing from the exit tank but the owner's way out.
    function test_StolenRootGetsOnlyTheWayOut() public {
        address thief = makeAddr("thief");
        bytes memory notAnExit = _aa33(abi.encodeWithSelector(MortiseExitTank.NotAnExit.selector));
        _refused(_signed(_send(thief, 1 ether), _exitData()), notAnExit);
        _refused(_signed(_single(WETH, abi.encodeCall(IWeth.transfer, (thief, 1))), _exitData()), notAnExit);
        _refused(
            _signed(
                _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (_send(thief, 1 ether)))),
                _exitData()
            ),
            notAnExit
        );
        _refused(
            _signed(
                _single(address(timelock), abi.encodeCall(MortiseTimelock.setDestination, (thief, true))), _exitData()
            ),
            notAnExit
        );
        _refused(
            _signed(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (thief, type(uint64).max))), _exitData()),
            notAnExit
        );
        _refused(
            _signed(_single(address(exitTank), abi.encodeCall(MortiseExitTank.withdraw, (1))), _exitData()), notAnExit
        );
        assertEq(thief.balance, 0);
    }

    /// @dev Someone holding the root schedules a widening. During the pause the exit tank pays the owner's cancel of
    /// that schedule, and the cancel of every schedule.
    function test_ExitTankPaysTheOwnersCancels() public {
        bytes memory widen =
            _single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (makeAddr("thief"), type(uint64).max)));
        _paid("a widening is scheduled", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (widen))));
        _paid("pause", _single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (vault))));
        vm.prank(makeAddr("stranger"));
        tanks.emptyTank(vault);

        _exitPaid(
            "cancel that schedule",
            _single(address(timelock), abi.encodeCall(MortiseTimelock.cancel, (keccak256(widen))))
        );
        assertEq(timelock.readyAtOf(vault, keccak256(widen)), 0, "cancelled");
        bytes memory resume = _resumeBatch();
        _exitPaid("schedule the resume", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (resume))));
        assertGt(timelock.readyAtOf(vault, keccak256(resume)), 0);
        _exitPaid("cancel every schedule", _single(address(timelock), abi.encodeCall(MortiseTimelock.cancelAll, ())));
        assertEq(timelock.readyAtOf(vault, keccak256(resume)), 0, "all cancelled");
    }

    /// @dev Guardians who turned hostile approve a new root. While the recovery is pending anyone may empty the gas
    /// tank, and under the timelock cancelRecovery runs only once scheduled. The exit tank pays the exits, the
    /// schedule and the matured cancel, which mature before the recovery's longer delay.
    function test_ExitTankCancelsAHostileRecovery() public {
        address[] memory guardians = new address[](2);
        guardians[0] = makeAddr("guardian 1");
        guardians[1] = makeAddr("guardian 2");
        bytes memory setGuardians =
            _single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 2, 7 days)));
        _paid(
            "schedule the guardians",
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (setGuardians)))
        );
        vm.warp(block.timestamp + DELAY);
        _paid("matured guardians", setGuardians);

        bytes memory newRoot = _lockRoot(makeAddr("guardians' key"), "recovered");
        for (uint256 i; i < 2; ++i) {
            vm.prank(guardians[i]);
            lock.approveRecovery(vault, newRoot);
        }
        assertTrue(lock.hasPendingRecovery(vault));
        assertTrue(tanks.isHalted(vault));
        vm.prank(makeAddr("stranger"));
        tanks.emptyTank(vault);
        _refused(_signed(_exit(1 ether), _tankData()), _aa31());

        _exitPaid("ETH to the wallet while the recovery is pending", _exit(1 ether));
        assertEq(safeWallet.balance, 1 ether);
        bytes memory cancel = _single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ()));
        _exitPaidButFails("cancel the recovery, not scheduled", cancel);
        _exitPaid("schedule the cancel", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (cancel))));
        vm.warp(block.timestamp + DELAY);
        _exitPaid("matured cancel", cancel);
        assertFalse(lock.hasPendingRecovery(vault));
        assertFalse(tanks.isHalted(vault));
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLock.RecoveryNotReady.selector, keccak256(newRoot)));
        lock.executeRecovery(vault, newRoot);
    }

    /// @dev A guardian who turned hostile approves again after every cancel, and one approval keeps the vault halted.
    /// The exit tank pays for scheduling one operation that removes every guardian and unfreezes the gas tank, and
    /// for running it once matured. The gas tank then pays again, and the guardian can no longer approve.
    function test_ExitTankRemovesAGuardianWhoKeepsApproving() public {
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        bytes memory setGuardians =
            _single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days)));
        _paid(
            "schedule the guardian",
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (setGuardians)))
        );
        vm.warp(block.timestamp + DELAY);
        _paid("matured guardian", setGuardians);
        bytes memory newRoot = _lockRoot(makeAddr("guardian's key"), "recovered");
        vm.prank(guardian);
        lock.approveRecovery(vault, newRoot);
        vm.prank(makeAddr("stranger"));
        tanks.emptyTank(vault);

        // Cancelling does not end it: the guardian approves again at once.
        bytes memory cancel = _single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ()));
        _exitPaid("schedule the cancel", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (cancel))));
        vm.warp(block.timestamp + DELAY);
        _exitPaid("matured cancel", cancel);
        vm.prank(guardian);
        lock.approveRecovery(vault, newRoot);
        assertTrue(tanks.isHalted(vault), "halted again");

        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(LIVE_LOCK, 0, abi.encodeCall(MortiseQuantumLock.setGuardians, (new address[](0), 0, 0)));
        calls[1] = Execution(LIVE_GAS_TANKS, 0, abi.encodeCall(MortiseGasTanks.unfreeze, ()));
        bytes memory removal = _batch(calls);
        _exitPaid(
            "schedule the removal", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (removal)))
        );
        vm.warp(block.timestamp + DELAY);
        _exitPaid("matured removal", removal);
        assertFalse(lock.hasPendingRecovery(vault));
        assertFalse(tanks.isHalted(vault));
        assertFalse(tanks.tankOf(vault).frozen);
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLock.NotGuardian.selector, guardian));
        lock.approveRecovery(vault, newRoot);
        _refreshTank();
        _paid("exit through the gas tank again", _exit(1 ether));
        assertEq(safeWallet.balance, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                          WHAT COUNTS AS A WAY OUT
    //////////////////////////////////////////////////////////////*/

    function test_WaysOutAccepted() public {
        address agent = makeAddr("agent");
        address adapter = makeAddr("adapter");
        assertTrue(exitTank.isExit(_exit(1 ether)), "ETH to a destination");
        assertTrue(exitTank.isExit(_exit(0)), "no ETH to a destination");
        assertTrue(exitTank.isExit(_single(WETH, abi.encodeCall(IWeth.transfer, (safeWallet, 5)))), "token");
        assertTrue(
            exitTank.isExit(
                _single(
                    makeAddr("nft"),
                    abi.encodeWithSignature("transferFrom(address,address,uint256)", vault, safeWallet, 7)
                )
            ),
            "ERC-721 transferFrom"
        );
        assertTrue(
            exitTank.isExit(
                _single(
                    makeAddr("nft"),
                    abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", vault, safeWallet, 7)
                )
            ),
            "ERC-721 safeTransferFrom"
        );
        assertTrue(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (vault)))), "pause");
        assertTrue(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (agent, 0)))), "agent off");
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, adapter, false)))),
            "adapter off"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setMarket, (adapter, bytes32("m"), false)))),
            "market off"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setOpenMarkets, (agent, adapter, false)))),
            "open markets off"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setOpenFloor, (agent, false)))), "floor off"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setModule, (adapter, false, bytes("x"))))),
            "module off"
        );
        assertTrue(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.unlink, (agent)))), "unlink");
        assertTrue(
            exitTank.isExit(
                _single(LIVE_SUB_VAULTS, abi.encodeCall(MortiseSubVaults.sweep, (agent, new address[](0))))
            ),
            "sweep"
        );
        assertTrue(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.unpause, ()))), "unpause");
        assertTrue(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setPauser, (address(0))))), "no pauser"
        );
        assertTrue(exitTank.isExit(_single(LIVE_GAS_TANKS, abi.encodeCall(MortiseGasTanks.unfreeze, ()))), "unfreeze");
        assertTrue(
            exitTank.isExit(_single(LIVE_PAUSE_GUARD, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, false)))),
            "watcher off"
        );
        assertTrue(
            exitTank.isExit(
                _single(LIVE_PAUSE_GUARD, abi.encodeCall(MortisePauseGuard.setTrips, (new MortisePauseGuard.Trip[](0))))
            ),
            "no trips"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ()))),
            "cancel recovery"
        );
        assertTrue(
            exitTank.isExit(_single(LIVE_ROOT_VALIDATOR, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ()))), "old"
        );
        bytes memory noGuardians = abi.encodeCall(MortiseQuantumLock.setGuardians, (new address[](0), 0, 0));
        assertTrue(exitTank.isExit(_single(LIVE_LOCK, noGuardians)), "no guardians");
        assertTrue(exitTank.isExit(_single(LIVE_ROOT_VALIDATOR, noGuardians)), "no guardians, old");
        for (uint256 i; i < 2; ++i) {
            address t = i == 0 ? LIVE_QUANTUM_TIMELOCK : LIVE_TIMELOCK;
            assertTrue(
                exitTank.isExit(_single(t, abi.encodeCall(MortiseTimelock.cancel, (bytes32(uint256(1)))))), "cancel"
            );
            assertTrue(exitTank.isExit(_single(t, abi.encodeCall(MortiseTimelock.cancelAll, ()))), "cancel all");
            assertTrue(
                exitTank.isExit(_single(t, abi.encodeCall(MortiseTimelock.schedule, (_resumeBatch())))), "schedule"
            );
            assertTrue(
                exitTank.isExit(
                    _single(
                        t,
                        abi.encodeCall(
                            MortiseTimelock.schedule,
                            (_single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ())))
                        )
                    )
                ),
                "schedule a recovery's cancel"
            );
            assertTrue(
                exitTank.isExit(
                    _single(t, abi.encodeCall(MortiseTimelock.schedule, (_single(LIVE_LOCK, noGuardians))))
                ),
                "schedule the guardians' removal"
            );
        }
        // Any mix of these in one batch.
        Execution[] memory mixed = new Execution[](3);
        mixed[0] = Execution(safeWallet, 1 ether, "");
        mixed[1] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.unpause, ()));
        mixed[2] = Execution(WETH, 0, abi.encodeCall(IWeth.transfer, (safeWallet, 5)));
        assertTrue(exitTank.isExit(_batch(mixed)), "mixed batch");
    }

    function test_EverythingElseRefused() public {
        address agent = makeAddr("agent");
        address adapter = makeAddr("adapter");
        address stranger = makeAddr("stranger");
        address nft = makeAddr("nft");
        bytes memory toDest = abi.encodeCall(IWeth.transfer, (safeWallet, 5));
        // Destinations.
        assertFalse(exitTank.isExit(_send(stranger, 1)), "ETH elsewhere");
        assertFalse(exitTank.isExit(_single(WETH, abi.encodeCall(IWeth.transfer, (stranger, 5)))), "token elsewhere");
        assertFalse(
            exitTank.isExit(
                _single(
                    WETH,
                    abi.encodePacked(IWeth.transfer.selector, uint256(uint160(safeWallet)) | (1 << 200), uint256(5))
                )
            ),
            "dirty address"
        );
        assertFalse(exitTank.isExit(_single(WETH, bytes.concat(toDest, hex"00"))), "extra byte");
        assertFalse(
            exitTank.isExit(
                _single(nft, abi.encodeWithSignature("transferFrom(address,address,uint256)", stranger, safeWallet, 7))
            ),
            "someone else's ERC-721"
        );
        assertFalse(
            exitTank.isExit(
                _single(nft, abi.encodeWithSignature("transferFrom(address,address,uint256)", vault, stranger, 7))
            ),
            "ERC-721 elsewhere"
        );
        assertFalse(exitTank.isExit(_exec(WETH, 1, toDest)), "value with a token transfer");
        assertFalse(exitTank.isExit(_single(vault, toDest)), "into the vault");
        assertFalse(exitTank.isExit(_single(SAFE7579, toDest)), "into Safe7579");
        // Widening or foreign Gate calls.
        assertFalse(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (stranger)))), "pause another");
        assertFalse(exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (agent, 1)))), "agent on");
        assertFalse(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, adapter, true)))),
            "adapter on"
        );
        assertFalse(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)))), "floor on"
        );
        assertFalse(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setModule, (adapter, true, bytes(""))))),
            "module on"
        );
        assertFalse(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setPauser, (stranger)))), "new pauser"
        );
        assertFalse(
            exitTank.isExit(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setCap, (agent, WETH, 0, 1 days)))), "caps"
        );
        assertFalse(exitTank.isExit(_exec(LIVE_GATE, 1, abi.encodeCall(MortiseGate.unpause, ()))), "value with unpause");
        // Pause guard and gas tanks.
        assertFalse(
            exitTank.isExit(_single(LIVE_PAUSE_GUARD, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, true)))),
            "watcher on"
        );
        MortisePauseGuard.Trip[] memory trips = new MortisePauseGuard.Trip[](1);
        assertFalse(
            exitTank.isExit(_single(LIVE_PAUSE_GUARD, abi.encodeCall(MortisePauseGuard.setTrips, (trips)))), "trips"
        );
        assertFalse(
            exitTank.isExit(
                _single(LIVE_PAUSE_GUARD, abi.encodePacked(MortisePauseGuard.setTrips.selector, uint256(0), uint256(0)))
            ),
            "no trips at another offset"
        );
        assertFalse(
            exitTank.isExit(_single(LIVE_GAS_TANKS, abi.encodeCall(MortiseGasTanks.setLimits, (1, 1)))), "tank limits"
        );
        assertFalse(
            exitTank.isExit(_single(address(exitTanks), abi.encodeCall(MortiseExitTanks.setLimits, (1, 1)))),
            "exit limits"
        );
        assertFalse(
            exitTank.isExit(_single(address(exitTank), abi.encodeCall(MortiseExitTank.withdraw, (1)))), "withdraw"
        );
        // Timelock calls other than cancelling, and schedules of anything but ending a pause or a recovery.
        assertFalse(
            exitTank.isExit(_single(address(timelock), abi.encodeCall(MortiseTimelock.setDelay, (1 days)))), "delay"
        );
        assertFalse(
            exitTank.isExit(_single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (_exit(1))))), "exit"
        );
        assertFalse(
            exitTank.isExit(
                _single(
                    address(timelock),
                    abi.encodeCall(
                        MortiseTimelock.schedule, (_single(LIVE_GATE, abi.encodeCall(MortiseGate.pause, (vault))))
                    )
                )
            ),
            "schedule a tightening"
        );
        Execution[] memory cancelAndSend = new Execution[](2);
        cancelAndSend[0] = Execution(LIVE_LOCK, 0, abi.encodeCall(MortiseQuantumLock.cancelRecovery, ()));
        cancelAndSend[1] = Execution(safeWallet, 1, "");
        assertFalse(
            exitTank.isExit(
                _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (_batch(cancelAndSend))))
            ),
            "schedule a recovery's cancel with a withdrawal"
        );
        // Guardians: only removing all of them, encoded the canonical way.
        address[] memory one = new address[](1);
        one[0] = stranger;
        assertFalse(
            exitTank.isExit(_single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.setGuardians, (one, 1, 7 days)))),
            "new guardians"
        );
        assertFalse(
            exitTank.isExit(
                _single(
                    address(timelock),
                    abi.encodeCall(
                        MortiseTimelock.schedule,
                        (_single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.setGuardians, (one, 1, 7 days))))
                    )
                )
            ),
            "schedule new guardians"
        );
        assertFalse(
            exitTank.isExit(
                _single(LIVE_LOCK, abi.encodeCall(MortiseQuantumLock.setGuardians, (new address[](0), 1, 0)))
            ),
            "threshold without guardians"
        );
        assertFalse(
            exitTank.isExit(
                _single(
                    LIVE_LOCK,
                    abi.encodePacked(
                        MortiseQuantumLock.setGuardians.selector, uint256(0), uint256(0), uint256(0), uint256(0)
                    )
                )
            ),
            "no guardians at another offset"
        );
        assertFalse(
            exitTank.isExit(
                _single(
                    address(timelock),
                    abi.encodePacked(
                        MortiseTimelock.schedule.selector,
                        uint256(0x40),
                        uint256(0),
                        _resumeBatch().length,
                        _resumeBatch()
                    )
                )
            ),
            "schedule at another offset"
        );
        // Shapes of the call itself.
        assertFalse(exitTank.isExit(_batch(new Execution[](0))), "empty batch");
        Execution[] memory oneBad = new Execution[](2);
        oneBad[0] = Execution(safeWallet, 1, "");
        oneBad[1] = Execution(stranger, 1, "");
        assertFalse(exitTank.isExit(_batch(oneBad)), "one bad call in a batch");
        bytes memory single = ExecutionLib.encodeSingle(safeWallet, 1, "");
        assertFalse(
            exitTank.isExit(
                abi.encodeCall(IERC7579Account.execute, (ModeCode.wrap(bytes32(uint256(1) << 240)), single))
            ),
            "try"
        );
        assertFalse(
            exitTank.isExit(
                abi.encodeCall(IERC7579Account.execute, (ModeCode.wrap(bytes32(uint256(0xff) << 248)), single))
            ),
            "delegatecall"
        );
        assertFalse(
            exitTank.isExit(abi.encodeCall(IERC7579Account.execute, (ModeCode.wrap(bytes32(uint256(1))), single))),
            "mode payload"
        );
        assertFalse(
            exitTank.isExit(abi.encodeCall(IERC7579Account.installModule, (uint256(4), address(timelock), bytes("")))),
            "install"
        );
        assertFalse(exitTank.isExit(hex"e9ae5c53"), "too short");
    }

    /// @dev The tank reads execute's arguments where Safe7579 reads them: a non-canonical offset that points at a
    /// withdrawal to the wallet is accepted and pays the wallet; one that points at a send to a stranger is refused
    /// whatever sits at the canonical place; out-of-bounds arguments revert.
    function test_ReadsTheCallsSafe7579Runs() public {
        address stranger = makeAddr("stranger");
        bytes memory good = ExecutionLib.encodeSingle(safeWallet, 1 ether, "");
        bytes memory bad = ExecutionLib.encodeSingle(stranger, 1 ether, "");
        // A decoy at the canonical place, the real argument after it.
        uint256 offset = 0x40 + 32 + _pad(bad).length;
        assertEq(offset, 0x40 + 32 + _pad(good).length, "same length both ways");
        bytes memory shifted = abi.encodePacked(
            IERC7579Account.execute.selector,
            bytes32(0),
            offset,
            uint256(bad.length),
            _pad(bad),
            uint256(good.length),
            _pad(good)
        );
        assertTrue(exitTank.isExit(shifted), "the real argument is the withdrawal");
        _exitPaid("shifted withdrawal", shifted);
        assertEq(safeWallet.balance, 1 ether, "Safe7579 ran the same call");
        bytes memory decoy = abi.encodePacked(
            IERC7579Account.execute.selector,
            bytes32(0),
            offset,
            uint256(good.length),
            _pad(good),
            uint256(bad.length),
            _pad(bad)
        );
        assertFalse(exitTank.isExit(decoy), "the real argument is the send to a stranger");
        bytes memory outOfBounds =
            abi.encodePacked(IERC7579Account.execute.selector, bytes32(0), uint256(0x40), uint256(1000));
        vm.expectRevert();
        exitTank.isExit(outOfBounds);
    }

    /*//////////////////////////////////////////////////////////////
                              DESTINATIONS
    //////////////////////////////////////////////////////////////*/

    function test_DestinationsFollowTheTimelock() public {
        address other = makeAddr("other wallet");
        exitTanks.syncDestination(vault, other);
        assertFalse(exitTanks.isDestination(vault, other), "not registered");
        // Registering waits for the timelock; the copy follows once it ran.
        bytes memory add = _single(address(timelock), abi.encodeCall(MortiseTimelock.setDestination, (other, true)));
        _refreshTank();
        _paid("schedule a destination", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (add))));
        vm.warp(block.timestamp + DELAY);
        _paid("matured destination", add);
        exitTanks.syncDestination(vault, other);
        assertTrue(exitTanks.isDestination(vault, other));
        // Removing it, likewise.
        bytes memory drop = _single(address(timelock), abi.encodeCall(MortiseTimelock.setDestination, (other, false)));
        _paid("schedule the removal", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (drop))));
        vm.warp(block.timestamp + DELAY);
        _paid("matured removal", drop);
        assertTrue(exitTanks.isDestination(vault, other), "the copy changes only on sync");
        // Until then the exit tank pays a send there, and the timelock refuses it: only gas is lost.
        _exitPaidButFails("send to a removed destination", _send(other, 1));
        exitTanks.syncDestination(vault, other);
        assertFalse(exitTanks.isDestination(vault, other));
        assertFalse(exitTank.isExit(_send(other, 1)));

        // A vault without the timelock has no destinations.
        address plain = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("plain vault")));
        exitTanks.syncDestination(plain, safeWallet);
        assertFalse(exitTanks.isDestination(plain, safeWallet));
    }

    /*//////////////////////////////////////////////////////////////
                            LIMITS AND SHAPE
    //////////////////////////////////////////////////////////////*/

    function test_LimitsAndDay() public {
        PackedUserOperation memory big = _unsigned(_exit(1), _exitData());
        big.accountGasLimits = bytes32((uint256(5_000_000) << 128) | uint256(5_000_000));
        uint256 cost = _maxCost(big);
        assertGt(cost, PER_OP);
        _refused(_signOp(big), _aa33(abi.encodeWithSelector(MortiseExitTanks.OverOpCap.selector, cost, PER_OP)));

        // A daily cap of three ops, set the way the timelock allows: scheduled, then run once it matured.
        uint128 one = uint128(_maxCost(_unsigned(_exit(1), _exitData())));
        bytes memory limits = _single(address(exitTanks), abi.encodeCall(MortiseExitTanks.setLimits, (PER_OP, 3 * one)));
        _paid("schedule the limits", _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (limits))));
        vm.warp(block.timestamp + DELAY);
        _paid("matured limits", limits);
        for (uint256 i; i < 3; ++i) {
            _exitPaid("within the day", _exit(1));
        }
        assertEq(exitTanks.tankOf(vault).spent, 3 * one);
        _refused(
            _signed(_exit(1), _exitData()),
            _aa33(abi.encodeWithSelector(MortiseExitTanks.OverDailyCap.selector, 4 * one, 3 * one))
        );
        uint32 today = uint32(block.timestamp / 1 days);
        // Yesterday was charged already, so the registry refuses it; tomorrow the EntryPoint refuses.
        _refused(
            _signed(_exit(1), _exitDataFor(today - 1)),
            _aa33(abi.encodeWithSelector(MortiseExitTanks.StaleDay.selector, today - 1, today))
        );
        _refused(_signed(_exit(1), _exitDataFor(today + 1)), _aa32());
        // A new day starts from zero.
        vm.warp((uint256(today) + 1) * 1 days + 60);
        _exitPaid("next day", _exit(1));
        assertEq(exitTanks.tankOf(vault).spent, one);
        vm.prank(address(exitTank));
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTanks.StaleDay.selector, today, today + 1));
        exitTanks.charge(vault, today, 1);
    }

    function test_TankShape() public {
        // Only its own vault's ops, never a deploy, only well-formed data, only through the EntryPoint.
        // The paymaster does not read the signature, so these ops stay unsigned. Each op is built before the cheatcode:
        // building it makes view calls, which would take the prank or the expected revert.
        address other = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("other vault")));
        PackedUserOperation memory op = _unsigned(_exit(1), _exitData());
        op.sender = other;
        vm.prank(address(ENTRY_POINT));
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTank.NotVault.selector, other));
        exitTank.validatePaymasterUserOp(op, bytes32(0), 1);
        op = _unsigned(_exit(1), _exitData());
        op.initCode = hex"01";
        vm.prank(address(ENTRY_POINT));
        vm.expectRevert(MortiseExitTank.NoDeploy.selector);
        exitTank.validatePaymasterUserOp(op, bytes32(0), 1);
        op = _unsigned(_exit(1), bytes.concat(_exitData(), hex"00"));
        vm.prank(address(ENTRY_POINT));
        vm.expectRevert(MortiseExitTank.BadPaymasterData.selector);
        exitTank.validatePaymasterUserOp(op, bytes32(0), 1);
        op = _unsigned(_exit(1), _exitData());
        vm.expectRevert(MortiseExitTank.NotEntryPoint.selector);
        exitTank.validatePaymasterUserOp(op, bytes32(0), 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTanks.NotTank.selector, address(this)));
        exitTanks.charge(vault, uint32(block.timestamp / 1 days), 1);
        vm.expectRevert(MortiseExitTank.NoPostOp.selector);
        exitTank.postOp(IPaymaster.PostOpMode.opSucceeded, "", 0, 0);

        // The validation answer: no failure, valid during the day named.
        uint32 day = uint32(block.timestamp / 1 days);
        op = _unsigned(_resumeBatch(), _exitData());
        vm.prank(address(ENTRY_POINT));
        uint256 g = gasleft();
        (bytes memory context, uint256 data) = exitTank.validatePaymasterUserOp(op, bytes32(0), 1);
        emit log_named_uint("gas: exit tank validation of the four-call resume", g - gasleft());
        assertEq(context.length, 0);
        assertEq(data & ((1 << 160) - 1), 0);
        assertEq(uint48(data >> 160), uint48(day) * 1 days + 1 days - 1);
        assertEq(uint48(data >> 208), uint48(day) * 1 days);
    }

    function test_CreateFillAndWithdraw() public {
        address v = makeAddr("v");
        address expected = exitTanks.tankAddress(v);
        assertEq(exitTanks.createTank(v), expected);
        assertEq(MortiseExitTank(payable(expected)).VAULT(), v);
        assertEq(MortiseExitTank(payable(expected)).TANKS(), address(exitTanks));
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTanks.TankExists.selector, v));
        exitTanks.createTank(v);
        vm.expectRevert(MortiseExitTanks.ZeroAddress.selector);
        exitTanks.createTank(address(0));

        uint256 before = exitTank.balance();
        _fill(address(exitTank), 0.3 ether);
        assertEq(exitTank.balance(), before + 0.3 ether);
        assertEq(address(exitTank).balance, 0, "ETH stays in the EntryPoint");
        // Only the vault withdraws, and only to itself.
        uint256 vaultEth = vault.balance;
        vm.prank(vault);
        exitTank.withdraw(0.2 ether);
        assertEq(vault.balance, vaultEth + 0.2 ether);
        vm.prank(safeWallet);
        vm.expectRevert(abi.encodeWithSelector(MortiseExitTank.NotVault.selector, safeWallet));
        exitTank.withdraw(1);
        // Limits are the caller's own.
        vm.prank(safeWallet);
        exitTanks.setLimits(1, 1);
        assertEq(exitTanks.tankOf(vault).perOpCap, PER_OP);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Anyone empties the tank while the vault is halted, and each way the owner could pay for the exit fails.
    function _strand() internal {
        address stranger = makeAddr("stranger");
        uint256 vaultEth = vault.balance;
        uint256 inTank = tank.balance();
        vm.prank(stranger);
        tanks.emptyTank(vault);
        assertTrue(tanks.tankOf(vault).frozen);
        assertEq(tank.balance(), 0, "the tank is empty");
        assertEq(vault.balance, vaultEth + inTank, "its ETH went to the vault");

        // The empty tank cannot pay.
        _refused(_signed(_exit(1 ether), _tankData()), _aa31());
        // The vault's own ETH cannot pay: a locked vault with a hook must name a paymaster.
        _refused(
            _signed(_exit(1 ether), ""),
            abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error")
        );
        // Refilled from the owner's wallet, the tank is still frozen and refuses the withdrawal.
        _refreshTank();
        _refusedFrozen(_exit(1 ether));
        // Lifting the freeze at once is refused by the timelock: it has to be scheduled.
        _notScheduled("unfreeze, not scheduled", _single(address(tanks), abi.encodeCall(MortiseGasTanks.unfreeze, ())));
        assertTrue(tanks.tankOf(vault).frozen);
    }

    /// @dev Paid by the tank, and refused by the timelock because it was not scheduled.
    function _notScheduled(string memory step, bytes memory callData) internal {
        assertEq(timelock.readyAtOf(vault, keccak256(callData)), 0, step);
        _paidButFails(step, callData);
    }

    /// @dev The owner tops the tank up from a wallet outside the vault.
    function _refreshTank() internal {
        if (tank.balance() < 0.5 ether) _fill(address(tank), 0.5 ether);
    }

    function _exit(uint256 amount) internal view returns (bytes memory) {
        return _send(safeWallet, amount);
    }

    function _tankData() internal view returns (bytes memory) {
        return abi.encodePacked(address(tank), uint128(150_000), uint128(0), uint32(block.timestamp / 1 days));
    }

    function _unsigned(bytes memory callData, bytes memory paymasterAndData)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = _op(vault, callData);
        op.accountGasLimits = bytes32((uint256(1_500_000) << 128) | uint256(1_000_000));
        op.paymasterAndData = paymasterAndData;
    }

    /// @dev Signed with the owner's ECDSA key and the next HSS leaf.
    function _signOp(PackedUserOperation memory op) internal view returns (PackedUserOperation memory) {
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature = bytes.concat(
            _hssSign("owner", nextLeaf / 1024, nextLeaf % 1024, abi.encodePacked(h)),
            _sign(rootPk, ECDSA.toEthSignedMessageHash(h))
        );
        return op;
    }

    function _signed(bytes memory callData, bytes memory paymasterAndData)
        internal
        view
        returns (PackedUserOperation memory)
    {
        return _signOp(_unsigned(callData, paymasterAndData));
    }

    /// @dev Included and paid by the paymaster named; its call succeeds or reverts as `succeeds` says. Uses up a leaf.
    function _run(string memory step, bytes memory callData, bytes memory paymasterAndData, bool succeeds) internal {
        assertEq(_included(_signed(callData, paymasterAndData)), succeeds, step);
        ++nextLeaf;
    }

    /// @dev Paid by the tank, and its call succeeds.
    function _paid(string memory step, bytes memory callData) internal {
        _run(string.concat(step, ": the call failed"), callData, _tankData(), true);
    }

    /// @dev Paid by the tank, but its call reverts.
    function _paidButFails(string memory step, bytes memory callData) internal {
        _run(string.concat(step, ": the call succeeded"), callData, _tankData(), false);
    }

    /// @dev Refused before it runs: nothing is spent, the leaf stays unused.
    function _refused(PackedUserOperation memory op, bytes memory expectedRevert) internal {
        _handle(op, expectedRevert);
    }

    function _refusedFrozen(bytes memory callData) internal {
        _refused(
            _signed(callData, _tankData()),
            abi.encodeWithSelector(
                IEntryPoint.FailedOpWithRevert.selector,
                0,
                "AA33 reverted",
                abi.encodeWithSelector(MortiseGasTanks.TankFrozen.selector, vault)
            )
        );
    }

    function _included(PackedUserOperation memory op) internal returns (bool success) {
        vm.recordLogs();
        _handle(op, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == IEntryPoint.UserOperationEvent.selector)
            {
                (, success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                seen = true;
            }
        }
        assertTrue(seen, "no UserOperationEvent");
    }

    function _fill(address to, uint256 amount) internal {
        vm.deal(address(this), address(this).balance + amount);
        (bool ok,) = to.call{value: amount}("");
        assertTrue(ok, "fill failed");
    }

    function _exitDataFor(uint32 day) internal view returns (bytes memory) {
        return abi.encodePacked(address(exitTank), uint128(150_000), uint128(0), day);
    }

    function _exitData() internal view returns (bytes memory) {
        return _exitDataFor(uint32(block.timestamp / 1 days));
    }

    /// @dev Paid by the exit tank, and its call succeeds.
    function _exitPaid(string memory step, bytes memory callData) internal {
        _run(string.concat(step, ": the call failed"), callData, _exitData(), true);
    }

    /// @dev Paid by the exit tank, but its call reverts.
    function _exitPaidButFails(string memory step, bytes memory callData) internal {
        _run(string.concat(step, ": the call succeeded"), callData, _exitData(), false);
    }

    function _resumeCalls() internal view returns (Execution[] memory calls) {
        calls = new Execution[](4);
        calls[0] = Execution(LIVE_PAUSE_GUARD, 0, abi.encodeCall(MortisePauseGuard.setWatcher, (watcher, false)));
        calls[1] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setPauser, (address(0))));
        calls[2] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.unpause, ()));
        calls[3] = Execution(LIVE_GAS_TANKS, 0, abi.encodeCall(MortiseGasTanks.unfreeze, ()));
    }

    function _resumeBatch() internal view returns (bytes memory) {
        return _batch(_resumeCalls());
    }

    function _send(address to, uint256 amount) internal pure returns (bytes memory) {
        return _exec(to, amount, "");
    }

    function _exec(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, value, data))
        );
    }

    /// @dev `b` padded with zeros to a whole number of words.
    function _pad(bytes memory b) internal pure returns (bytes memory) {
        return bytes.concat(b, new bytes((32 - (b.length % 32)) % 32));
    }

    function _wethTo(address to, uint256 amount) internal {
        vm.deal(address(this), address(this).balance + amount);
        IWeth(WETH).deposit{value: amount}();
        assertTrue(IWeth(WETH).transfer(to, amount));
    }

    function _maxCost(PackedUserOperation memory op) internal pure returns (uint256) {
        uint256 limits = uint256(op.accountGasLimits);
        uint256 gas = (limits >> 128) + uint128(limits) + op.preVerificationGas + 150_000;
        return gas * uint128(uint256(op.gasFees));
    }

    function _aa31() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA31 paymaster deposit too low");
    }

    function _aa32() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA32 paymaster expired or not due");
    }

    function _aa33(bytes memory inner) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOpWithRevert.selector, 0, "AA33 reverted", inner);
    }
}
