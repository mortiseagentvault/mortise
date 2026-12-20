// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {Execution, IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_EXECUTOR, MODULE_TYPE_VALIDATOR} from "erc7579/interfaces/IERC7579Module.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseAgentLeaseV2, MortiseAgentLeaseFactoryV2} from "../src/MortiseAgentLeaseV2.sol";
import {CallSpec, ArgRule, Check, Step} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterV2, MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";
import {FamilyTransferAdapter} from "../src/adapters/FamilyTransferAdapter.sol";
import {IEscrow, IFactory} from "./CreatorFeeSplitter.t.sol";
import {IToken} from "./MortisePonsCreatorVault.t.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

/// @notice Bench #1 winner, "Split fees to sub-vaults", on a Robinhood Chain fork with only live contracts: a Lock v2
/// creator fee vault gets three sub-vaults from the live MortiseSubVaults module, its claim keeper also holds the live
/// FamilyTransferAdapter, and after each claim the keeper moves fixed shares of the fee to the sub-vaults. The Gate
/// keeps every move inside the family and under the keeper's caps; the shares themselves are the keeper's arithmetic.
contract MortisePonsFeeSplitTest is QuantumLockV2Base {
    IEscrow internal constant ESCROW = IEscrow(0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C);
    IFactory internal constant PONS = IFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    address internal constant HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
    address internal constant TOKEN = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address internal constant ETH = address(0);
    string internal constant SLH_KEY = "creator-slh";
    uint64 internal constant STEP = 1 days;
    uint64 internal constant AHEAD = 7 days;
    uint256 internal constant LINKS = 8;
    uint256 internal constant SUBS = 3;

    MortiseAgentLeaseFactoryV2 internal leases;
    MortiseCallAdapterFactoryV2 internal adapters;
    FamilyTransferAdapter internal family;
    MortiseQuantumCheckV2 internal check;
    string internal json;
    address internal keeper;
    address internal creator;
    uint256 internal nextLeaf;
    bytes32[] internal leaseValues;
    address[] internal subs;
    uint256[3] internal shares = [uint256(5000), 3000, 2000];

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
        slh = SlhDsaVerifier(_live("slhDsa128s"));
        leases = MortiseAgentLeaseFactoryV2(_live("agentLeasesV2"));
        adapters = MortiseCallAdapterFactoryV2(_live("callAdaptersV2"));
        assertFalse(adapters.isReserved(address(ESCROW)), "the escrow is not reserved");
        assertFalse(adapters.isReserved(address(PONS)), "the Pons factory is not reserved");

        (root, rootPk) = makeAddrAndKey("root");
        keeper = makeAddr("keeper");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", SLH_KEY), uint256(keccak256("pons creator vault")));
        vm.deal(vault, 10 ether);
        // lockV2CheckV2 is the current check, after advisory GHSA-mwjf-q7mj-v92q.
        check = MortiseQuantumCheckV2(_live("lockV2CheckV2"));
        assertTrue(check.isLocked(vault), "born locked");
        creator = PONS.getLaunchedToken(TOKEN).creatorFeeRecipient;
        family = FamilyTransferAdapter(_live("familyTransfer"));
        assertEq(family.GATE(), address(gate), "the live family adapter answers to the live Gate");
        assertEq(subVaults.GATE(), address(gate), "the live sub-vault module answers to the live Gate");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    /// @dev handleOps does not revert when the operation's call fails, so success is read from UserOperationEvent.
    function _rootBoth(bytes memory callData) internal returns (uint256 gasCost) {
        vm.recordLogs();
        _rootRunsWith(vault, callData, "owner", nextLeaf / 1024, nextLeaf % 1024, SLH_KEY, "");
        ++nextLeaf;
        gasCost = _actualGasCost();
    }

    function _rootCall(address target, bytes memory data) internal returns (uint256) {
        return _rootBoth(_single(target, data));
    }

    function _becomeRecipient() internal {
        vm.prank(creator);
        PONS.transferCreatorFeeRecipient(TOKEN, vault);
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, vault, "the vault is the recipient");
    }

    /// @dev The preset: claim() and claimToken(TOKEN), nothing else.
    function _presetSpecs() internal pure returns (CallSpec[] memory specs) {
        specs = new CallSpec[](2);
        specs[0].target = address(ESCROW);
        specs[0].selector = ESCROW.claim.selector;
        specs[1].target = address(ESCROW);
        specs[1].selector = ESCROW.claimToken.selector;
        specs[1].words = 1;
        specs[1].args = new ArgRule[](1);
        specs[1].args[0] = ArgRule(0, Check.Equal, bytes32(uint256(uint160(TOKEN))));
    }

    function _chain(uint256 number, bytes32 seed) internal view returns (bytes32 anchor, bytes32[] memory values) {
        bytes32 terms = keccak256(abi.encode(address(leases), address(gate), vault, keeper, number, STEP, AHEAD));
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

    /// @dev The claim keeper: a lease for the keeper on the preset adapter, both functions turned on, no caps.
    function _keeperSetUp() internal returns (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) {
        adapter = MortiseCallAdapterV2(adapters.create(_presetSpecs(), new address[](0), bytes32("pons claim keeper")));
        assertTrue(adapters.isAdapter(address(adapter)));
        (bytes32 anchor, bytes32[] memory values) = _chain(1, keccak256("pons claim keeper chain"));
        lease = MortiseAgentLeaseV2(leases.create(vault, keeper, 1, STEP, AHEAD, anchor, 0));
        leaseValues = values;

        Execution[] memory s = new Execution[](4);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (address(lease), type(uint64).max)));
        s[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(adapter), true))
        );
        s[2] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(0), true))
        );
        s[3] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(1), true))
        );
        _rootBoth(_batch(s));
        lease.renew(_oneLink(values[0]));
    }

    function _actualGasCost() internal view returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == topic) {
                (, bool success, uint256 cost,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                assertTrue(success, "root operation succeeded");
                return cost;
            }
        }
        revert("no UserOperationEvent");
    }

    function _oneLink(bytes32 a) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](1);
        l[0] = a;
    }

    function _step(uint256 spec, bytes memory args) internal pure returns (Step[] memory s) {
        s = new Step[](1);
        s[0] = Step(spec, 0, args);
    }

    /// @dev One owner command: become a parent, create the sub-vaults and accept each link.
    function _subVaultsSetUp() internal {
        Execution[] memory s = new Execution[](1 + 2 * SUBS);
        s[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        for (uint256 i; i < SUBS; ++i) {
            address child = subVaults.predictSubVault(vault, i + 1);
            subs.push(child);
            s[1 + i] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.createSubVault, (vault, i + 1)));
            s[1 + SUBS + i] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.acceptChild, (child)));
        }
        _rootBoth(_batch(s));
        for (uint256 i; i < SUBS; ++i) {
            assertTrue(subVaults.isSubVault(subs[i]), "made by the live module");
            assertEq(subVaults.parentOf(subs[i]), vault, "the creator vault is its parent");
            assertTrue(gate.isFamily(vault, subs[i]), "linked in the Gate");
        }
    }

    /// @dev One owner command: the claim keeper may also use the family adapter for ETH and the launch token, under
    /// a daily cap per token.
    function _splitSetUp(MortiseAgentLeaseV2 lease, uint128 ethCap, uint128 tokenCap) internal {
        Execution[] memory s = new Execution[](5);
        s[0] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(family), true))
        );
        s[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(family), bytes32(uint256(0)), true))
        );
        s[2] = Execution(
            address(gate),
            0,
            abi.encodeCall(MortiseGate.setMarket, (address(family), bytes32(uint256(uint160(TOKEN))), true))
        );
        s[3] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (address(lease), ETH, ethCap, 1 days)));
        s[4] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (address(lease), TOKEN, tokenCap, 1 days)));
        _rootBoth(_batch(s));
    }

    function _transfer(address token, address to, uint256 amount) internal view returns (Action memory) {
        return Action(address(family), abi.encode(token, to, amount));
    }

    /// @dev The keeper's split: each sub-vault gets amount * share / 10000, the vault keeps the remainder.
    function _splitActions(address token, uint256 amount) internal view returns (Action[] memory a) {
        a = new Action[](SUBS);
        for (uint256 i; i < SUBS; ++i) {
            a[i] = _transfer(token, subs[i], amount * shares[i] / 10_000);
        }
    }

    function _run(MortiseAgentLeaseV2 lease, Action[] memory actions) internal {
        vm.prank(keeper);
        lease.execute(actions);
    }

    function _runReverts(MortiseAgentLeaseV2 lease, Action[] memory actions, bytes memory reason) internal {
        vm.prank(keeper);
        vm.expectRevert(reason);
        lease.execute(actions);
    }

    function _creditEth(uint256 amount) internal {
        vm.deal(HOOK, HOOK.balance + amount);
        vm.prank(HOOK);
        ESCROW.credit{value: amount}(vault);
    }

    function _creditToken(uint256 amount) internal {
        address giver = makeAddr("giver");
        deal(TOKEN, giver, amount);
        vm.startPrank(giver);
        IToken(TOKEN).approve(address(ESCROW), amount);
        ESCROW.creditToken(vault, TOKEN, amount);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                               THE SPLIT
    //////////////////////////////////////////////////////////////*/

    /// @notice A locked creator fee vault becomes a parent of three sub-vaults in one owner command. A sub-vault has
    /// no key of its own: its root is the parent, so the same post-quantum lock covers it.
    function test_SplitSubVaultsAreMadeAndLinked() public {
        assertEq(lock.SUB_VAULTS(), address(subVaults), "the lock knows the live sub-vault module");
        _subVaultsSetUp();
        assertFalse(lock.isTainted(vault), "installing the module keeps the vault clean");
        assertTrue(check.isLocked(vault), "the parent stays locked");
        for (uint256 i; i < SUBS; ++i) {
            assertGt(subs[i].code.length, 0, "deployed");
            assertTrue(
                IERC7579Account(subs[i]).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(subVaults), ""),
                "run by its parent through the module"
            );
            assertFalse(
                IERC7579Account(subs[i]).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(lock), ""),
                "no key of its own"
            );
            assertTrue(check.isLocked(subs[i]), "locked through its parent");
        }
    }

    /// @notice The keeper claims the ETH fee and moves 50/30/20 to the sub-vaults in the same lease call.
    function test_SplitClaimedEthByShares() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 1000 ether);
        // One wei over an even split: the shares round down and the vault keeps the remainder.
        uint256 fee = 0.5 ether + 1;
        _creditEth(fee);

        uint256 v = vault.balance;
        Action[] memory a = new Action[](1 + SUBS);
        a[0] = Action(address(adapter), abi.encode(_step(0, "")));
        Action[] memory split = _splitActions(ETH, fee);
        for (uint256 i; i < SUBS; ++i) {
            a[1 + i] = split[i];
        }
        _run(lease, a);

        assertEq(subs[0].balance, 0.25 ether, "50%");
        assertEq(subs[1].balance, 0.15 ether, "30%");
        assertEq(subs[2].balance, 0.1 ether, "20%");
        assertEq(vault.balance, v + 1, "the vault keeps the rounding remainder");
        assertEq(ESCROW.balanceOf(vault), 0, "nothing left in the escrow");
    }

    /// @notice The launch token claimed through claimToken is split the same way.
    function test_SplitClaimedTokenByShares() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 1000 ether);
        _creditToken(800 ether);

        uint256 t = IToken(TOKEN).balanceOf(vault);
        Action[] memory a = new Action[](1 + SUBS);
        a[0] = Action(address(adapter), abi.encode(_step(1, abi.encode(TOKEN))));
        Action[] memory split = _splitActions(TOKEN, 800 ether);
        for (uint256 i; i < SUBS; ++i) {
            a[1 + i] = split[i];
        }
        _run(lease, a);

        assertEq(IToken(TOKEN).balanceOf(subs[0]), 400 ether, "50%");
        assertEq(IToken(TOKEN).balanceOf(subs[1]), 240 ether, "30%");
        assertEq(IToken(TOKEN).balanceOf(subs[2]), 160 ether, "20%");
        assertEq(IToken(TOKEN).balanceOf(vault), t, "the vault ends where it began");
    }

    /// @notice The keeper can only move fees inside the family: not to its own address, not to another vault, not
    /// back to the vault itself.
    function test_SplitStaysInsideTheFamily() public {
        _becomeRecipient();
        (, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 1000 ether);

        address stranger = factory.createVault(_v2Root(makeAddr("other"), "owner", SLH_KEY), 99);
        address[3] memory outsiders = [keeper, stranger, vault];
        for (uint256 i; i < outsiders.length; ++i) {
            Action[] memory a = new Action[](1);
            a[0] = _transfer(ETH, outsiders[i], 0.01 ether);
            _runReverts(lease, a, abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, outsiders[i]));
        }
        // Another token has no market for the family adapter.
        address other = makeAddr("other token");
        Action[] memory b = new Action[](1);
        b[0] = _transfer(other, subs[0], 1);
        _runReverts(
            lease,
            b,
            abi.encodeWithSelector(
                MortiseGate.MarketNotAllowed.selector, address(family), bytes32(uint256(uint160(other)))
            )
        );
    }

    /// @notice What the keeper moves per day is capped by the owner, whatever its arithmetic says.
    function test_SplitStopsAtTheDailyCap() public {
        _becomeRecipient();
        (, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 0.3 ether, 1000 ether);

        Action[] memory a = new Action[](1);
        a[0] = _transfer(ETH, subs[0], 0.2 ether);
        _run(lease, a);
        a[0] = _transfer(ETH, subs[1], 0.2 ether);
        _runReverts(
            lease, a, abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, uint256(0.4 ether), 0.3 ether)
        );
        vm.warp(block.timestamp + 1 days + 1);
        lease.renew(leaseValues);
        _run(lease, a);
        assertEq(subs[1].balance, 0.2 ether, "a new day, a new window");
    }

    /// @notice The token cap works the same way. The Gate bounds the destination and the daily total, not the
    /// shares: the keeper's arithmetic decides those, so all of a day's cap may go to one sub-vault.
    function test_SplitTokenCapAndSharesAreTheKeepers() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 100 ether);
        _creditToken(500 ether);

        Action[] memory a = new Action[](2);
        a[0] = Action(address(adapter), abi.encode(_step(1, abi.encode(TOKEN))));
        a[1] = _transfer(TOKEN, subs[0], 100 ether);
        _run(lease, a);
        assertEq(IToken(TOKEN).balanceOf(subs[0]), 100 ether, "the whole cap to one sub-vault");

        a = new Action[](1);
        a[0] = _transfer(TOKEN, subs[1], 1);
        _runReverts(
            lease, a, abi.encodeWithSelector(MortiseGate.CapExceeded.selector, TOKEN, uint256(100 ether) + 1, 100 ether)
        );
    }

    /// @notice The keeper acts only for the creator fee vault: a sub-vault has no agents, so the lease cannot move
    /// anything out of it.
    function test_SplitKeeperCannotTouchASubVault() public {
        _becomeRecipient();
        (, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 1000 ether);
        Action[] memory a = new Action[](1);
        a[0] = _transfer(ETH, subs[1], 0.1 ether);
        _run(lease, a);

        // The lease is bound to the creator fee vault; even called straight from its address, the Gate of a
        // sub-vault refuses it.
        assertEq(lease.VAULT(), vault, "the lease acts for the creator fee vault only");
        a[0] = _transfer(ETH, subs[2], 0.1 ether);
        vm.prank(address(lease));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(lease)));
        gate.execute(subs[1], a);
        assertEq(subs[1].balance, 0.1 ether, "untouched");
    }

    /// @notice When the lease lapses the split stops, and the owner's post-quantum command still reaches every
    /// sub-vault: one root operation sweeps all three back to the parent.
    function test_SplitStopsWithTheLeaseAndTheRootSweeps() public {
        _becomeRecipient();
        (, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _subVaultsSetUp();
        _splitSetUp(lease, 1 ether, 1000 ether);
        _run(lease, _splitActions(ETH, 0.6 ether));

        vm.warp(lease.leaseUntil() + 1);
        Action[] memory a = new Action[](1);
        a[0] = _transfer(ETH, subs[2], 0.1 ether);
        _runReverts(lease, a, abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, lease.leaseUntil()));

        // The vault pays its root operation's gas through the EntryPoint, so its ETH plus its EntryPoint deposit
        // rises by the sweep less the operation's actual gas cost.
        uint256 before = vault.balance + ENTRY_POINT.balanceOf(vault);
        address[] memory tokens = new address[](1);
        tokens[0] = ETH;
        Execution[] memory s = new Execution[](SUBS);
        for (uint256 i; i < SUBS; ++i) {
            assertGt(subs[i].balance, 0, "funded before the sweep");
            s[i] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.sweep, (subs[i], tokens)));
        }
        uint256 gasCost = _rootBoth(_batch(s));
        for (uint256 i; i < SUBS; ++i) {
            assertEq(subs[i].balance, 0, "swept");
        }
        assertEq(vault.balance + ENTRY_POINT.balanceOf(vault) + gasCost - before, 0.6 ether, "back in the parent");
    }

    /*//////////////////////////////////////////////////////////////
                      THE APP'S OWNER COMMANDS
    //////////////////////////////////////////////////////////////*/

    /// @dev The setup as the app builds it: everything in one root operation, in the app's order.
    function _oneCommand(MortiseAgentLeaseV2 lease) internal {
        Execution[] memory s = new Execution[](1 + 2 * SUBS + 5);
        s[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        for (uint256 i; i < SUBS; ++i) {
            address child = subVaults.predictSubVault(vault, i + 1);
            subs.push(child);
            s[1 + i] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.createSubVault, (vault, i + 1)));
            s[1 + SUBS + i] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.acceptChild, (child)));
        }
        uint256 k = 1 + 2 * SUBS;
        s[k] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(family), true))
        );
        s[k + 1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(family), bytes32(uint256(0)), true))
        );
        s[k + 2] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (address(lease), ETH, 1 ether, 1 days)));
        s[k + 3] = Execution(
            address(gate),
            0,
            abi.encodeCall(MortiseGate.setMarket, (address(family), bytes32(uint256(uint160(TOKEN))), true))
        );
        s[k + 4] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setCap, (address(lease), TOKEN, 1000 ether, 1 days))
        );
        _rootBoth(_batch(s));
    }

    /// @notice The whole setup in one owner command keeps the vault locked and clean, and the keeper can split.
    function test_SplitSetupInOneOwnerCommand() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _oneCommand(lease);
        assertFalse(lock.isTainted(vault), "one command, still clean");
        assertTrue(check.isLocked(vault), "still locked");
        for (uint256 i; i < SUBS; ++i) {
            assertTrue(gate.isFamily(vault, subs[i]), "linked");
            assertTrue(check.isLocked(subs[i]), "locked through its parent");
        }
        _creditEth(0.5 ether);
        Action[] memory a = new Action[](1 + SUBS);
        a[0] = Action(address(adapter), abi.encode(_step(0, "")));
        Action[] memory split = _splitActions(ETH, 0.5 ether);
        for (uint256 i; i < SUBS; ++i) {
            a[1 + i] = split[i];
        }
        _run(lease, a);
        assertEq(subs[0].balance + subs[1].balance + subs[2].balance, 0.5 ether, "the keeper split the claim");
    }

    /// @notice The root's own claim and split, as the app builds it: both claims, then ETH sends and token transfers.
    function test_RootClaimsAndSplitsAtOnce() public {
        _becomeRecipient();
        (, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        _oneCommand(lease);
        _creditEth(0.5 ether);
        _creditToken(800 ether);

        Execution[] memory s = new Execution[](2 + 2 * SUBS);
        s[0] = Execution(address(ESCROW), 0, abi.encodeWithSignature("claim()"));
        s[1] = Execution(address(ESCROW), 0, abi.encodeWithSignature("claimToken(address)", TOKEN));
        for (uint256 i; i < SUBS; ++i) {
            s[2 + i] = Execution(subs[i], 0.5 ether * shares[i] / 10_000, "");
            s[2 + SUBS + i] = Execution(
                TOKEN, 0, abi.encodeWithSignature("transfer(address,uint256)", subs[i], 800 ether * shares[i] / 10_000)
            );
        }
        uint256 before = vault.balance + ENTRY_POINT.balanceOf(vault);
        uint256 t = IToken(TOKEN).balanceOf(vault);
        uint256 gasCost = _rootBoth(_batch(s));
        assertEq(subs[0].balance, 0.25 ether);
        assertEq(subs[1].balance, 0.15 ether);
        assertEq(subs[2].balance, 0.1 ether);
        assertEq(IToken(TOKEN).balanceOf(subs[0]), 400 ether);
        assertEq(IToken(TOKEN).balanceOf(subs[1]), 240 ether);
        assertEq(IToken(TOKEN).balanceOf(subs[2]), 160 ether);
        assertEq(
            vault.balance + ENTRY_POINT.balanceOf(vault) + gasCost, before, "claimed and passed on in full, less gas"
        );
        assertEq(IToken(TOKEN).balanceOf(vault), t, "the vault's own tokens untouched");
        assertFalse(lock.isTainted(vault), "still clean");
    }
}
