// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/console2.sol";
import {stdStorage, StdStorage} from "forge-std/StdStorage.sol";
import {Vm} from "forge-std/Vm.sol";
import {LibString} from "solady/utils/LibString.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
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
import {MortiseAgentLease, MortiseAgentLeaseFactory} from "../src/MortiseAgentLease.sol";
import {
    MortiseCallAdapter,
    MortiseCallAdapterFactory,
    CallSpec,
    ArgRule,
    Check,
    Step
} from "../src/adapters/MortiseCallAdapter.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

interface IOwnable2Step {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function transferOwnership(address newOwner) external;
    function acceptOwnership() external;
}

interface IUups {
    function upgradeToAndCall(address implementation, bytes calldata data) external payable;
}

/// A UUPS factory that upgrades in two steps: the owner proposes, then upgrades once UPGRADE_TIMELOCK has passed.
interface IProposedUpgrade {
    function proposeUpgrade(address implementation) external;
    function UPGRADE_TIMELOCK() external view returns (uint256);
}

interface IAccessControl {
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
    function renounceRole(bytes32 role, address account) external;
}

interface IAccessControlDefaultAdminRules {
    function defaultAdmin() external view returns (address);
    function defaultAdminDelay() external view returns (uint48);
    function beginDefaultAdminTransfer(address newAdmin) external;
    function acceptDefaultAdminTransfer() external;
}

interface IMortiseToken {
    function totalSupply() external view returns (uint256);
}

/// OpenZeppelin 5 ProxyAdmin: a single-step Ownable that upgrades transparent proxies.
interface IProxyAdmin {
    error OwnableUnauthorizedAccount(address account);

    function owner() external view returns (address);
    function transferOwnership(address newOwner) external;
    function upgradeAndCall(address proxy, address implementation, bytes calldata data) external payable;
    function UPGRADE_INTERFACE_VERSION() external view returns (string memory);
}

/// UpgradeableBeacon: a single-step Ownable that sets the implementation every BeaconProxy behind it runs.
interface IUpgradeableBeacon {
    function owner() external view returns (address);
    function implementation() external view returns (address);
    function transferOwnership(address newOwner) external;
    function upgradeTo(address newImplementation) external;
}

/// OpenZeppelin 5 TimelockController.
interface ITimelockController {
    error AccessControlUnauthorizedAccount(address account, bytes32 neededRole);

    function getMinDelay() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function schedule(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external;
    function scheduleBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external;
    function execute(address target, uint256 value, bytes calldata payload, bytes32 predecessor, bytes32 salt)
        external
        payable;
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external payable;
    function cancel(bytes32 id) external;
    function hashOperation(address target, uint256 value, bytes calldata data, bytes32 predecessor, bytes32 salt)
        external
        pure
        returns (bytes32);
    function isOperationPending(bytes32 id) external view returns (bool);
    function isOperationDone(bytes32 id) external view returns (bool);
}

/// @notice Mortise for Protocols on a Robinhood Chain fork: real protocol contracts move their admin to a vault born
/// locked with Lock v2 (wallet key, HSS and SLH-DSA), and a bot acts through a lease, the live Gate and a
/// MortiseCallAdapter. Owners and admins are read from chain at FORK_BLOCK; a failed check there means the live
/// contract is not what these gates assume.
contract MortiseCallAdapterForkTest is QuantumLockV2Base {
    using stdStorage for StdStorage;

    // Two Ownable2Step contracts with the same owner, one key (G1, block 134355211).
    address internal constant TWO_STEP_A = 0x2B64C08086EDe360BA8F25Ea8e7201cade96d7A7;
    address internal constant TWO_STEP_B = 0x8E3620a754E71C04497E2A9d3Bb745B27E6d784f;
    address internal constant TWO_STEP_AB_OWNER = 0xFE1B4B202C612CEa2D52796CB2be2598BbfC50Fc;
    // An Ownable2Step contract owned by one key.
    address internal constant TWO_STEP_C = 0x8722779110FC73d9d6f189843FC48F7cd04238BC;
    address internal constant TWO_STEP_C_OWNER = 0x7FA91F28519b17AeD437e1cf1ee46f5ADf359EdD;
    // A launch factory behind a UUPS proxy, owned by a Safe 2-of-3.
    address internal constant UUPS_FACTORY = 0x134216dE473810945cD63d6c874e7a5c42E64ced;
    address internal constant UUPS_IMPL = 0xeaC1EBBAc47A044EfcfD82bD337C0e23ad59d7a0;
    address internal constant UUPS_SAFE = 0x263ed295dAFaE1d9AAdD6E56c4B6F9f38eE019Dd;
    // A vault contract administered through AccessControl.
    address internal constant ROLE_TARGET = 0x7EF6C1C8e60E93dBb7332572FA912d32Ef551c8c;
    // Mortise's own admin vault, owner of the buyback burner.
    address internal constant ADMIN_VAULT = 0xf2c7a012FC08f1643B238D3B26FbE3EA7F5dA50C;
    // G9 scan, 10 Dec 2026: an OpenZeppelin 5.0.0 ProxyAdmin owned by one key, with one transparent proxy.
    address internal constant KEY_PROXY_ADMIN = 0x241966a3D309E06733cF29B6f8AFf713bCe18b0c;
    address internal constant KEY_PROXY_ADMIN_OWNER = 0x4cC50Fe62d4AE2D76572778aA9e5573dD95B0f98;
    address internal constant KEY_PROXY = 0xeb8bE1B1e8982b23dFCC58fD4a18dC5380Cfc378;
    address internal constant KEY_PROXY_IMPL = 0x1Ee3c6ec591f59d9c8Ad0B1536918508D9d002A1;
    // G9 scan: an UpgradeableBeacon with 411 beacon proxies, owned by one key with a single-step owner.
    address internal constant KEY_BEACON = 0x684B641e6BA1e312699198493ce23b850733C1FA;
    address internal constant KEY_BEACON_OWNER = 0xd6e2c0Cec745F153D20cf18cAB3Ba240ded64f2E;
    address internal constant KEY_BEACON_PROXY = 0x8b737037418eB9D7842982c5668FBc6d14e5af38;
    address internal constant KEY_BEACON_IMPL = 0x2B59544502936C2A19400E91f3719854Ba7c0E52;
    // G9 scan: a TimelockController (30-day delay) whose roles one key holds; it owns this ProxyAdmin.
    address internal constant TIMELOCK_CONTROLLER = 0xb9e9e0E4c1Ad07104F117e05A7fE5E943d7D1527;
    address internal constant TIMELOCK_PROXY_ADMIN = 0x470400a6C7e4C7d2CB1260d961536f5ABdD19bC6;
    address internal constant TIMELOCK_PROXY = 0xd9f75599CAaE8eD8F7dAd216CB989C35F64c00F8;
    address internal constant TIMELOCK_PROXY_IMPL = 0xCF7bFa7aeab060F1954B72aBCB68a0c37e4d8E86;

    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    bytes32 internal constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
    bytes32 internal constant CANCELLER_ROLE = keccak256("CANCELLER_ROLE");
    bytes32 internal constant UPGRADED = keccak256("Upgraded(address)");
    bytes32 internal constant USER_OP_EVENT =
        keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    bytes32 internal constant USER_OP_REVERT = keccak256("UserOperationRevertReason(bytes32,address,uint256,bytes)");
    bytes32 internal constant DEFAULT_ADMIN_ROLE = bytes32(0);
    bytes32 internal constant ROLE_GRANTED = keccak256("RoleGranted(bytes32,address,address)");
    bytes32 internal constant ROLE_ADMIN_CHANGED = keccak256("RoleAdminChanged(bytes32,bytes32,bytes32)");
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
    MortiseAgentLeaseFactory internal leases;
    MortiseBuybackBurner internal burner;
    MortiseCallAdapterFactory internal adapters;
    string internal json;
    address internal operator;
    // The next HSS leaf of the "owner" key: q0 * 1024 + q1.
    uint256 internal nextLeaf;
    // Accounts ever granted the G3 target's default admin role, found by the log scan in G3.
    address[] internal grantees;
    mapping(address => bool) internal granted;
    // Roles whose admin was set to anything but the default admin role.
    uint256 internal otherRoleAdmins;
    uint256 internal logCalls;
    // The lease's renewal values, revealed in order.
    bytes32[] internal leaseValues;
    // The Robinhood Chain block of the fork. block.number reads the L1 block on this Arbitrum chain.
    uint256 internal forkBlock;
    // Accounts ever granted any role of a G9 target, and roles given an admin other than the default admin role.
    address[] internal roleAccounts;
    mapping(address => bool) internal roleAccountSeen;
    uint256 internal roleAdminChanges;
    // Timelock roles held at FORK_BLOCK (role and holder, pairwise), and the holders that schedule and execute.
    bytes32[] internal heldRoles;
    address[] internal heldBy;
    address internal proposer;
    address internal executor;

    function setUp() public override {
        forkBlock = vm.envUint("FORK_BLOCK");
        vm.createSelectFork(vm.rpcUrl("robinhood"), forkBlock);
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
        leases = MortiseAgentLeaseFactory(_live("agentLeases"));
        burner = MortiseBuybackBurner(payable(_live("burner")));
        adapters = new MortiseCallAdapterFactory(address(gate));

        (root, rootPk) = makeAddrAndKey("root");
        operator = makeAddr("operator");
        bundler = makeAddr("bundler");
        // The protocol's admin vault: wallet key plus both post-quantum schemes, as Mortise's own admin vault.
        vault = factory.createVault(_v2Root(root, "owner", SLH_KEY), uint256(keccak256("mortise for protocols")));
        vm.deal(vault, 10 ether);
        assertTrue(check.isLocked(vault), "born locked");
        // The live contracts are wired to each other as these tests assume.
        assertEq(leases.GATE(), address(gate), "leases use the live Gate");
        assertEq(address(guard.PAUSE_GUARD()), address(pauseGuard), "guard pauses through the pause guard");
        assertEq(address(guard.LADDER()), address(ladder), "guard reads the live ladder");
        assertEq(pauseGuard.GATE(), address(gate), "pause guard pauses the live Gate");
        console2.log("fork block", forkBlock);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    /// @dev One root operation signed with the wallet key, the next HSS leaf and the SLH-DSA key.
    function _rootBoth(bytes memory callData) internal returns (uint256 gasUsed) {
        gasUsed = _rootRunsWith(vault, callData, "owner", nextLeaf / 1024, nextLeaf % 1024, SLH_KEY, "");
        ++nextLeaf;
    }

    function _rootCalls(Execution[] memory calls) internal returns (uint256) {
        return _rootBoth(_batch(calls));
    }

    function _rootCall(address target, bytes memory data) internal returns (uint256) {
        return _rootBoth(_single(target, data));
    }

    /// @dev An EOA, or an EIP-7702 account (0xef0100 followed by the delegate).
    function _isKeyAccount(address a) internal view returns (bool) {
        bytes memory code = a.code;
        return code.length == 0 || (code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00);
    }

    function _pendingOwner(address target) internal view returns (bool has, address pending) {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodeCall(IOwnable2Step.pendingOwner, ()));
        if (ok && ret.length == 32) return (true, abi.decode(ret, (address)));
    }

    /// @dev Moves an Ownable2Step contract from its owner to the vault: the owner starts, the root accepts.
    function _takeOver2Step(address target, address currentOwner) internal {
        assertEq(IOwnable2Step(target).owner(), currentOwner, "owner at FORK_BLOCK");
        vm.prank(currentOwner);
        IOwnable2Step(target).transferOwnership(vault);
        assertEq(IOwnable2Step(target).pendingOwner(), vault, "vault pending");
        assertEq(IOwnable2Step(target).owner(), currentOwner, "nothing moves before the vault accepts");
        _rootCall(target, abi.encodeCall(IOwnable2Step.acceptOwnership, ()));
        assertEq(IOwnable2Step(target).owner(), vault, "vault owns it");
        assertEq(IOwnable2Step(target).pendingOwner(), address(0), "nothing pending");
    }

    /// @dev The root hands a contract back to `to`, which accepts: control is never locked in.
    function _handBack(address target, address to) internal {
        _rootCall(target, abi.encodeCall(IOwnable2Step.transferOwnership, (to)));
        assertEq(IOwnable2Step(target).pendingOwner(), to, "handed back by the root");
        vm.prank(to);
        IOwnable2Step(target).acceptOwnership();
        assertEq(IOwnable2Step(target).owner(), to, "back with its old owner");
    }

    /// @dev The block that created `target`: the first block where it has code.
    function _creationBlock(address target) internal returns (uint256 lo) {
        uint256 hi = forkBlock;
        assertGt(_codeSizeAt(target, hi), 0, "code at FORK_BLOCK");
        lo = 0;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_codeSizeAt(target, mid) == 0) lo = mid + 1;
            else hi = mid;
        }
    }

    function _codeSizeAt(address target, uint256 blockNumber) internal returns (uint256) {
        string memory params =
            string.concat("[\"", vm.toString(target), "\",\"", LibString.toMinimalHexString(blockNumber), "\"]");
        return vm.rpc("eth_getCode", params).length;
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

    /// @dev The burner's keeper list: buyAndBurn with at most 0.01 ETH and at least 1 MORTISE out, once an
    /// hour; burnBalance; and funding the burner with up to 0.05 ETH of the vault's ETH.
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

    /// @dev The vault takes the live burner over from Mortise's admin vault, creates the keeper adapter and names
    /// a lease for the operator: buyAndBurn and funding turned on, burnBalance left off, 0.05 ETH a day.
    function _botSetUp() internal returns (MortiseCallAdapter adapter, MortiseAgentLease lease) {
        _takeOver2Step(address(burner), ADMIN_VAULT);
        adapter = MortiseCallAdapter(adapters.create(_burnerSpecs(), new address[](0), bytes32("burner keeper")));
        assertTrue(adapters.isAdapter(address(adapter)));
        (bytes32 anchor, bytes32[] memory values) = _chain(1, keccak256("burner keeper chain"));
        lease = MortiseAgentLease(leases.create(vault, operator, 1, STEP, AHEAD, anchor, 0));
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
        _rootCalls(s);
        assertTrue(gate.isAgent(vault, address(lease)), "lease named");
        lease.renew(_oneLink(values[0]));
    }

    function _act(MortiseAgentLease lease, address adapter, Step[] memory steps) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, abi.encode(steps));
        vm.prank(operator);
        lease.execute(actions);
    }

    function _actReverts(MortiseAgentLease lease, address adapter, Step[] memory steps, bytes memory reason) internal {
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
                    G2: OWNABLE2STEP ADMIN TO THE VAULT
    //////////////////////////////////////////////////////////////*/

    function test_G2_TwoContractsWithOneOwnerMoveToTheVault() public {
        assertTrue(_isKeyAccount(TWO_STEP_AB_OWNER), "held by one key at FORK_BLOCK");
        assertEq(IOwnable2Step(TWO_STEP_B).owner(), TWO_STEP_AB_OWNER);
        vm.startPrank(TWO_STEP_AB_OWNER);
        IOwnable2Step(TWO_STEP_A).transferOwnership(vault);
        IOwnable2Step(TWO_STEP_B).transferOwnership(vault);
        vm.stopPrank();

        // One root operation accepts both, as Mortise moved its own contracts on 9 Dec 2026.
        Execution[] memory accept = new Execution[](2);
        accept[0] = Execution(TWO_STEP_A, 0, abi.encodeCall(IOwnable2Step.acceptOwnership, ()));
        accept[1] = Execution(TWO_STEP_B, 0, abi.encodeCall(IOwnable2Step.acceptOwnership, ()));
        _rootCalls(accept);
        assertEq(IOwnable2Step(TWO_STEP_A).owner(), vault);
        assertEq(IOwnable2Step(TWO_STEP_B).owner(), vault);
        assertTrue(check.isLocked(vault), "still locked");

        // The old key no longer controls either contract.
        vm.startPrank(TWO_STEP_AB_OWNER);
        vm.expectRevert();
        IOwnable2Step(TWO_STEP_A).transferOwnership(TWO_STEP_AB_OWNER);
        vm.expectRevert();
        IOwnable2Step(TWO_STEP_B).transferOwnership(TWO_STEP_AB_OWNER);
        vm.stopPrank();

        // A root operation without the post-quantum part is refused, so the wallet key alone does nothing.
        _rootRunsWith(
            vault,
            _single(TWO_STEP_A, abi.encodeCall(IOwnable2Step.transferOwnership, (TWO_STEP_AB_OWNER))),
            "",
            0,
            0,
            "",
            _aa24()
        );
        assertEq(IOwnable2Step(TWO_STEP_A).pendingOwner(), address(0));

        // An admin call from the root: the protocol can always take its contract back.
        _handBack(TWO_STEP_A, TWO_STEP_AB_OWNER);
    }

    function test_G2_Ownable2StepAdminMovesToTheVault() public {
        assertTrue(_isKeyAccount(TWO_STEP_C_OWNER), "held by one key at FORK_BLOCK");
        _takeOver2Step(TWO_STEP_C, TWO_STEP_C_OWNER);
        vm.prank(TWO_STEP_C_OWNER);
        vm.expectRevert();
        IOwnable2Step(TWO_STEP_C).transferOwnership(TWO_STEP_C_OWNER);
        _handBack(TWO_STEP_C, TWO_STEP_C_OWNER);
    }

    /*//////////////////////////////////////////////////////////////
                      G3: ACCESSCONTROL ADMIN TO THE VAULT
    //////////////////////////////////////////////////////////////*/

    /// @dev Collects every account granted the default admin role between `from` and `to`, splitting the range
    /// whenever the RPC refuses it.
    /// Also counts roles whose admin was moved away from the default admin role (RoleAdminChanged).
    function _scanAdminGrants(uint256 from, uint256 to) internal {
        ++logCalls;
        assertLe(logCalls, 4000, "log scan needs too many calls for this RPC");
        bytes32[] memory topics = new bytes32[](0);
        try vm.eth_getLogs(from, to, ROLE_TARGET, topics) returns (Vm.EthGetLogs[] memory logs) {
            for (uint256 i; i < logs.length; ++i) {
                bytes32[] memory t = logs[i].topics;
                if (t.length == 4 && t[0] == ROLE_GRANTED && t[1] == DEFAULT_ADMIN_ROLE) {
                    address a = address(uint160(uint256(t[2])));
                    if (!granted[a]) {
                        granted[a] = true;
                        grantees.push(a);
                    }
                } else if (t.length == 4 && t[0] == ROLE_ADMIN_CHANGED && t[3] != DEFAULT_ADMIN_ROLE) {
                    ++otherRoleAdmins;
                    console2.log("role with its own admin role");
                    console2.logBytes32(t[1]);
                }
            }
        } catch {
            assertLt(from, to, "RPC refused a one-block log query");
            uint256 mid = (from + to) / 2;
            _scanAdminGrants(from, mid);
            _scanAdminGrants(mid + 1, to);
        }
    }

    function test_G3_AccessControlAdminMovesToTheVault() public {
        IAccessControl target = IAccessControl(ROLE_TARGET);
        IAccessControlDefaultAdminRules rulesTarget = IAccessControlDefaultAdminRules(ROLE_TARGET);
        uint256 born = _creationBlock(ROLE_TARGET);
        _scanAdminGrants(born, forkBlock);
        console2.log("G3 target created at block", born);
        console2.log("log queries", logCalls);
        // A role administered by another role could still be granted by that role's holders after the takeover.
        assertEq(otherRoleAdmins, 0, "every role is administered by the default admin role");
        // AccessControl cannot list its members: every account ever granted the role is checked instead.
        address[] memory admins = new address[](grantees.length);
        uint256 n;
        for (uint256 i; i < grantees.length; ++i) {
            if (target.hasRole(DEFAULT_ADMIN_ROLE, grantees[i])) admins[n++] = grantees[i];
        }
        console2.log("default admins at FORK_BLOCK", n);
        for (uint256 i; i < n; ++i) {
            console2.log("default admin", admins[i]);
        }
        assertGt(n, 0, "a default admin at FORK_BLOCK");
        address first = admins[0];

        (bool rules,) = ROLE_TARGET.staticcall(abi.encodeCall(IAccessControlDefaultAdminRules.defaultAdmin, ()));
        console2.log("default admin rules variant", rules);
        if (rules) {
            // AccessControlDefaultAdminRules keeps one default admin: begin, wait the delay, the vault accepts.
            address current = rulesTarget.defaultAdmin();
            vm.prank(current);
            rulesTarget.beginDefaultAdminTransfer(vault);
            vm.warp(block.timestamp + rulesTarget.defaultAdminDelay() + 1);
            _rootCall(ROLE_TARGET, abi.encodeCall(IAccessControlDefaultAdminRules.acceptDefaultAdminTransfer, ()));
            assertEq(rulesTarget.defaultAdmin(), vault, "vault is the default admin");
        } else {
            // Plain AccessControl: one admin grants the vault, then every admin renounces.
            vm.prank(first);
            target.grantRole(DEFAULT_ADMIN_ROLE, vault);
            for (uint256 i; i < n; ++i) {
                vm.prank(admins[i]);
                target.renounceRole(DEFAULT_ADMIN_ROLE, admins[i]);
            }
        }
        assertTrue(target.hasRole(DEFAULT_ADMIN_ROLE, vault), "vault is admin");
        for (uint256 i; i < grantees.length; ++i) {
            assertFalse(target.hasRole(DEFAULT_ADMIN_ROLE, grantees[i]), "no earlier admin keeps the role");
        }

        // Admin calls from the root: grant a role, then revoke it. The old admin can do neither.
        bytes32 role = keccak256("MORTISE_TEST_ROLE");
        address holder = makeAddr("holder");
        _rootCall(ROLE_TARGET, abi.encodeCall(IAccessControl.grantRole, (role, holder)));
        assertTrue(target.hasRole(role, holder), "granted by the root");
        _rootCall(ROLE_TARGET, abi.encodeCall(IAccessControl.revokeRole, (role, holder)));
        assertFalse(target.hasRole(role, holder), "revoked by the root");
        vm.prank(first);
        vm.expectRevert();
        target.grantRole(role, first);

        // The protocol can always take the role back.
        if (rules) {
            _rootCall(ROLE_TARGET, abi.encodeCall(IAccessControlDefaultAdminRules.beginDefaultAdminTransfer, (first)));
            vm.warp(block.timestamp + rulesTarget.defaultAdminDelay() + 1);
            vm.prank(first);
            rulesTarget.acceptDefaultAdminTransfer();
        } else {
            Execution[] memory back = new Execution[](2);
            back[0] = Execution(ROLE_TARGET, 0, abi.encodeCall(IAccessControl.grantRole, (DEFAULT_ADMIN_ROLE, first)));
            back[1] =
                Execution(ROLE_TARGET, 0, abi.encodeCall(IAccessControl.renounceRole, (DEFAULT_ADMIN_ROLE, vault)));
            _rootCalls(back);
        }
        assertTrue(target.hasRole(DEFAULT_ADMIN_ROLE, first), "back with its admin");
        assertFalse(target.hasRole(DEFAULT_ADMIN_ROLE, vault), "the vault let go");
    }

    /*//////////////////////////////////////////////////////////////
                    G4: UPGRADE RIGHTS TO THE VAULT
    //////////////////////////////////////////////////////////////*/

    function test_G4_UupsUpgradeRunsFromTheRoot() public {
        assertEq(
            address(uint160(uint256(vm.load(UUPS_FACTORY, IMPLEMENTATION_SLOT)))), UUPS_IMPL, "UUPS implementation"
        );
        assertEq(IOwnable2Step(UUPS_FACTORY).owner(), UUPS_SAFE, "owned by the Safe");
        vm.prank(UUPS_SAFE);
        IOwnable2Step(UUPS_FACTORY).transferOwnership(vault);
        (bool twoStep, address pending) = _pendingOwner(UUPS_FACTORY);
        console2.log("UUPS factory is Ownable2Step", twoStep);
        if (twoStep && pending == vault) {
            _rootCall(UUPS_FACTORY, abi.encodeCall(IOwnable2Step.acceptOwnership, ()));
        }
        assertEq(IOwnable2Step(UUPS_FACTORY).owner(), vault, "vault owns the factory");

        // The root proposes, waits the timelock and upgrades; the Safe can no longer do either.
        vm.prank(UUPS_SAFE);
        vm.expectRevert();
        IProposedUpgrade(UUPS_FACTORY).proposeUpgrade(UUPS_IMPL);
        _rootCall(UUPS_FACTORY, abi.encodeCall(IProposedUpgrade.proposeUpgrade, (UUPS_IMPL)));
        uint256 wait = IProposedUpgrade(UUPS_FACTORY).UPGRADE_TIMELOCK();
        console2.log("UPGRADE_TIMELOCK", wait);
        vm.warp(block.timestamp + wait + 1);
        vm.roll(block.number + wait + 1);
        vm.prank(UUPS_SAFE);
        vm.expectRevert();
        IUups(UUPS_FACTORY).upgradeToAndCall(UUPS_IMPL, "");
        vm.recordLogs();
        _rootCall(UUPS_FACTORY, abi.encodeCall(IUups.upgradeToAndCall, (UUPS_IMPL, "")));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool upgraded;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == UUPS_FACTORY && logs[i].topics[0] == keccak256("Upgraded(address)")) {
                upgraded = address(uint160(uint256(logs[i].topics[1]))) == UUPS_IMPL;
            }
            if (logs[i].topics[0] == keccak256("UserOperationRevertReason(bytes32,address,uint256,bytes)")) {
                (, bytes memory reason) = abi.decode(logs[i].data, (uint256, bytes));
                console2.log("root operation reverted with");
                console2.logBytes(reason);
            }
        }
        assertTrue(upgraded, "upgrade ran from the root");
        // Upgrading to the same code proves the right to upgrade, not a new implementation.
        assertEq(address(uint160(uint256(vm.load(UUPS_FACTORY, IMPLEMENTATION_SLOT)))), UUPS_IMPL);
        assertEq(IOwnable2Step(UUPS_FACTORY).owner(), vault, "owner kept");

        // The protocol can always take the factory back.
        _rootCall(UUPS_FACTORY, abi.encodeCall(IOwnable2Step.transferOwnership, (UUPS_SAFE)));
        if (twoStep) {
            vm.prank(UUPS_SAFE);
            IOwnable2Step(UUPS_FACTORY).acceptOwnership();
        }
        assertEq(IOwnable2Step(UUPS_FACTORY).owner(), UUPS_SAFE, "back with the Safe");
    }

    /*//////////////////////////////////////////////////////////////
                    G5: A BOT THROUGH A LEASE AND THE ADAPTER
    //////////////////////////////////////////////////////////////*/

    function test_G5_BotRunsTheListedFunctionsThroughTheLease() public {
        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        IMortiseToken mortise = IMortiseToken(burner.MORTISE());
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

        // Within the hour the function is refused, in a later action or the same one.
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 0, block.timestamp + 1 hours)
        );
        uint256 marked = adapter.lastCall(vault, 0);
        vm.warp(block.timestamp + 1 hours);
        vm.deal(address(burner), address(burner).balance + 0.002 ether);
        steps = new Step[](2);
        steps[0] = Step(0, 0, abi.encode(uint256(0.001 ether), uint256(1)));
        steps[1] = Step(0, 0, abi.encode(uint256(0.001 ether), uint256(1)));
        // The second mark refuses inside the vault's batch, which Safe7579 reports as ExecutionFailed().
        supply = mortise.totalSupply();
        _actReverts(lease, address(adapter), steps, abi.encodeWithSelector(EXECUTION_FAILED));
        assertEq(adapter.lastCall(vault, 0), marked, "the whole batch rolled back");
        assertEq(mortise.totalSupply(), supply, "nothing bought");
        _act(lease, address(adapter), _buy(0.001 ether, 1));
        assertEq(adapter.lastCall(vault, 0), block.timestamp);
    }

    function test_G5_SecondActionInOneExecuteIsTooSoon() public {
        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        vm.deal(address(burner), address(burner).balance + 0.002 ether);
        Action[] memory actions = new Action[](2);
        actions[0] = Action(address(adapter), abi.encode(_buy(0.001 ether, 1)));
        actions[1] = Action(address(adapter), abi.encode(_buy(0.001 ether, 1)));
        // The first action marks the vault's clock, so the second one's plan refuses.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 0, block.timestamp + 1 hours));
        lease.execute(actions);
        assertEq(adapter.lastCall(vault, 0), 0, "rolled back");
    }

    function test_G5_BotStopsWhenTheLeaseRunsOut() public {
        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        vm.deal(address(burner), address(burner).balance + 0.001 ether);
        uint64 until = lease.leaseUntil();
        vm.warp(until);
        _actReverts(
            lease,
            address(adapter),
            _buy(0.001 ether, 1),
            abi.encodeWithSelector(MortiseAgentLease.LeaseExpired.selector, until)
        );
        // The owner reveals the next value and the bot acts again.
        lease.renew(_oneLink(leaseValues[1]));
        _act(lease, address(adapter), _buy(0.001 ether, 1));
    }

    function test_G5_CallsOutsideTheListAreRefused() public {
        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        vm.deal(address(burner), address(burner).balance + 0.1 ether);

        // A listed function the vault did not turn on, even with open markets for the lease on this adapter.
        _actReverts(
            lease, address(adapter), _step(1, 0, ""), abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 1)
        );
        _rootCall(address(gate), abi.encodeCall(MortiseGate.setOpenMarkets, (address(lease), address(adapter), true)));
        assertTrue(gate.hasOpenMarkets(vault, address(lease), address(adapter)), "open markets set");
        _actReverts(
            lease, address(adapter), _step(1, 0, ""), abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 1)
        );
        // Arguments outside their limits.
        _actReverts(
            lease,
            address(adapter),
            _buy(0.01 ether + 1, 1),
            abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 0)
        );
        _actReverts(
            lease,
            address(adapter),
            _buy(0.01 ether, 0),
            abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 1)
        );
        // ETH above the call limit, then above the lease's daily cap.
        _actReverts(
            lease,
            address(adapter),
            _step(2, 0.05 ether + 1, ""),
            abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 2, 0.05 ether + 1)
        );
        _act(lease, address(adapter), _step(2, 0.05 ether, ""));
        _actReverts(
            lease,
            address(adapter),
            _step(2, 1, ""),
            abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, uint256(0.05 ether + 1), uint256(0.05 ether))
        );
        // Another adapter the lease was never allowed.
        Action[] memory other = new Action[](1);
        other[0] = Action(_live("weth"), abi.encode(true, uint256(1)));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, _live("weth")));
        lease.execute(other);
        // The operator's own key is not an agent.
        Action[] memory direct = new Action[](1);
        direct[0] = Action(address(adapter), abi.encode(_buy(0.001 ether, 1)));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, operator));
        gate.execute(vault, direct);
        // No instance can list an ownership call at all.
        CallSpec[] memory bad = new CallSpec[](1);
        bad[0].target = address(burner);
        bad[0].selector = MortiseBuybackBurner.transferOwnership.selector;
        bad[0].words = 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseCallAdapter.RefusedSelector.selector, MortiseBuybackBurner.transferOwnership.selector
            )
        );
        adapters.create(bad, new address[](0), bytes32(0));
        assertEq(burner.owner(), vault);
    }

    function test_G5_BellwetherPausesTheBotNotTheRoot() public {
        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        Execution[] memory join = new Execution[](3);
        join[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (address(pauseGuard))));
        join[1] =
            Execution(address(pauseGuard), 0, abi.encodeCall(MortisePauseGuard.setWatcher, (address(guard), true)));
        join[2] = Execution(address(guard), 0, abi.encodeCall(BellwetherGuard.setLevel, (uint8(2))));
        _rootCalls(join);
        assertEq(guard.levelOf(vault), 2);
        assertTrue(check.isLocked(vault), "joining keeps the vault locked");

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
        uint256 supply = IMortiseToken(burner.MORTISE()).totalSupply();
        _rootCall(address(burner), abi.encodeCall(MortiseBuybackBurner.buyAndBurn, (0.001 ether, 1)));
        assertLt(IMortiseToken(burner.MORTISE()).totalSupply(), supply, "root bought and burned while paused");
        _rootCall(address(gate), abi.encodeCall(MortiseGate.unpause, ()));
        assertFalse(gate.isPaused(vault));
        _act(lease, address(adapter), _buy(0.001 ether, 1));
    }

    /*//////////////////////////////////////////////////////////////
         G9: PROXYADMIN, BEACON AND TIMELOCKCONTROLLER ADMINS
    //////////////////////////////////////////////////////////////*/

    /// @dev A root operation that must succeed. handleOps does not revert when the vault's call reverts, so the
    /// EntryPoint's UserOperationEvent is read; the revert reason is logged when there is one.
    function _rootMust(bytes memory callData) internal returns (Vm.Log[] memory logs) {
        vm.recordLogs();
        _rootBoth(callData);
        logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(ENTRY_POINT)) continue;
            if (logs[i].topics[0] == USER_OP_REVERT) {
                (, bytes memory reason) = abi.decode(logs[i].data, (uint256, bytes));
                console2.log("root operation reverted with");
                console2.logBytes(reason);
            }
            if (logs[i].topics[0] == USER_OP_EVENT && address(uint160(uint256(logs[i].topics[2]))) == vault) {
                (, bool success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                assertTrue(success, "root operation succeeded");
                seen = true;
            }
        }
        assertTrue(seen, "root operation handled");
    }

    function _slotAddress(address target, bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(target, slot))));
    }

    /// @dev Whether `emitter` logged Upgraded(implementation).
    function _upgraded(Vm.Log[] memory logs, address emitter, address implementation) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == emitter && logs[i].topics.length == 2 && logs[i].topics[0] == UPGRADED
                    && address(uint160(uint256(logs[i].topics[1]))) == implementation
            ) return true;
        }
        return false;
    }

    /// @dev Collects every account ever granted any role of `target` between `from` and `to`, and counts roles
    /// whose admin was set to anything but the default admin role, splitting the range when the RPC refuses it.
    function _scanRoleLogs(address target, uint256 from, uint256 to) internal {
        ++logCalls;
        assertLe(logCalls, 4000, "log scan needs too many calls for this RPC");
        bytes32[] memory topics = new bytes32[](0);
        try vm.eth_getLogs(from, to, target, topics) returns (Vm.EthGetLogs[] memory logs) {
            for (uint256 i; i < logs.length; ++i) {
                bytes32[] memory t = logs[i].topics;
                if (t.length == 4 && t[0] == ROLE_GRANTED) {
                    address a = address(uint160(uint256(t[2])));
                    if (!roleAccountSeen[a]) {
                        roleAccountSeen[a] = true;
                        roleAccounts.push(a);
                    }
                } else if (t.length == 4 && t[0] == ROLE_ADMIN_CHANGED && t[3] != DEFAULT_ADMIN_ROLE) {
                    ++roleAdminChanges;
                    console2.log("role with its own admin role");
                    console2.logBytes32(t[1]);
                }
            }
        } catch {
            assertLt(from, to, "RPC refused a one-block log query");
            uint256 mid = (from + to) / 2;
            _scanRoleLogs(target, from, mid);
            _scanRoleLogs(target, mid + 1, to);
        }
    }

    function test_G9_ProxyAdminWithOneStepOwnerMovesToTheVault() public {
        IProxyAdmin admin = IProxyAdmin(KEY_PROXY_ADMIN);
        assertEq(_slotAddress(KEY_PROXY, ADMIN_SLOT), KEY_PROXY_ADMIN, "the ProxyAdmin administers the proxy");
        assertEq(_slotAddress(KEY_PROXY, IMPLEMENTATION_SLOT), KEY_PROXY_IMPL, "proxy implementation");
        assertEq(admin.UPGRADE_INTERFACE_VERSION(), "5.0.0", "OpenZeppelin 5 ProxyAdmin");
        assertEq(admin.owner(), KEY_PROXY_ADMIN_OWNER, "owner at FORK_BLOCK");
        assertTrue(_isKeyAccount(KEY_PROXY_ADMIN_OWNER), "held by one key at FORK_BLOCK");
        (bool twoStep,) = _pendingOwner(KEY_PROXY_ADMIN);
        assertFalse(twoStep, "single-step owner");

        // A single-step transfer cannot be taken back, so it only ever goes to a vault that is locked.
        assertTrue(check.isLocked(vault), "the new owner is a locked vault");
        vm.prank(KEY_PROXY_ADMIN_OWNER);
        admin.transferOwnership(vault);
        assertEq(admin.owner(), vault, "vault owns the ProxyAdmin");

        // The old key can no longer upgrade; the root can.
        bytes memory upgrade = abi.encodeCall(IProxyAdmin.upgradeAndCall, (KEY_PROXY, KEY_PROXY_IMPL, ""));
        vm.prank(KEY_PROXY_ADMIN_OWNER);
        vm.expectRevert(abi.encodeWithSelector(IProxyAdmin.OwnableUnauthorizedAccount.selector, KEY_PROXY_ADMIN_OWNER));
        admin.upgradeAndCall(KEY_PROXY, KEY_PROXY_IMPL, "");
        // Nor through the proxy itself, in case the implementation is UUPS with its own owner: both upgrade
        // entry points (OpenZeppelin 5 and 4) aim at the current code, which an authorized caller could set.
        vm.recordLogs();
        vm.prank(KEY_PROXY_ADMIN_OWNER);
        (bool viaCall,) = KEY_PROXY.call(abi.encodeCall(IUups.upgradeToAndCall, (KEY_PROXY_IMPL, "")));
        vm.prank(KEY_PROXY_ADMIN_OWNER);
        (bool viaTo,) = KEY_PROXY.call(abi.encodeWithSignature("upgradeTo(address)", KEY_PROXY_IMPL));
        console2.log("old key's upgradeToAndCall and upgradeTo on the proxy returned", viaCall, viaTo);
        assertFalse(_upgraded(vm.getRecordedLogs(), KEY_PROXY, KEY_PROXY_IMPL), "the old key cannot upgrade the proxy");
        Vm.Log[] memory logs = _rootMust(_single(KEY_PROXY_ADMIN, upgrade));
        assertTrue(_upgraded(logs, KEY_PROXY, KEY_PROXY_IMPL), "upgrade ran from the root");
        // Upgrading to the same code proves the right to upgrade, not a new implementation.
        assertEq(_slotAddress(KEY_PROXY, IMPLEMENTATION_SLOT), KEY_PROXY_IMPL);

        // The wallet key alone is refused.
        _rootRunsWith(vault, _single(KEY_PROXY_ADMIN, upgrade), "", 0, 0, "", _aa24());

        // The protocol can always take the ProxyAdmin back.
        _rootMust(_single(KEY_PROXY_ADMIN, abi.encodeCall(IProxyAdmin.transferOwnership, (KEY_PROXY_ADMIN_OWNER))));
        assertEq(admin.owner(), KEY_PROXY_ADMIN_OWNER, "back with its old owner");
    }

    /// @dev `caller` calling onlyOwner `data` on `target` is refused as not the owner: OpenZeppelin 5's
    /// OwnableUnauthorizedAccount, or OpenZeppelin 4's revert string.
    function _refusedAsNotOwner(address target, address caller, bytes memory data) internal {
        vm.prank(caller);
        (bool ok, bytes memory ret) = target.call(data);
        assertFalse(ok, "the old owner is refused");
        bool v5 = keccak256(ret)
            == keccak256(abi.encodeWithSelector(IProxyAdmin.OwnableUnauthorizedAccount.selector, caller));
        bool v4 =
            keccak256(ret) == keccak256(abi.encodeWithSignature("Error(string)", "Ownable: caller is not the owner"));
        if (!v5 && !v4) console2.logBytes(ret);
        assertTrue(v5 || v4, "refused as not the owner");
    }

    function test_G9_BeaconWithOneStepOwnerMovesToTheVault() public {
        IUpgradeableBeacon beacon = IUpgradeableBeacon(KEY_BEACON);
        assertEq(_slotAddress(KEY_BEACON_PROXY, BEACON_SLOT), KEY_BEACON, "the proxy follows the beacon");
        assertEq(beacon.implementation(), KEY_BEACON_IMPL, "beacon implementation");
        assertEq(beacon.owner(), KEY_BEACON_OWNER, "owner at FORK_BLOCK");
        assertTrue(_isKeyAccount(KEY_BEACON_OWNER), "held by one key at FORK_BLOCK");
        (bool twoStep,) = _pendingOwner(KEY_BEACON);
        assertFalse(twoStep, "single-step owner");

        assertTrue(check.isLocked(vault), "the new owner is a locked vault");
        vm.prank(KEY_BEACON_OWNER);
        beacon.transferOwnership(vault);
        assertEq(beacon.owner(), vault, "vault owns the beacon");

        // One upgrade moves every proxy behind the beacon: the old key is refused, the root runs it.
        bytes memory upgrade = abi.encodeCall(IUpgradeableBeacon.upgradeTo, (KEY_BEACON_IMPL));
        _refusedAsNotOwner(KEY_BEACON, KEY_BEACON_OWNER, upgrade);
        Vm.Log[] memory logs = _rootMust(_single(KEY_BEACON, upgrade));
        assertTrue(_upgraded(logs, KEY_BEACON, KEY_BEACON_IMPL), "upgrade ran from the root");
        // Upgrading to the same code proves the right to upgrade, not a new implementation.
        assertEq(beacon.implementation(), KEY_BEACON_IMPL);
        _rootRunsWith(vault, _single(KEY_BEACON, upgrade), "", 0, 0, "", _aa24());

        _rootMust(_single(KEY_BEACON, abi.encodeCall(IUpgradeableBeacon.transferOwnership, (KEY_BEACON_OWNER))));
        assertEq(beacon.owner(), KEY_BEACON_OWNER, "back with its old owner");
    }

    /// @dev Calls of the timelock on itself, as one batch.
    function _onTimelock(bytes[] memory payloads)
        internal
        pure
        returns (address[] memory targets, uint256[] memory values)
    {
        targets = new address[](payloads.length);
        values = new uint256[](payloads.length);
        for (uint256 i; i < payloads.length; ++i) {
            targets[i] = TIMELOCK_CONTROLLER;
        }
    }

    /// @dev Records who holds each timelock role at FORK_BLOCK, the timelock itself left out.
    function _timelockHolders() internal {
        ITimelockController tl = ITimelockController(TIMELOCK_CONTROLLER);
        uint256 born = _creationBlock(TIMELOCK_CONTROLLER);
        _scanRoleLogs(TIMELOCK_CONTROLLER, born, forkBlock);
        console2.log("timelock created at block", born);
        console2.log("log queries", logCalls);
        assertEq(roleAdminChanges, 0, "every role is administered by the default admin role");
        bytes32[4] memory roles = [PROPOSER_ROLE, EXECUTOR_ROLE, CANCELLER_ROLE, DEFAULT_ADMIN_ROLE];
        for (uint256 r; r < roles.length; ++r) {
            for (uint256 i; i < roleAccounts.length; ++i) {
                address a = roleAccounts[i];
                if (a == TIMELOCK_CONTROLLER || a == address(0) || !tl.hasRole(roles[r], a)) continue;
                heldRoles.push(roles[r]);
                heldBy.push(a);
                if (roles[r] == PROPOSER_ROLE && proposer == address(0)) proposer = a;
                if (roles[r] == EXECUTOR_ROLE && executor == address(0)) executor = a;
                console2.log("role holder at FORK_BLOCK, key account", a, _isKeyAccount(a));
                console2.logBytes32(roles[r]);
            }
        }
        assertTrue(proposer != address(0) && executor != address(0), "a proposer and an executor at FORK_BLOCK");
    }

    /// @dev The holders move every role to the vault through the timelock itself: schedule, wait, execute.
    function _timelockTakeOver(uint256 delay) internal {
        ITimelockController tl = ITimelockController(TIMELOCK_CONTROLLER);
        uint256 n = heldRoles.length;
        bytes[] memory take = new bytes[](3 + n);
        take[0] = abi.encodeCall(IAccessControl.grantRole, (PROPOSER_ROLE, vault));
        take[1] = abi.encodeCall(IAccessControl.grantRole, (EXECUTOR_ROLE, vault));
        take[2] = abi.encodeCall(IAccessControl.grantRole, (CANCELLER_ROLE, vault));
        for (uint256 i; i < n; ++i) {
            take[3 + i] = abi.encodeCall(IAccessControl.revokeRole, (heldRoles[i], heldBy[i]));
        }
        (address[] memory targets, uint256[] memory values) = _onTimelock(take);
        vm.prank(proposer);
        tl.scheduleBatch(targets, values, take, bytes32(0), bytes32("mortise g9 take"), delay);
        vm.warp(vm.getBlockTimestamp() + delay + 1);
        vm.prank(executor);
        tl.executeBatch(targets, values, take, bytes32(0), bytes32("mortise g9 take"));

        assertTrue(tl.hasRole(PROPOSER_ROLE, vault), "vault proposes");
        assertTrue(tl.hasRole(EXECUTOR_ROLE, vault), "vault executes");
        assertTrue(tl.hasRole(CANCELLER_ROLE, vault), "vault cancels");
        assertFalse(tl.hasRole(DEFAULT_ADMIN_ROLE, vault), "the timelock still administers itself alone");
        bytes32[4] memory roles = [PROPOSER_ROLE, EXECUTOR_ROLE, CANCELLER_ROLE, DEFAULT_ADMIN_ROLE];
        for (uint256 r; r < roles.length; ++r) {
            for (uint256 i; i < roleAccounts.length; ++i) {
                if (roleAccounts[i] == TIMELOCK_CONTROLLER) continue;
                assertFalse(tl.hasRole(roles[r], roleAccounts[i]), "no earlier holder keeps a role");
            }
        }
    }

    /// @dev The root schedules an upgrade of the proxy the timelock administers and executes it after the delay;
    /// the old key can neither schedule, cancel nor execute.
    function _timelockUpgradeFromRoot(uint256 delay) internal {
        ITimelockController tl = ITimelockController(TIMELOCK_CONTROLLER);
        bytes memory upgrade = abi.encodeCall(IProxyAdmin.upgradeAndCall, (TIMELOCK_PROXY, TIMELOCK_PROXY_IMPL, ""));
        bytes32 salt = bytes32("mortise g9 upgrade");
        bytes32 id = tl.hashOperation(TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), salt);
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITimelockController.AccessControlUnauthorizedAccount.selector, proposer, PROPOSER_ROLE
            )
        );
        tl.schedule(TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), salt, delay);
        // The root can cancel: one operation schedules the upgrade under another salt and cancels it.
        bytes32 dropped = tl.hashOperation(TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), bytes32("mortise g9 cancel"));
        Execution[] memory cancelled = new Execution[](2);
        cancelled[0] = Execution(
            TIMELOCK_CONTROLLER,
            0,
            abi.encodeCall(
                ITimelockController.schedule,
                (TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), bytes32("mortise g9 cancel"), delay)
            )
        );
        cancelled[1] = Execution(TIMELOCK_CONTROLLER, 0, abi.encodeCall(ITimelockController.cancel, (dropped)));
        _rootMust(_batch(cancelled));
        assertFalse(tl.isOperationPending(dropped), "cancelled by the root");
        _rootMust(
            _single(
                TIMELOCK_CONTROLLER,
                abi.encodeCall(
                    ITimelockController.schedule, (TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), salt, delay)
                )
            )
        );
        assertTrue(tl.isOperationPending(id), "scheduled by the root");
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITimelockController.AccessControlUnauthorizedAccount.selector, proposer, CANCELLER_ROLE
            )
        );
        tl.cancel(id);
        vm.warp(vm.getBlockTimestamp() + delay + 1);
        vm.prank(executor);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITimelockController.AccessControlUnauthorizedAccount.selector, executor, EXECUTOR_ROLE
            )
        );
        tl.execute(TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), salt);
        Vm.Log[] memory logs = _rootMust(
            _single(
                TIMELOCK_CONTROLLER,
                abi.encodeCall(ITimelockController.execute, (TIMELOCK_PROXY_ADMIN, 0, upgrade, bytes32(0), salt))
            )
        );
        assertTrue(_upgraded(logs, TIMELOCK_PROXY, TIMELOCK_PROXY_IMPL), "upgrade ran from the root");
        assertTrue(tl.isOperationDone(id), "operation done");
        // Upgrading to the same code proves the right to upgrade, not a new implementation.
        assertEq(_slotAddress(TIMELOCK_PROXY, IMPLEMENTATION_SLOT), TIMELOCK_PROXY_IMPL);
    }

    /// @dev The root gives every role back to its holders and lets go of its own, through the same delay.
    function _timelockHandBack(uint256 delay) internal {
        ITimelockController tl = ITimelockController(TIMELOCK_CONTROLLER);
        uint256 n = heldRoles.length;
        bytes[] memory back = new bytes[](n + 3);
        for (uint256 i; i < n; ++i) {
            back[i] = abi.encodeCall(IAccessControl.grantRole, (heldRoles[i], heldBy[i]));
        }
        back[n] = abi.encodeCall(IAccessControl.revokeRole, (PROPOSER_ROLE, vault));
        back[n + 1] = abi.encodeCall(IAccessControl.revokeRole, (EXECUTOR_ROLE, vault));
        back[n + 2] = abi.encodeCall(IAccessControl.revokeRole, (CANCELLER_ROLE, vault));
        (address[] memory targets, uint256[] memory values) = _onTimelock(back);
        bytes32 salt = bytes32("mortise g9 back");
        _rootMust(
            _single(
                TIMELOCK_CONTROLLER,
                abi.encodeCall(ITimelockController.scheduleBatch, (targets, values, back, bytes32(0), salt, delay))
            )
        );
        vm.warp(vm.getBlockTimestamp() + delay + 1);
        _rootMust(
            _single(
                TIMELOCK_CONTROLLER,
                abi.encodeCall(ITimelockController.executeBatch, (targets, values, back, bytes32(0), salt))
            )
        );
        for (uint256 i; i < n; ++i) {
            assertTrue(tl.hasRole(heldRoles[i], heldBy[i]), "back with its holders");
        }
        assertFalse(tl.hasRole(PROPOSER_ROLE, vault), "the vault let go");
        assertFalse(tl.hasRole(EXECUTOR_ROLE, vault));
        assertFalse(tl.hasRole(CANCELLER_ROLE, vault));
    }

    function test_G9_TimelockControllerRolesMoveToTheVault() public {
        ITimelockController tl = ITimelockController(TIMELOCK_CONTROLLER);
        assertEq(IProxyAdmin(TIMELOCK_PROXY_ADMIN).owner(), TIMELOCK_CONTROLLER, "the timelock owns the ProxyAdmin");
        assertEq(IProxyAdmin(TIMELOCK_PROXY_ADMIN).UPGRADE_INTERFACE_VERSION(), "5.0.0", "OpenZeppelin 5 ProxyAdmin");
        assertEq(_slotAddress(TIMELOCK_PROXY, ADMIN_SLOT), TIMELOCK_PROXY_ADMIN, "the ProxyAdmin administers the proxy");
        assertEq(_slotAddress(TIMELOCK_PROXY, IMPLEMENTATION_SLOT), TIMELOCK_PROXY_IMPL, "proxy implementation");
        uint256 delay = tl.getMinDelay();
        console2.log("timelock minDelay", delay);
        assertGt(delay, 0, "a real delay");
        assertTrue(tl.hasRole(DEFAULT_ADMIN_ROLE, TIMELOCK_CONTROLLER), "the timelock administers itself");
        assertFalse(tl.hasRole(EXECUTOR_ROLE, address(0)), "execution is not open to anyone");
        // TimelockController cannot list its members: every account ever granted a role is checked instead.
        _timelockHolders();
        _timelockTakeOver(delay);
        _timelockUpgradeFromRoot(delay);
        _timelockHandBack(delay);
    }

    /*//////////////////////////////////////////////////////////////
                              G8: GAS
    //////////////////////////////////////////////////////////////*/

    /// @dev Run with --isolate: each external call is then its own transaction, so every number is the gas of one
    /// transaction, base cost included, with cold accounts and storage as on chain. The L1 data fee is not included;
    /// the root operation's size is logged so it can be estimated.
    function test_G8_GasOfAdminAndBotPaths() public {
        vm.deal(address(burner), address(burner).balance + 1 ether);
        IMortiseToken mortise = IMortiseToken(burner.MORTISE());
        // The same call by the current owner directly.
        uint256 supply = mortise.totalSupply();
        vm.prank(ADMIN_VAULT);
        uint256 g = gasleft();
        burner.buyAndBurn(0.001 ether, 1);
        uint256 direct = g - gasleft();
        assertLt(mortise.totalSupply(), supply, "direct call burned");

        (MortiseCallAdapter adapter, MortiseAgentLease lease) = _botSetUp();
        supply = mortise.totalSupply();
        PackedUserOperation memory op = _signOp(
            _op(vault, _single(address(burner), abi.encodeCall(MortiseBuybackBurner.buyAndBurn, (0.001 ether, 1)))),
            rootPk,
            "owner",
            nextLeaf / 1024,
            nextLeaf % 1024,
            SLH_KEY
        );
        ++nextLeaf;
        g = gasleft();
        _handle(op, "");
        uint256 rootGas = g - gasleft();
        assertLt(mortise.totalSupply(), supply, "root operation burned");

        supply = mortise.totalSupply();
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(adapter), abi.encode(_buy(0.001 ether, 1)));
        vm.prank(operator);
        g = gasleft();
        lease.execute(actions);
        uint256 botGas = g - gasleft();
        assertLt(mortise.totalSupply(), supply, "bot burned");

        console2.log("buyAndBurn, direct call by the owner (gas)", direct);
        console2.log("buyAndBurn, root operation, wallet + HSS + SLH-DSA (gas, handleOps)", rootGas);
        console2.log("root operation size in bytes (signature, call data)", op.signature.length, op.callData.length);
        console2.log("buyAndBurn, bot through lease, Gate and adapter (gas)", botGas);
        assertGt(rootGas, direct);
        assertGt(botGas, direct);
    }
}
