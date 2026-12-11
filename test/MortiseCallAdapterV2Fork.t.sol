// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {BellwetherGuard} from "../src/BellwetherGuard.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseBuybackBurner} from "../src/MortiseBuybackBurner.sol";
import {MortiseAgentLeaseV2, MortiseAgentLeaseFactoryV2} from "../src/MortiseAgentLeaseV2.sol";
import {CallSpec, ArgRule, Check, Step} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterV2, MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";
import {MortiseDeploy} from "../script/MortiseDeploy.s.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

interface IOwnable2StepV2 {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function transferOwnership(address newOwner) external;
    function acceptOwnership() external;
}

interface IMortiseSupply {
    function totalSupply() external view returns (uint256);
}

/// @notice A keeper bot for the live buyback burner through MortiseCallAdapterV2 and MortiseAgentLeaseV2, both from
/// the factories the deployment script makes on a Robinhood Chain fork, with the reserved list it gives them. The
/// vault is born locked with Lock v2 and takes the burner over from Mortise's admin vault.
contract MortiseCallAdapterV2ForkTest is QuantumLockV2Base {
    using stdStorage for StdStorage;

    // Mortise's own admin vault, owner of the buyback burner.
    address internal constant ADMIN_VAULT = 0xf2c7a012FC08f1643B238D3B26FbE3EA7F5dA50C;
    address internal constant ETH = address(0);
    // Safe7579 ExecutionFailed(): how a call inside the vault's batch reverts back to the Gate.
    bytes4 internal constant EXECUTION_FAILED = 0xacfdb444;
    string internal constant SLH_KEY = "partner-slh";
    uint64 internal constant STEP = 1 days;
    uint64 internal constant AHEAD = 7 days;
    uint256 internal constant LINKS = 8;

    MortiseQuantumCheckV2 internal check;
    MortisePauseGuard internal pauseGuard;
    BellwetherLadder internal ladder;
    BellwetherGuard internal guard;
    MortiseBuybackBurner internal burner;
    MortiseAgentLeaseFactoryV2 internal leases;
    MortiseCallAdapterFactoryV2 internal adapters;
    string internal json;
    address internal operator;
    // The next HSS leaf of the "owner" key: q0 * 1024 + q1.
    uint256 internal nextLeaf;
    bytes32[] internal leaseValues;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _loadQuantumKeys();
        json = vm.readFile("deployments/4663.json");
        lock = MortiseQuantumLockV2(_live("lockV2"));
        gate = MortiseGate(_live("gate"));
        subVaults = MortiseSubVaults(_live("subVaults"));
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = MortiseFactory(_live("lockV2Factory"));
        check = MortiseQuantumCheckV2(_live("lockV2Check"));
        slh = SlhDsaVerifier(_live("slhDsa128s"));
        pauseGuard = MortisePauseGuard(_live("pauseGuard"));
        ladder = BellwetherLadder(payable(_live("bellwetherLadder")));
        guard = BellwetherGuard(_live("bellwetherGuard"));
        burner = MortiseBuybackBurner(payable(_live("burner")));

        // The new factories as the live run makes them: same owner and fee recipient, so the same reserved list.
        MortiseDeploy.Deployment memory d = new MortiseDeploy()
            .deploy(vm.parseJsonAddress(json, ".routerOwner"), vm.parseJsonAddress(json, ".feeRecipient"));
        assertEq(d.gate, address(gate), "the script keeps the live Gate");
        assertEq(d.burner, address(burner), "the script keeps the live burner");
        leases = MortiseAgentLeaseFactoryV2(d.agentLeasesV2);
        adapters = MortiseCallAdapterFactoryV2(d.callAdaptersV2);
        assertFalse(adapters.isReserved(address(burner)), "the burner is not reserved");
        assertTrue(adapters.isReserved(address(gate)), "the Gate is reserved");

        (root, rootPk) = makeAddrAndKey("root");
        operator = makeAddr("operator");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", SLH_KEY), uint256(keccak256("mortise keeper v2")));
        vm.deal(vault, 10 ether);
        assertTrue(check.isLocked(vault), "born locked");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    /// @dev One root operation signed with the wallet key, the next HSS leaf and the SLH-DSA key.
    function _rootBoth(bytes memory callData) internal {
        _rootRunsWith(vault, callData, "owner", nextLeaf / 1024, nextLeaf % 1024, SLH_KEY, "");
        ++nextLeaf;
    }

    function _rootCall(address target, bytes memory data) internal {
        _rootBoth(_single(target, data));
    }

    function _chain(uint256 number, bytes32 seed) internal view returns (bytes32 anchor, bytes32[] memory values) {
        bytes32 terms = keccak256(abi.encode(address(leases), address(gate), vault, operator, number, STEP, AHEAD));
        bytes32[] memory forward = new bytes32[](LINKS + 1);
        forward[0] = seed;
        for (uint256 i = 1; i <= LINKS; ++i) {
            forward[i] = keccak256(
                abi.encode(keccak256("mortise/lease/renew/v1"), block.chainid, terms, bytes32(0), forward[i - 1])
            );
        }
        anchor = forward[LINKS];
        values = new bytes32[](LINKS);
        for (uint256 i; i < LINKS; ++i) {
            values[i] = forward[LINKS - 1 - i];
        }
    }

    function _oneLink(bytes32 a) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](1);
        l[0] = a;
    }

    /// @dev The burner's keeper list: buyAndBurn with at most 0.01 ETH and at least 1 MORTISE out, once an hour;
    /// burnBalance; and funding the burner with up to 0.05 ETH of the vault's ETH.
    function _burnerSpecs() internal view returns (CallSpec[] memory specs) {
        specs = new CallSpec[](3);
        specs[0].target = address(burner);
        specs[0].selector = MortiseBuybackBurner.buyAndBurn.selector;
        specs[0].words = 2;
        specs[0].minInterval = 1 hours;
        specs[0].args = new ArgRule[](3);
        specs[0].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(0.01 ether)));
        specs[0].args[1] = ArgRule(1, Check.AtLeast, bytes32(uint256(1)));
        specs[0].args[2] = ArgRule(1, Check.AtMost, bytes32(type(uint256).max));
        specs[1].target = address(burner);
        specs[1].selector = MortiseBuybackBurner.burnBalance.selector;
        specs[2].target = address(burner);
        specs[2].maxValue = 0.05 ether;
    }

    /// @dev The vault takes the live burner over from Mortise's admin vault, creates the keeper adapter and names a
    /// lease for the operator: buyAndBurn and funding turned on, burnBalance left off, 0.05 ETH a day.
    function _botSetUp() internal returns (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) {
        assertEq(burner.owner(), ADMIN_VAULT, "owner at FORK_BLOCK");
        vm.prank(ADMIN_VAULT);
        burner.transferOwnership(vault);
        _rootCall(address(burner), abi.encodeCall(IOwnable2StepV2.acceptOwnership, ()));
        assertEq(burner.owner(), vault, "vault owns the burner");

        adapter = MortiseCallAdapterV2(adapters.create(_burnerSpecs(), new address[](0), bytes32("burner keeper")));
        assertTrue(adapters.isAdapter(address(adapter)));
        (bytes32 anchor, bytes32[] memory values) = _chain(1, keccak256("burner keeper chain"));
        lease = MortiseAgentLeaseV2(leases.create(vault, operator, 1, STEP, AHEAD, anchor, 0));
        leaseValues = values;

        Execution[] memory s = new Execution[](5);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (address(lease), type(uint64).max)));
        s[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(adapter), true))
        );
        s[2] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(0), true))
        );
        s[3] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(2), true))
        );
        s[4] = Execution(
            address(gate),
            0,
            abi.encodeCall(MortiseGate.setCap, (address(lease), ETH, uint128(0.05 ether), uint64(1 days)))
        );
        _rootBoth(_batch(s));
        assertTrue(gate.isAgent(vault, address(lease)), "lease named");
        lease.renew(_oneLink(values[0]));
    }

    function _act(MortiseAgentLeaseV2 lease, address adapter, Step[] memory steps) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, abi.encode(steps));
        vm.prank(operator);
        lease.execute(actions);
    }

    function _actReverts(MortiseAgentLeaseV2 lease, address adapter, Step[] memory steps, bytes memory reason)
        internal
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, abi.encode(steps));
        vm.prank(operator);
        vm.expectRevert(reason);
        lease.execute(actions);
    }

    function _step(uint256 spec, uint256 value, bytes memory args) internal pure returns (Step[] memory s) {
        s = new Step[](1);
        s[0] = Step(spec, value, args);
    }

    function _buy(uint256 ethIn, uint256 minOut) internal pure returns (Step[] memory) {
        return _step(0, 0, abi.encode(ethIn, minOut));
    }

    /*//////////////////////////////////////////////////////////////
                       A BOT THROUGH THE LEASE AND ADAPTER
    //////////////////////////////////////////////////////////////*/

    function test_BotRunsTheListedFunctionsThroughTheLease() public {
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _botSetUp();
        IMortiseSupply mortise = IMortiseSupply(burner.MORTISE());
        uint256 supply = mortise.totalSupply();
        uint256 vaultEth = vault.balance;
        uint256 burnerEth = address(burner).balance;

        // One action: fund the burner with 0.01 ETH of the vault's, then buy and burn with it.
        Step[] memory steps = new Step[](2);
        steps[0] = Step(2, 0.01 ether, "");
        steps[1] = Step(0, 0, abi.encode(uint256(0.01 ether), uint256(1)));
        _act(lease, address(adapter), steps);
        assertEq(vault.balance, vaultEth - 0.01 ether, "vault paid 0.01 ETH");
        assertEq(address(burner).balance, burnerEth, "burner spent what it was sent");
        assertLt(mortise.totalSupply(), supply, "MORTISE burned");
        assertEq(gate.cap(vault, address(lease), ETH).used, 0.01 ether, "charged to the lease's ETH cap");
        assertEq(adapter.lastCall(vault, 0), block.timestamp, "the vault marked the call");
        assertEq(burner.owner(), vault, "the bot cannot move ownership");

        // Within the hour the function is refused.
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseCallAdapterV2.TooSoon.selector, 0, block.timestamp + 1 hours)
        );
        vm.warp(block.timestamp + 1 hours);
        vm.deal(address(burner), address(burner).balance + 0.001 ether);
        _act(lease, address(adapter), _buy(0.001 ether, 1));
        assertEq(adapter.lastCall(vault, 0), block.timestamp);
    }

    function test_BotStopsWhenTheLeaseRunsOutOrIsCutOff() public {
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _botSetUp();
        vm.deal(address(burner), address(burner).balance + 0.002 ether);
        uint64 until = lease.leaseUntil();
        vm.warp(until);
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, until)
        );
        // The owner reveals the next value and the bot acts again.
        lease.renew(_oneLink(leaseValues[1]));
        _act(lease, address(adapter), _buy(0.001 ether, 1));

        // Removing the agent stops it at once.
        _rootCall(address(gate), abi.encodeCall(MortiseGate.setAgent, (address(lease), uint64(0))));
        vm.warp(block.timestamp + 1 hours);
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(lease))
        );
    }

    function test_CallsOutsideTheListAreRefused() public {
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _botSetUp();
        vm.deal(address(burner), address(burner).balance + 0.1 ether);

        // A listed function the vault did not turn on, even with open markets for the lease on this adapter.
        _rootCall(address(gate), abi.encodeCall(MortiseGate.setOpenMarkets, (address(lease), address(adapter), true)));
        _actReverts(
            lease,
            address(adapter),
            _step(1, 0, ""),
            abi.encodeWithSelector(MortiseCallAdapterV2.NotEnabled.selector, 1)
        );
        // Arguments outside their limits.
        _actReverts(
            lease,
            address(adapter),
            _buy(0.01 ether + 1, 1),
            abi.encodeWithSelector(MortiseCallAdapterV2.ArgNotAllowed.selector, 0, 0)
        );
        _actReverts(
            lease,
            address(adapter),
            _buy(0.01 ether, 0),
            abi.encodeWithSelector(MortiseCallAdapterV2.ArgNotAllowed.selector, 0, 1)
        );
        // ETH above the call limit, then above the lease's daily cap.
        _actReverts(
            lease,
            address(adapter),
            _step(2, 0.05 ether + 1, ""),
            abi.encodeWithSelector(MortiseCallAdapterV2.ValueTooHigh.selector, 2, 0.05 ether + 1)
        );
        _act(lease, address(adapter), _step(2, 0.05 ether, ""));
        _actReverts(
            lease,
            address(adapter),
            _step(2, 1, ""),
            abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, uint256(0.05 ether + 1), uint256(0.05 ether))
        );
        // The operator's own key is not an agent.
        Action[] memory direct = new Action[](1);
        direct[0] = Action(address(adapter), abi.encode(_buy(0.001 ether, 1)));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, operator));
        gate.execute(vault, direct);
        // No instance can list the burner's ownership handover, the Gate, or the lease itself.
        CallSpec[] memory bad = new CallSpec[](1);
        bad[0].target = address(burner);
        bad[0].selector = MortiseBuybackBurner.transferOwnership.selector;
        bad[0].words = 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseCallAdapterV2.RefusedSelector.selector, MortiseBuybackBurner.transferOwnership.selector
            )
        );
        adapters.create(bad, new address[](0), bytes32(0));
        bad[0].words = 0;
        bad[0].selector = MortiseBuybackBurner.burnBalance.selector;
        bad[0].target = address(gate);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapterV2.ReservedTarget.selector, address(gate)));
        adapters.create(bad, new address[](0), bytes32(0));
        bad[0].target = address(lease);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapterV2.ReservedTarget.selector, address(lease)));
        adapters.create(bad, new address[](0), bytes32(0));
        assertEq(burner.owner(), vault);
    }

    function test_BellwetherPausesTheBotNotTheRoot() public {
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _botSetUp();
        Execution[] memory join = new Execution[](3);
        join[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (address(pauseGuard))));
        join[1] =
            Execution(address(pauseGuard), 0, abi.encodeCall(MortisePauseGuard.setWatcher, (address(guard), true)));
        join[2] = Execution(address(guard), 0, abi.encodeCall(BellwetherGuard.setLevel, (uint8(2))));
        _rootBoth(_batch(join));
        assertEq(guard.levelOf(vault), 2);

        // The ladder's highest fallen rung reaches 176 bits: signal 2.
        stdstore.target(address(ladder)).sig("highestFallenBits()").checked_write(uint256(176));
        assertGe(ladder.signal(), 2, "signal at the vault's level");
        vm.prank(makeAddr("anyone"));
        guard.trigger(vault);
        assertTrue(gate.isPaused(vault), "paused by the trigger");

        vm.deal(address(burner), address(burner).balance + 0.01 ether);
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault)
        );

        // The admin path keeps working: the root runs the burner itself, then lifts the pause.
        uint256 supply = IMortiseSupply(burner.MORTISE()).totalSupply();
        _rootCall(address(burner), abi.encodeCall(MortiseBuybackBurner.buyAndBurn, (0.001 ether, 1)));
        assertLt(IMortiseSupply(burner.MORTISE()).totalSupply(), supply, "root bought and burned while paused");
        _rootCall(address(gate), abi.encodeCall(MortiseGate.unpause, ()));
        assertFalse(gate.isPaused(vault));
        _act(lease, address(adapter), _buy(0.001 ether, 1));
    }
}
