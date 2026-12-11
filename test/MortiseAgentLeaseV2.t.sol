// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseQuantumCheck} from "../src/MortiseQuantumCheck.sol";
import {MortiseAgentLeaseV2, MortiseAgentLeaseFactoryV2} from "../src/MortiseAgentLeaseV2.sol";
import {AutomationModule} from "../src/modules/AutomationModule.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

/// @notice Agent leases V2 on a Robinhood Chain fork, against the live Gate, quantum lock, quantum factory, timelock,
/// quantum check, WETH adapter and automation module: a vault born locked names a lease as its agent and keeper, and
/// the lease acts only while its owner keeps revealing the hash chain.
contract MortiseAgentLeaseV2ForkTest is QuantumLockBase {
    address internal constant LIVE_GATE = 0x5713DF62cFa2dACe935fc207543817dd6348b567;
    address internal constant LIVE_LOCK = 0x5fB0b325d51849ddDA549f4FE893581a30ce1664;
    address internal constant LIVE_QUANTUM_FACTORY = 0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A;
    address internal constant LIVE_CHECK = 0x92d006B925556335FfF36A5169B254E8E8692941;
    address internal constant LIVE_WETH_ADAPTER = 0xcb7EE95d267676Cc875a64A293A353604d497F30;
    address internal constant LIVE_AUTOMATION = 0x2aFf436334EbcafA4233363fcAf95bFE63219d7d;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant ETH = address(0);
    uint64 internal constant STEP = 1 days;
    uint64 internal constant AHEAD = 7 days;
    uint256 internal constant LINKS = 40;

    MortiseAgentLeaseFactoryV2 internal leases;
    MortiseQuantumCheck internal check;
    address internal operator;
    uint256 internal operatorPk;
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
        check = MortiseQuantumCheck(LIVE_CHECK);
        assertGt(address(gate).code.length, 0, "Gate is live");
        assertEq(lock.GATE(), LIVE_GATE, "lock wired to the live Gate");

        (root, rootPk) = makeAddrAndKey("root");
        (operator, operatorPk) = makeAddrAndKey("operator");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("mortise agent lease test")));
        vm.deal(vault, 10 ether);
        assertTrue(check.isLocked(vault), "born locked");

        leases = new MortiseAgentLeaseFactoryV2(LIVE_GATE);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev The owner's chain for lease `number` with no kill value: values[0] is revealed first, values[LINKS - 1]
    /// last.
    function _chain(uint256 number, bytes32 seed) internal view returns (bytes32 anchor, bytes32[] memory values) {
        return _chainWith(number, seed, 0);
    }

    function _chainWith(uint256 number, bytes32 seed, bytes32 kill)
        internal
        view
        returns (bytes32 anchor, bytes32[] memory values)
    {
        bytes32 terms = _terms(address(leases), number, STEP);
        bytes32[] memory forward = new bytes32[](LINKS + 1);
        forward[0] = seed;
        for (uint256 i = 1; i <= LINKS; ++i) {
            forward[i] =
                keccak256(abi.encode(keccak256("mortise/lease/renew/v1"), block.chainid, terms, kill, forward[i - 1]));
        }
        anchor = forward[LINKS];
        values = new bytes32[](LINKS);
        for (uint256 i; i < LINKS; ++i) {
            values[i] = forward[LINKS - 1 - i];
        }
    }

    function _terms(address factory_, uint256 number, uint64 step) internal view returns (bytes32) {
        return keccak256(abi.encode(factory_, LIVE_GATE, vault, operator, number, step, AHEAD));
    }

    function _killHash(uint256 number, bytes32 k) internal view returns (bytes32) {
        return keccak256(
            abi.encode(keccak256("mortise/lease/kill/v1"), block.chainid, _terms(address(leases), number, STEP), k)
        );
    }

    function _one(bytes32 a) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](1);
        l[0] = a;
    }

    function _two(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](2);
        l[0] = a;
        l[1] = b;
    }

    function _slice(bytes32[] memory values, uint256 from, uint256 to) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](to - from);
        for (uint256 i = from; i < to; ++i) {
            l[i - from] = values[i];
        }
    }

    function _newLease(uint256 number, bytes32 anchor, bytes32 kill) internal returns (MortiseAgentLeaseV2) {
        return MortiseAgentLeaseV2(leases.create(vault, operator, number, STEP, AHEAD, anchor, kill));
    }

    /// @dev The root's calls that name `lease` as an agent with the WETH adapter, its market and a 1 ETH daily cap.
    function _naming(address lease) internal pure returns (Execution[] memory s) {
        s = new Execution[](4);
        s[0] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setAgent, (lease, type(uint64).max)));
        s[1] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setAdapterAccess, (lease, LIVE_WETH_ADAPTER, true)));
        s[2] = Execution(
            LIVE_GATE,
            0,
            abi.encodeCall(MortiseGate.setMarket, (LIVE_WETH_ADAPTER, bytes32(uint256(uint160(WETH))), true))
        );
        s[3] =
            Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setCap, (lease, ETH, uint128(1 ether), uint64(1 days))));
    }

    function _root(Execution[] memory calls) internal {
        _rootRunsBatch(vault, calls, "owner", nextLeaf / 1024, nextLeaf % 1024);
        ++nextLeaf;
    }

    function _rootSingle(address target, bytes memory data) internal {
        _rootRuns(vault, _single(target, data), "owner", nextLeaf / 1024, nextLeaf % 1024);
        ++nextLeaf;
    }

    function _sponsoredRoot(bytes memory callData, SponsorPaymaster sponsor) internal {
        _sponsored(callData, sponsor, "owner", nextLeaf / 1024, nextLeaf % 1024, "");
        ++nextLeaf;
    }

    function _wrap(uint256 amount) internal pure returns (Action[] memory a) {
        a = new Action[](1);
        a[0] = Action(LIVE_WETH_ADAPTER, abi.encode(true, amount));
    }

    function _wethOf(address a) internal view returns (uint256 b) {
        (bool ok, bytes memory r) = WETH.staticcall(abi.encodeWithSignature("balanceOf(address)", a));
        assertTrue(ok, "WETH balance");
        b = abi.decode(r, (uint256));
    }

    /// @dev A lease named and renewed once, ready to act.
    function _liveLease(uint256 number) internal returns (MortiseAgentLeaseV2 lease, bytes32[] memory values) {
        bytes32 anchor;
        (anchor, values) = _chain(number, keccak256(abi.encode("seed", number)));
        lease = _newLease(number, anchor, 0);
        _root(_naming(address(lease)));
        lease.renew(_one(values[0]));
    }

    /*//////////////////////////////////////////////////////////////
                               AS AN AGENT
    //////////////////////////////////////////////////////////////*/

    function test_LeaseActsAsTheAgentWithinTheGateLimits() public {
        (MortiseAgentLeaseV2 lease,) = _liveLease(1);
        assertTrue(gate.isAgent(vault, address(lease)), "the lease is the agent");
        assertFalse(gate.isAgent(vault, operator), "the operator is not");
        assertEq(lease.leaseUntil(), block.timestamp + STEP, "one step");

        uint256 before = _wethOf(vault);
        vm.prank(operator);
        lease.execute(_wrap(0.6 ether));
        assertEq(_wethOf(vault), before + 0.6 ether, "wrapped through the lease");

        // The cap is charged to the lease: 0.6 ETH spent of 1 ETH a day.
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, uint256(1.1 ether), uint256(1 ether))
        );
        lease.execute(_wrap(0.5 ether));

        // The operator's key alone is not an agent of the vault.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, operator));
        gate.execute(vault, _wrap(0.1 ether));

        // No one but the operator acts through the lease.
        address other = makeAddr("other");
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.NotOperator.selector, other));
        lease.execute(_wrap(0.1 ether));
    }

    function test_LeaseStopsWhenRenewalsStop() public {
        (MortiseAgentLeaseV2 lease, bytes32[] memory values) = _liveLease(2);
        uint64 until = lease.leaseUntil();

        vm.warp(until - 1);
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));

        vm.warp(until);
        assertFalse(lease.isLive(), "expired");
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, until));
        lease.execute(_wrap(0.1 ether));

        // The next value starts a new step from now, without any root operation.
        lease.renew(_one(values[1]));
        assertEq(lease.leaseUntil(), block.timestamp + STEP, "renewed from now");
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));
    }

    function test_UnrenewedLeaseCannotAct() public {
        (bytes32 anchor,) = _chain(3, keccak256("seed 3"));
        MortiseAgentLeaseV2 lease = _newLease(3, anchor, 0);
        _root(_naming(address(lease)));
        assertEq(lease.leaseUntil(), 0, "never renewed");
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, uint64(0)));
        lease.execute(_wrap(0.1 ether));
    }

    function test_RenewalNeverRunsPastMaxAhead() public {
        (MortiseAgentLeaseV2 lease, bytes32[] memory values) = _liveLease(4);
        // Ten more steps of one day each, cut to seven days from now.
        lease.renew(_slice(values, 1, 11));
        assertEq(lease.leaseUntil(), block.timestamp + AHEAD, "cut to MAX_AHEAD");
        assertEq(lease.tip(), values[10], "every value spent");

        // Renewing again at the cap spends the value without running further.
        lease.renew(_one(values[11]));
        assertEq(lease.leaseUntil(), block.timestamp + AHEAD, "still at the cap");

        // Four days later, one value adds one day to what was left.
        vm.warp(block.timestamp + 4 days);
        lease.renew(_one(values[12]));
        assertEq(lease.leaseUntil(), block.timestamp + 4 days, "three days left plus one");
    }

    function test_RenewalRefusesWrongAndSpentValues() public {
        (MortiseAgentLeaseV2 lease, bytes32[] memory values) = _liveLease(5);
        lease.renew(_one(values[1]));
        uint64 until = lease.leaseUntil();

        // A value from further down the chain, out of order.
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        lease.renew(_one(values[3]));
        // An older value, spent before the current one.
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        lease.renew(_one(values[0]));
        // A value from another lease's chain.
        (, bytes32[] memory others) = _chain(6, keccak256("seed 6"));
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        lease.renew(_one(others[0]));
        // The same seed and number with anything else different give another chain: a value revealed for this lease
        // renews no lease with a longer step, with a kill value, or from another factory.
        (bytes32 anchor5, bytes32[] memory same) = _chain(5, keccak256(abi.encode("seed", uint256(5))));
        assertEq(same[1], values[1], "same seed, same terms, same chain");
        MortiseAgentLeaseV2 longer = MortiseAgentLeaseV2(leases.create(vault, operator, 5, 2 days, AHEAD, anchor5, 0));
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        longer.renew(_one(values[0]));
        MortiseAgentLeaseV2 killable =
            MortiseAgentLeaseV2(leases.create(vault, operator, 5, STEP, AHEAD, anchor5, keccak256("kill")));
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        killable.renew(_one(values[0]));
        MortiseAgentLeaseV2 elsewhere = MortiseAgentLeaseV2(
            new MortiseAgentLeaseFactoryV2(LIVE_GATE).create(vault, operator, 5, STEP, AHEAD, anchor5, 0)
        );
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(0)));
        elsewhere.renew(_one(values[0]));
        // A good value followed by a wrong one: nothing is spent.
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.BadLink.selector, uint256(1)));
        lease.renew(_two(values[2], values[4]));
        vm.expectRevert(MortiseAgentLeaseV2.NoLinks.selector);
        lease.renew(new bytes32[](0));

        assertEq(lease.tip(), values[1], "tip unchanged");
        assertEq(lease.leaseUntil(), until, "lease unchanged");

        // The current value again is a renewal already made: nothing changes.
        lease.renew(_one(values[1]));
        assertEq(lease.leaseUntil(), until, "spent value adds nothing");
    }

    function test_FrontRunRenewalOnlyRunsWhatTheOwnerMeant() public {
        (MortiseAgentLeaseV2 lease, bytes32[] memory values) = _liveLease(7);
        uint256 start = block.timestamp;
        address watcher = makeAddr("mempool watcher");

        // Someone copies the first value of the owner's renewal and sends it first.
        vm.prank(watcher);
        lease.renew(_one(values[1]));
        // The owner's renewal still applies the rest.
        lease.renew(_slice(values, 1, 3));
        assertEq(lease.tip(), values[2], "all of the owner's values spent");
        assertEq(lease.leaseUntil(), start + 3 * STEP, "three steps in all, as the owner meant");

        // Someone sends the owner's whole renewal first: the owner's own transaction does not fail.
        bytes32[] memory next = _slice(values, 3, 5);
        vm.prank(watcher);
        lease.renew(next);
        uint64 until = lease.leaseUntil();
        lease.renew(next);
        assertEq(lease.leaseUntil(), until, "the copy ran, the original adds nothing");
        assertEq(lease.leaseUntil(), start + 5 * STEP, "five steps in all");
    }

    /*//////////////////////////////////////////////////////////////
                                 ENDING
    //////////////////////////////////////////////////////////////*/

    function test_KillEndsTheLeaseForGood() public {
        bytes32 k = keccak256("kill 8");
        bytes32 killHash = _killHash(8, k);
        (bytes32 anchor, bytes32[] memory values) = _chainWith(8, keccak256("seed 8"), killHash);
        MortiseAgentLeaseV2 lease = _newLease(8, anchor, killHash);
        assertEq(lease.killHash(k), killHash, "the kill hash matches the contract's");
        _root(_naming(address(lease)));
        lease.renew(_one(values[0]));

        vm.expectRevert(MortiseAgentLeaseV2.BadKill.selector);
        lease.kill(keccak256("wrong"));
        // The renewal tag does not open the kill.
        vm.expectRevert(MortiseAgentLeaseV2.BadKill.selector);
        lease.kill(values[1]);

        vm.prank(makeAddr("anyone"));
        lease.kill(k);
        assertTrue(lease.ended(), "ended");
        assertFalse(lease.isLive(), "not live");

        vm.prank(operator);
        vm.expectRevert(MortiseAgentLeaseV2.LeaseEnded.selector);
        lease.execute(_wrap(0.1 ether));
        vm.expectRevert(MortiseAgentLeaseV2.LeaseEnded.selector);
        lease.renew(_one(values[1]));
    }

    function test_LeaseWithoutKillValueCannotBeKilled() public {
        (MortiseAgentLeaseV2 lease,) = _liveLease(9);
        vm.expectRevert(MortiseAgentLeaseV2.BadKill.selector);
        lease.kill(bytes32(0));
        vm.expectRevert(MortiseAgentLeaseV2.BadKill.selector);
        lease.kill(keccak256("anything"));
    }

    function test_OnlyTheVaultEndsTheLeaseAndTheVaultStaysLocked() public {
        (MortiseAgentLeaseV2 lease, bytes32[] memory values) = _liveLease(10);
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));

        vm.prank(root);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.NotVault.selector, root));
        lease.end();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.NotVault.selector, operator));
        lease.end();

        // A root operation of the locked vault ends it.
        _rootSingle(address(lease), abi.encodeCall(MortiseAgentLeaseV2.end, ()));
        assertTrue(lease.ended(), "ended by the vault");
        vm.prank(operator);
        vm.expectRevert(MortiseAgentLeaseV2.LeaseEnded.selector);
        lease.execute(_wrap(0.1 ether));
        vm.expectRevert(MortiseAgentLeaseV2.LeaseEnded.selector);
        lease.renew(_one(values[1]));

        // Naming, using and ending a lease leave the vault locked and unmarked.
        assertFalse(lock.isTainted(vault), "not tainted");
        assertTrue(check.isLocked(vault), "still locked");
    }

    function test_SetAgentZeroCutsTheLeaseOffAtOnce() public {
        (MortiseAgentLeaseV2 lease,) = _liveLease(11);
        _rootSingle(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (address(lease), uint64(0))));
        assertTrue(lease.isLive(), "the lease itself is still live");
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(lease)));
        lease.execute(_wrap(0.1 ether));
    }

    /*//////////////////////////////////////////////////////////////
                              UNDER A TIMELOCK
    //////////////////////////////////////////////////////////////*/

    function test_UnderTheTimelockNamingWaitsButRenewalsAndCutOffDoNot() public {
        SponsorPaymaster sponsor = _timelockOn();
        nextLeaf = 2;
        (bytes32 anchor, bytes32[] memory values) = _chain(12, keccak256("seed 12"));
        MortiseAgentLeaseV2 lease = _newLease(12, anchor, 0);
        bytes memory naming = _batch(_naming(address(lease)));

        // Naming widens what the vault allows, so it must wait for the delay.
        _sponsoredRoot(naming, sponsor);
        assertFalse(gate.isAgent(vault, address(lease)), "refused before the delay");
        _sponsoredRoot(_single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (naming))), sponsor);
        vm.warp(block.timestamp + 7 days);
        _sponsoredRoot(naming, sponsor);
        assertTrue(gate.isAgent(vault, address(lease)), "named after the delay");

        // Renewals are ordinary transactions from any sender, with no schedule and no root operation.
        lease.renew(_one(values[0]));
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));
        vm.warp(block.timestamp + 2 days);
        uint64 until = lease.leaseUntil();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, until));
        lease.execute(_wrap(0.1 ether));
        lease.renew(_one(values[1]));
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));

        // end() is a call like any other: under the timelock it waits for the delay.
        _sponsoredRoot(_single(address(lease), abi.encodeCall(MortiseAgentLeaseV2.end, ())), sponsor);
        assertFalse(lease.ended(), "end() waits for the delay");

        // Removing the agent tightens, so it runs at once.
        _sponsoredRoot(_single(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (address(lease), uint64(0)))), sponsor);
        assertFalse(gate.isAgent(vault, address(lease)), "cut off at once");
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(lease)));
        lease.execute(_wrap(0.1 ether));

        // Scheduled, end() runs after the delay.
        bytes memory ending = _single(address(lease), abi.encodeCall(MortiseAgentLeaseV2.end, ()));
        _sponsoredRoot(_single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (ending))), sponsor);
        vm.warp(block.timestamp + 7 days);
        _sponsoredRoot(ending, sponsor);
        assertTrue(lease.ended(), "ended after the delay");
        assertTrue(check.isLocked(vault), "still locked");
    }

    /*//////////////////////////////////////////////////////////////
                                AS A KEEPER
    //////////////////////////////////////////////////////////////*/

    /// @dev The root's calls that make `lease` the keeper of a daily task wrapping 0.2 ETH in the automation module,
    /// and, when `named`, name it as an agent: V2 triggers only for a lease the Gate names.
    function _keeperCalls(address lease, bool named) internal view returns (Execution[] memory s) {
        AutomationModule.Step[] memory steps = new AutomationModule.Step[](1);
        steps[0] = AutomationModule.Step(
            Action(LIVE_WETH_ADAPTER, abi.encode(true, uint256(0.2 ether))), ETH, 0, 0, 0, 0.2 ether
        );
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = AutomationModule.Task(
            lease,
            uint64(block.timestamp),
            uint64(1 days),
            3,
            0,
            AutomationModule.Condition(Feed(address(0), 0, address(0)), false, 0),
            steps
        );
        s = new Execution[](named ? 5 : 4);
        s[0] =
            Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setModule, (LIVE_AUTOMATION, true, abi.encode(tasks))));
        s[1] = Execution(
            LIVE_GATE, 0, abi.encodeCall(MortiseGate.setAdapterAccess, (LIVE_AUTOMATION, LIVE_WETH_ADAPTER, true))
        );
        s[2] = Execution(
            LIVE_GATE,
            0,
            abi.encodeCall(MortiseGate.setMarket, (LIVE_WETH_ADAPTER, bytes32(uint256(uint160(WETH))), true))
        );
        s[3] = Execution(
            LIVE_GATE, 0, abi.encodeCall(MortiseGate.setCap, (LIVE_AUTOMATION, ETH, uint128(1 ether), uint64(1 days)))
        );
        if (named) s[4] = Execution(LIVE_GATE, 0, abi.encodeCall(MortiseGate.setAgent, (lease, type(uint64).max)));
    }

    function test_LeaseTriggersTheAutomationModuleAsItsKeeper() public {
        (bytes32 anchor, bytes32[] memory values) = _chain(13, keccak256("seed 13"));
        MortiseAgentLeaseV2 lease = _newLease(13, anchor, 0);
        _root(_keeperCalls(address(lease), true));

        // Before any renewal the lease cannot trigger.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, uint64(0)));
        lease.trigger(LIVE_AUTOMATION);

        lease.renew(_one(values[0]));
        uint256 before = _wethOf(vault);
        vm.prank(operator);
        lease.trigger(LIVE_AUTOMATION);
        assertEq(_wethOf(vault), before + 0.2 ether, "the task ran for its keeper");

        // The module matches its keeper by address: the operator's own key is not the keeper.
        vm.warp(block.timestamp + 1 days);
        vm.prank(operator);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        gate.trigger(vault, LIVE_AUTOMATION);

        // The lease has expired by now: renewing lets it trigger the next run.
        uint64 until = lease.leaseUntil();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, until));
        lease.trigger(LIVE_AUTOMATION);
        lease.renew(_one(values[1]));
        vm.prank(operator);
        lease.trigger(LIVE_AUTOMATION);
        assertEq(_wethOf(vault), before + 0.4 ether, "second run");
    }

    /// @dev Found in review (L1): the first lease kept triggering its module after setAgent(lease, 0), because the
    /// Gate's trigger does not check agents. V2 checks itself, so removing the agent stops both paths at once.
    function test_SetAgentZeroCutsTheKeeperPathOffToo() public {
        (bytes32 anchor, bytes32[] memory values) = _chain(18, keccak256("seed 18"));
        MortiseAgentLeaseV2 lease = _newLease(18, anchor, 0);
        _root(_keeperCalls(address(lease), true));
        lease.renew(_one(values[0]));
        uint256 before = _wethOf(vault);
        vm.prank(operator);
        lease.trigger(LIVE_AUTOMATION);
        assertEq(_wethOf(vault), before + 0.2 ether, "ran while named");

        _rootSingle(LIVE_GATE, abi.encodeCall(MortiseGate.setAgent, (address(lease), uint64(0))));
        vm.warp(block.timestamp + 1 days);
        lease.renew(_one(values[1]));
        assertTrue(lease.isLive(), "the lease itself is live");
        vm.prank(operator);
        vm.expectRevert(MortiseAgentLeaseV2.NotAgent.selector);
        lease.trigger(LIVE_AUTOMATION);
        assertEq(_wethOf(vault), before + 0.2 ether, "nothing ran after the cut-off");
    }

    /// @dev A keeper the vault never named as an agent does not trigger either.
    function test_KeeperLeaseNotNamedCannotTrigger() public {
        (bytes32 anchor, bytes32[] memory values) = _chain(19, keccak256("seed 19"));
        MortiseAgentLeaseV2 lease = _newLease(19, anchor, 0);
        _root(_keeperCalls(address(lease), false));
        lease.renew(_one(values[0]));
        vm.prank(operator);
        vm.expectRevert(MortiseAgentLeaseV2.NotAgent.selector);
        lease.trigger(LIVE_AUTOMATION);
    }

    /*//////////////////////////////////////////////////////////////
                                 FACTORY
    //////////////////////////////////////////////////////////////*/

    function test_LeaseCanBeNamedBeforeItExists() public {
        (bytes32 anchor, bytes32[] memory values) = _chain(14, keccak256("seed 14"));
        address predicted = leases.predict(vault, operator, 14, STEP, AHEAD, anchor, 0);
        assertEq(predicted.code.length, 0, "not deployed");
        _root(_naming(predicted));
        assertTrue(gate.isAgent(vault, predicted), "named before it exists");

        address made = leases.create(vault, operator, 14, STEP, AHEAD, anchor, 0);
        assertEq(made, predicted, "deployed where predicted");
        assertEq(leases.create(vault, operator, 14, STEP, AHEAD, anchor, 0), made, "create again returns it");

        MortiseAgentLeaseV2 lease = MortiseAgentLeaseV2(made);
        assertEq(lease.GATE(), LIVE_GATE, "gate");
        assertEq(lease.VAULT(), vault, "vault");
        assertEq(lease.OPERATOR(), operator, "operator");
        assertEq(lease.NUMBER(), 14, "number");
        assertEq(lease.tip(), anchor, "anchor");
        assertEq(lease.TERMS(), _terms(address(leases), 14, STEP), "terms");
        assertEq(lease.renewHash(values[0]), anchor, "the chain matches the contract's hash");

        lease.renew(_one(values[0]));
        vm.prank(operator);
        lease.execute(_wrap(0.1 ether));

        // Other terms give another address.
        assertTrue(leases.predict(vault, operator, 14, STEP, AHEAD, anchor, bytes32(uint256(1))) != made, "kill");
        assertTrue(leases.predict(vault, operator, 15, STEP, AHEAD, anchor, 0) != made, "number");
    }

    function test_LeaseTermsAreChecked() public {
        bytes32 a = keccak256("anchor");
        vm.expectRevert(MortiseAgentLeaseV2.ZeroAddress.selector);
        new MortiseAgentLeaseV2(address(0), vault, operator, 1, STEP, AHEAD, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.ZeroAddress.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, address(0), operator, 1, STEP, AHEAD, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.ZeroAddress.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, address(0), 1, STEP, AHEAD, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.ZeroAnchor.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, STEP, AHEAD, 0, 0);
        vm.expectRevert(MortiseAgentLeaseV2.BadTerms.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 1 hours - 1, 1 days, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.BadTerms.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 7 days + 1, 30 days, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.BadTerms.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 2 days, 2 days - 1, a, 0);
        vm.expectRevert(MortiseAgentLeaseV2.BadTerms.selector);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 1 days, 30 days + 1, a, 0);
        // The edges are accepted.
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 1 hours, 1 hours, a, 0);
        new MortiseAgentLeaseV2(LIVE_GATE, vault, operator, 1, 7 days, 30 days, a, 0);
        vm.expectRevert(MortiseAgentLeaseFactoryV2.ZeroAddress.selector);
        new MortiseAgentLeaseFactoryV2(address(0));
    }

    function test_LeaseTakesNoEth() public {
        (MortiseAgentLeaseV2 lease,) = _liveLease(16);
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(lease).call{value: 1}("");
        assertFalse(ok, "no receive");
        (ok,) = address(lease).call{value: 1}(abi.encodeCall(MortiseAgentLeaseV2.renew, (new bytes32[](0))));
        assertFalse(ok, "renew is not payable");
        assertEq(address(lease).balance, 0, "no balance");
    }

    /*//////////////////////////////////////////////////////////////
                                   GAS
    //////////////////////////////////////////////////////////////*/

    function test_GasOfRenewalAndAction() public {
        (bytes32 anchor, bytes32[] memory values) = _chain(17, keccak256("seed 17"));
        MortiseAgentLeaseV2 lease = _newLease(17, anchor, 0);
        _root(_naming(address(lease)));

        uint256 g = gasleft();
        lease.renew(_one(values[0]));
        uint256 firstRenew = g - gasleft();
        vm.warp(block.timestamp + 1 hours);
        g = gasleft();
        lease.renew(_one(values[1]));
        uint256 laterRenew = g - gasleft();

        vm.prank(operator);
        g = gasleft();
        lease.execute(_wrap(0.1 ether));
        uint256 viaLease = g - gasleft();

        emit log_named_uint("gas: first renewal (one value, cold slots)", firstRenew);
        emit log_named_uint("gas: later renewal (one value)", laterRenew);
        emit log_named_uint("gas: lease.execute wrapping 0.1 ETH", viaLease);
        assertLt(laterRenew, 50_000, "a renewal stays small");
    }
}
