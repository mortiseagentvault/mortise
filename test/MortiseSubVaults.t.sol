// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_EXECUTOR,
    MODULE_TYPE_HOOK,
    MODULE_TYPE_FALLBACK
} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579, SAFE_L2_SINGLETON, SAFE_PROXY_FACTORY, ISafe, ISafeProxyFactory} from "../src/interfaces/ISafe.sol";
import {Action, CallRule} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseSubVaults, MortiseChildSetup} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {FamilyTransferAdapter} from "../src/adapters/FamilyTransferAdapter.sol";
import {Roots} from "./Roots.sol";
import {HostileAdapter} from "./MortiseRedTeam.t.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface ISafeOwners {
    function getOwners() external view returns (address[] memory);
    function disableModule(address prevModule, address module) external;
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice Sub-vaults on a Robinhood Chain fork, through the real EntryPoint, Safe and Safe7579: creation,
/// control by the parent alone, sweeping back, and the parent's timelock covering its sub-vaults.
contract MortiseSubVaultsForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant ETH = address(0);
    bytes32 internal constant USER_OP_EVENT =
        keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    uint32 internal constant DELAY = 2 days;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    MortiseSubVaults internal subVaults;
    MortiseSigner internal signer;
    MortiseTimelock internal timelock;
    FamilyTransferAdapter internal family;
    SponsorPaymaster internal sponsor;
    address internal parent;
    address internal child;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        subVaults = new MortiseSubVaults(address(gate));
        signer = new MortiseSigner(address(validator));
        timelock = new MortiseTimelock(address(gate), address(validator), address(subVaults), address(signer));
        family = new FamilyTransferAdapter(address(gate));
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");

        parent = factory.createVault(Roots.ecdsa(root), 1);
        vm.deal(parent, 10 ether);
        deal(USDG, parent, 1000e6);
        sponsor = new SponsorPaymaster(parent);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));

        // One root userOp: become a parent, create the sub-vault, accept it, fund it and give it an agent.
        child = subVaults.predictSubVault(parent, 1);
        Execution[] memory setup = new Execution[](7);
        setup[0] = Execution(
            parent, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        setup[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.createSubVault, (parent, 1)));
        setup[2] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.acceptChild, (child)));
        setup[3] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (child, 400e6)));
        setup[4] = Execution(child, 2 ether, "");
        setup[5] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.exec, (child, _childAgent())));
        setup[6] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        _rootRuns(_batch(setup));
    }

    /*//////////////////////////////////////////////////////////////
                               CREATION
    //////////////////////////////////////////////////////////////*/

    function test_SubVaultIsBuiltAndLinked() public view {
        assertGt(child.code.length, 0, "deployed at the predicted address");
        address[] memory owners = ISafeOwners(child).getOwners();
        assertEq(owners.length, 1, "one Safe owner");
        assertEq(owners[0], subVaults.SEALED_OWNER(), "sealed owner");
        IERC7579Account account = IERC7579Account(child);
        assertTrue(account.isModuleInstalled(MODULE_TYPE_EXECUTOR, address(gate), ""), "Gate installed");
        assertTrue(account.isModuleInstalled(MODULE_TYPE_EXECUTOR, address(subVaults), ""), "sub-vaults installed");
        assertFalse(account.isModuleInstalled(MODULE_TYPE_VALIDATOR, address(validator), ""), "no root of its own");
        assertEq(subVaults.parentOf(child), parent, "parent recorded");
        assertTrue(subVaults.isParent(parent), "parent mode");
        assertEq(gate.parentVault(child), parent, "family linked");
        assertEq(gate.childCount(parent), 1, "one child");
        assertEq(IERC20(USDG).balanceOf(child), 400e6, "USDG funded");
        assertEq(child.balance, 2 ether, "ETH funded");
        assertTrue(gate.isAgent(child, agent), "child agent");
        assertEq(gate.cap(child, agent, USDG).limit, 100e6, "child cap");
    }

    function test_CreateIsIdempotentAndBoundToTheParent() public {
        assertEq(subVaults.createSubVault(parent, 1), child, "same sub-vault");
        address other = makeAddr("other parent");
        assertTrue(subVaults.predictSubVault(other, 1) != child, "another parent gets another address");
        address made = subVaults.createSubVault(other, 1);
        assertEq(made, subVaults.predictSubVault(other, 1), "prediction holds");
        assertEq(gate.proposedParent(made), other, "proposes its parent");
        vm.expectRevert(MortiseSubVaults.ZeroAddress.selector);
        subVaults.createSubVault(address(0), 1);
    }

    function test_RevertWhen_SetupCalledDirectly() public {
        address setupContract = subVaults.CHILD_SETUP();
        (bool ok, bytes memory ret) = setupContract.call(abi.encodeWithSignature("setup(address)", parent));
        assertFalse(ok, "direct setup refused");
        assertEq(bytes4(ret), bytes4(keccak256("OnlyDelegatecall()")), "only by delegatecall");
    }

    /*//////////////////////////////////////////////////////////////
                           CONTROL BY THE PARENT
    //////////////////////////////////////////////////////////////*/

    function test_ChildAgentStaysInsideItsLimits() public {
        _childAgentSends(parent, 60e6);
        assertEq(IERC20(USDG).balanceOf(parent), 660e6, "moved to the parent");
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(family), abi.encode(USDG, parent, uint256(50e6)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 110e6, 100e6));
        gate.execute(child, actions);

        actions[0] = Action(address(family), abi.encode(USDG, makeAddr("outsider"), uint256(1e6)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, makeAddr("outsider")));
        gate.execute(child, actions);
    }

    function test_RevertWhen_NotTheParent() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, stranger, child));
        subVaults.exec(child, _encode(_one(Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (stranger, 1))))));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, stranger, child));
        subVaults.sweep(child, _tokens(USDG));

        // Another vault of the same root key is not the parent.
        address sibling = factory.createVault(Roots.ecdsa(root), 2);
        vm.prank(sibling);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, sibling, child));
        subVaults.sweep(child, _tokens(USDG));

        // A sub-vault itself can never act as a parent.
        vm.prank(child);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, child, child));
        subVaults.sweep(child, _tokens(USDG));
    }

    function test_RevertWhen_ParentRemovedTheModule() public {
        // A parent that removed the module cannot act until it installs it again, so its Gate always guards it.
        address prev = _prevExecutor(parent, address(subVaults));
        vm.prank(parent);
        IERC7579Account(parent).uninstallModule(MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(prev, ""));
        assertFalse(subVaults.isParent(parent), "parent mode cleared");
        vm.prank(parent);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, parent, child));
        subVaults.sweep(child, _tokens(USDG));
    }

    function test_ParentAgentCannotReachTheSubVault() public {
        // An adapter that tries to make the parent call the module: the parent's Gate refuses the target.
        HostileAdapter hostile = new HostileAdapter();
        CallRule[] memory rules = new CallRule[](1);
        rules[0] = CallRule(address(subVaults), MortiseSubVaults.sweep.selector);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.sweep, (child, _tokens(USDG))));
        hostile.load(rules, calls, _tokens(USDG));
        Execution[] memory settings = new Execution[](3);
        settings[0] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(hostile), true)));
        settings[1] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(hostile), bytes32(0), true)));
        settings[2] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1e30, 1 days)));
        _rootRuns(_batch(settings));

        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(hostile), "");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.ForbiddenTarget.selector, address(subVaults)));
        gate.execute(parent, actions);
    }

    function test_RevertWhen_SubVaultWouldLoseItsParent() public {
        Execution[] memory bad = new Execution[](8);
        bad[0] = Execution(
            child,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule,
                (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(_prevExecutor(child, address(subVaults)), ""))
            )
        );
        bad[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        bad[2] = Execution(SAFE7579, 0, abi.encodeCall(IERC7579Account.uninstallModule, (2, address(subVaults), "")));
        bad[3] = Execution(child, 0, abi.encodeCall(ISafeOwners.disableModule, (address(1), SAFE7579)));
        bad[4] = Execution(child, 1, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, agent, "")));
        // A hook on the sub-vault runs before every exec; one that reverts would lock the parent out.
        bad[5] = Execution(child, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_HOOK, agent, "")));
        // Found in review: Safe7579's multi-type install (type 0) would remove the module too.
        uint256[] memory types = new uint256[](1);
        types[0] = MODULE_TYPE_EXECUTOR;
        bytes[] memory contexts = new bytes[](1);
        contexts[0] = abi.encode(_prevExecutor(child, address(subVaults)), "");
        bad[6] = Execution(
            child,
            0,
            abi.encodeCall(IERC7579Account.uninstallModule, (0, address(subVaults), abi.encode(types, contexts, "")))
        );
        // A root of its own would let the sub-vault remove the module itself.
        bad[7] = Execution(
            child,
            0,
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(validator), Roots.ecdsa(agent))
            )
        );
        bytes4[8] memory sels = [
            IERC7579Account.uninstallModule.selector,
            MortiseSubVaults.onUninstall.selector,
            IERC7579Account.uninstallModule.selector,
            ISafeOwners.disableModule.selector,
            IERC7579Account.installModule.selector,
            IERC7579Account.installModule.selector,
            IERC7579Account.uninstallModule.selector,
            IERC7579Account.installModule.selector
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(parent);
            vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.CallNotAllowed.selector, bad[i].target, sels[i]));
            subVaults.exec(child, _encode(_one(bad[i])));
        }
        assertEq(subVaults.parentOf(child), parent, "still the parent's");
    }

    function test_OnlyCreatedSubVaultsAreMarked() public {
        // Any account can install the module and name a parent; only real sub-vaults are marked.
        address impostor = makeAddr("impostor");
        vm.prank(impostor);
        subVaults.onInstall(abi.encode(parent));
        assertEq(subVaults.parentOf(impostor), parent, "names the parent");
        assertFalse(subVaults.isSubVault(impostor), "not a sub-vault");
        assertTrue(subVaults.isSubVault(child), "the real one");

        // Found in review: a sub-vault someone deployed straight through the Safe factory is still
        // marked once createSubVault sees it, since only it can sit at the predicted address.
        address[] memory owners = new address[](1);
        owners[0] = subVaults.SEALED_OWNER();
        bytes memory init = abi.encodeCall(
            ISafe.setup,
            (
                owners,
                1,
                subVaults.CHILD_SETUP(),
                abi.encodeCall(MortiseChildSetup.setup, (parent)),
                SAFE7579,
                address(0),
                0,
                payable(address(0))
            )
        );
        vm.prank(makeAddr("anyone"));
        address made = ISafeProxyFactory(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_L2_SINGLETON, init, 2);
        assertEq(made, subVaults.predictSubVault(parent, 2), "same address");
        assertFalse(subVaults.isSubVault(made), "not seen yet");
        vm.expectEmit(address(subVaults));
        emit MortiseSubVaults.SubVaultCreated(parent, made, 2);
        assertEq(subVaults.createSubVault(parent, 2), made, "returned as is");
        assertTrue(subVaults.isSubVault(made), "marked");
        vm.recordLogs();
        subVaults.createSubVault(parent, 2);
        assertEq(vm.getRecordedLogs().length, 0, "logged once");
    }

    function test_ChildGateResetKeepsTheParentInControl() public {
        // The parent may reset the sub-vault's Gate settings; it still runs and sweeps the sub-vault.
        vm.prank(parent);
        subVaults.exec(child, _encode(_one(Execution(address(gate), 0, abi.encodeCall(MortiseGate.onUninstall, (""))))));
        assertFalse(gate.installed(child), "Gate settings reset");
        vm.prank(parent);
        subVaults.sweep(child, _tokens(USDG));
        assertEq(IERC20(USDG).balanceOf(child), 0, "still swept");
    }

    function test_RevertWhen_SubVaultTakesSubVaults() public {
        // A sub-vault cannot install the module a second time, as a parent or as anyone's child.
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(
            child, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        vm.prank(parent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseSubVaults.CallNotAllowed.selector, child, IERC7579Account.installModule.selector
            )
        );
        subVaults.exec(child, _encode(calls));
        assertFalse(subVaults.isParent(child), "never a parent");

        address grandchild = subVaults.createSubVault(child, 7);
        vm.prank(child);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.NotParent.selector, child, grandchild));
        subVaults.sweep(grandchild, _tokens(USDG));
    }

    /*//////////////////////////////////////////////////////////////
                                MERGE
    //////////////////////////////////////////////////////////////*/

    function test_MergeSweepsEverythingBack() public {
        // Freeze the sub-vault, sweep it, then end the link.
        _rootRuns(
            _single(
                address(subVaults),
                0,
                abi.encodeCall(
                    MortiseSubVaults.exec,
                    (child, _encode(_one(Execution(address(gate), 0, abi.encodeCall(MortiseGate.pause, (child))))))
                )
            )
        );
        assertTrue(gate.isPaused(child), "frozen");

        _rootRuns(_single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.sweep, (child, _tokens(ETH, USDG)))));
        assertEq(child.balance, 0, "no ETH left");
        assertEq(IERC20(USDG).balanceOf(child), 0, "no USDG left");
        assertEq(IERC20(USDG).balanceOf(parent), 1000e6, "USDG back");

        _rootRuns(_single(address(gate), 0, abi.encodeCall(MortiseGate.unlink, (child))));
        assertEq(gate.parentVault(child), address(0), "unlinked");
        assertEq(subVaults.parentOf(child), parent, "still controlled by the parent");
    }

    function test_SweepSkipsEmptyAndRefusesDuplicates() public {
        vm.prank(parent);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.DuplicateToken.selector, USDG));
        subVaults.sweep(child, _tokens(USDG, USDG));

        vm.prank(parent);
        vm.expectRevert(abi.encodeWithSelector(MortiseSubVaults.CallNotAllowed.selector, SAFE7579, bytes4(0xa9059cbb)));
        subVaults.sweep(child, _tokens(SAFE7579));

        address empty = makeAddr("token with no code");
        vm.prank(parent);
        uint256[] memory amounts = subVaults.sweep(child, _tokens(empty));
        assertEq(amounts[0], 0, "nothing to move");

        // Only tokens that moved are logged, with the amount that moved.
        vm.expectEmit(true, true, false, true, address(subVaults));
        emit MortiseSubVaults.Swept(child, USDG, 400e6);
        vm.prank(parent);
        amounts = subVaults.sweep(child, _tokens(empty, USDG));
        assertEq(amounts[1], 400e6, "all USDG");
        assertEq(IERC20(USDG).balanceOf(parent), 1000e6, "back at the parent");
    }

    /*//////////////////////////////////////////////////////////////
                         THE PARENT'S TIMELOCK
    //////////////////////////////////////////////////////////////*/

    function test_TimelockLetsSweepAndTighteningRunAtOnce() public {
        _installTimelock();
        Execution[] memory tighten = new Execution[](4);
        tighten[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 10e6, 1 days)));
        tighten[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.pause, (child)));
        tighten[2] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (parent, 100e6)));
        tighten[3] = Execution(parent, 1 ether, "");
        _rootRuns(_single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.exec, (child, _encode(tighten)))));
        assertEq(gate.cap(child, agent, USDG).limit, 10e6, "cap lowered");
        assertTrue(gate.isPaused(child), "paused");
        assertEq(IERC20(USDG).balanceOf(child), 300e6, "funds returned");

        _rootRuns(_single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.sweep, (child, _tokens(ETH, USDG)))));
        assertEq(IERC20(USDG).balanceOf(child), 0, "swept");
        _rootRuns(_single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.createSubVault, (parent, 2))));
    }

    function test_TimelockMakesSubVaultWideningWait() public {
        _installTimelock();
        address stranger = makeAddr("stranger");
        bytes[] memory wide = new bytes[](6);
        wide[0] = _exec(Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (stranger, type(uint64).max))));
        wide[1] = _exec(Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1000e6, 1 days))));
        wide[2] = _exec(Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (stranger, 1e6))));
        wide[3] = _exec(Execution(stranger, 1, ""));
        wide[4] = _exec(Execution(address(gate), 0, abi.encodeCall(MortiseGate.unpause, ())));
        // One widening call makes the whole batch wait.
        Execution[] memory mixed = new Execution[](2);
        mixed[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.pause, (child)));
        mixed[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (stranger, type(uint64).max)));
        wide[5] = _single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.exec, (child, _encode(mixed))));
        for (uint256 i; i < wide.length; ++i) {
            vm.prank(parent);
            vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.NotScheduled.selector, keccak256(wide[i])));
            timelock.preCheck(address(ENTRY_POINT), 0, abi.encodePacked(wide[i], address(ENTRY_POINT)));
            assertFalse(_send(wide[i]), "needs a schedule");
        }
        assertFalse(gate.isAgent(child, stranger), "no stranger");

        // Scheduled, it runs after the delay.
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (wide[0]))));
        vm.warp(block.timestamp + DELAY);
        _rootRuns(wide[0]);
        assertTrue(gate.isAgent(child, stranger), "scheduled widening ran");
    }

    /// @dev A sub-vault's own ERC-721 position back to the vault runs at once; to anyone else, or not its own,
    /// it waits.
    function test_TimelockLetsPositionsComeBackAtOnce() public {
        _installTimelock();
        address manager = makeAddr("position manager");
        address stranger = makeAddr("stranger");
        bytes memory home = _exec(Execution(manager, 0, _nftTransfer(child, parent, 1)));
        vm.prank(parent);
        timelock.preCheck(address(ENTRY_POINT), 0, abi.encodePacked(home, address(ENTRY_POINT)));

        bytes[] memory wide = new bytes[](3);
        wide[0] = _exec(Execution(manager, 0, _nftTransfer(child, stranger, 1)));
        wide[1] = _exec(Execution(manager, 0, _nftTransfer(stranger, parent, 1)));
        wide[2] = _exec(Execution(manager, 1, _nftTransfer(child, parent, 1)));
        for (uint256 i; i < wide.length; ++i) {
            vm.prank(parent);
            vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.NotScheduled.selector, keccak256(wide[i])));
            timelock.preCheck(address(ENTRY_POINT), 0, abi.encodePacked(wide[i], address(ENTRY_POINT)));
        }
    }

    function _nftTransfer(address from, address to, uint256 tokenId) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", from, to, tokenId);
    }

    function test_TimelockWaitsForTheSignerButNotToRemoveIt() public {
        _installTimelock();
        bytes memory install =
            abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""));
        assertFalse(_send(install), "installing waits");
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (install))));
        vm.warp(block.timestamp + DELAY);
        _rootRuns(install);
        assertTrue(IERC7579Account(parent).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(signer), ""), "on");

        _rootRuns(
            abi.encodeCall(
                IERC7579Account.uninstallModule,
                (MODULE_TYPE_VALIDATOR, address(signer), abi.encode(_prevValidator(parent, address(signer)), ""))
            )
        );
        assertFalse(IERC7579Account(parent).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(signer), ""), "off");

        // Removing another validator still waits.
        bytes memory other = abi.encodeCall(
            IERC7579Account.uninstallModule, (MODULE_TYPE_VALIDATOR, address(validator), abi.encode(address(1), ""))
        );
        assertFalse(_send(other), "removing the root validator waits");
        bytes memory otherFallback =
            abi.encodeCall(IERC7579Account.uninstallModule, (MODULE_TYPE_FALLBACK, address(validator), ""));
        assertFalse(_send(otherFallback), "removing another fallback waits");
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _childAgent() internal view returns (bytes memory) {
        Execution[] memory calls = new Execution[](4);
        calls[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        calls[1] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(family), true)));
        calls[2] = Execution(
            address(gate),
            0,
            abi.encodeCall(MortiseGate.setMarket, (address(family), bytes32(uint256(uint160(USDG))), true))
        );
        calls[3] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 100e6, 1 days)));
        return _encode(calls);
    }

    function _childAgentSends(address to, uint256 amount) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(family), abi.encode(USDG, to, amount));
        vm.prank(agent);
        gate.execute(child, actions);
    }

    /// @dev Paymaster-only mode, then the timelock with no destinations.
    function _installTimelock() internal {
        _rootRuns(_single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (true))));
        _rootRuns(
            abi.encodeCall(
                IERC7579Account.installModule,
                (MODULE_TYPE_HOOK, address(timelock), abi.encode(DELAY, new address[](0)))
            )
        );
        assertTrue(timelock.installed(parent), "timelock on");
    }

    function _exec(Execution memory call) internal view returns (bytes memory) {
        return _single(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.exec, (child, _encode(_one(call)))));
    }

    function _prevExecutor(address account, address module) internal view returns (address) {
        return _prev(account, module, "getExecutorsPaginated(address,uint256)");
    }

    function _prevValidator(address account, address module) internal view returns (address) {
        return _prev(account, module, "getValidatorsPaginated(address,uint256)");
    }

    /// @dev The entry before `module` in Safe7579's linked list, which uninstallModule needs.
    function _prev(address account, address module, string memory getter) internal view returns (address) {
        (bool ok, bytes memory ret) = account.staticcall(abi.encodeWithSignature(getter, address(1), uint256(10)));
        assertTrue(ok, "module list");
        (address[] memory list,) = abi.decode(ret, (address[], address));
        address prev = address(1);
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == module) return prev;
            prev = list[i];
        }
        revert("module not listed");
    }

    function _rootRuns(bytes memory callData) internal {
        assertTrue(_send(callData), "root userOp should run");
    }

    /// @dev Sends a parent root userOp and returns whether its execution succeeded.
    function _send(bytes memory callData) internal returns (bool success) {
        PackedUserOperation memory op = PackedUserOperation({
            sender: parent,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(parent, address(validator)),
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32((uint256(2_000_000) << 128) | uint256(6_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: validator.isPaymasterOnly(parent)
                ? abi.encodePacked(address(sponsor), uint128(200_000), uint128(50_000))
                : bytes(""),
            signature: ""
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        op.signature = abi.encodePacked(r, s, v);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.recordLogs();
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == USER_OP_EVENT) {
                (, success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                return success;
            }
        }
        revert("no UserOperationEvent");
    }

    function _single(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IERC7579Account.execute, (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(target, value, data))
        );
    }

    function _batch(Execution[] memory executions) internal pure returns (bytes memory) {
        return
            abi.encodeCall(IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(executions)));
    }

    function _encode(Execution[] memory calls) internal pure returns (bytes memory) {
        return ExecutionLib.encodeBatch(calls);
    }

    function _one(Execution memory e) internal pure returns (Execution[] memory list) {
        list = new Execution[](1);
        list[0] = e;
    }

    function _tokens(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _tokens(address a, address b) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }
}
