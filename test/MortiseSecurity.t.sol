// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib, ModeCode, CallType, ExecType, ModeSelector, ModePayload} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_VALIDATOR, MODULE_TYPE_EXECUTOR, MODULE_TYPE_HOOK} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {Roots} from "./Roots.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MorphoBlueAdapter, MarketParams} from "../src/adapters/MorphoBlueAdapter.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface ISafe7579Hooks {
    // Same ABI as Safe7579's EmergencyUninstall.
    struct EmergencyUninstall {
        address hook;
        uint256 hookType;
        bytes deInitData;
        uint256 nonce;
    }

    function emergencyUninstallHook(EmergencyUninstall calldata data, bytes calldata signature) external;
    function isModuleInstalled(uint256 moduleType, address module, bytes calldata context) external view returns (bool);
}

interface ISafeDomain {
    function domainSeparator() external view returns (bytes32);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IERC721Owner {
    function ownerOf(uint256 tokenId) external view returns (address);
}

interface INonfungibleMint {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params) external payable returns (uint256, uint128, uint256, uint256);
}

/// @notice The security modules on a Robinhood Chain fork, through the real EntryPoint, Safe and
/// Safe7579: multisig roots, guardian recovery, agent expiry, the pause button, and the timelock hook with its
/// destination list.
contract MortiseSecurityForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant USDE = 0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant POSITION_MANAGER = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    bytes32 internal constant MARKET_ID = 0xc845da65a020ddca5f132efa8fea79676d8edfdea504226a4c01e7a9e34cddd6;
    bytes32 internal constant USER_OP_EVENT =
        keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    uint32 internal constant DELAY = 2 days;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseTimelock internal timelock;
    MortiseFactory internal factory;
    MorphoBlueAdapter internal morpho;
    SponsorPaymaster internal sponsor;
    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal cold;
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
        timelock = new MortiseTimelock(
            address(gate),
            address(validator),
            address(new MortiseSubVaults(address(gate))),
            address(new MortiseSigner(address(validator)))
        );
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        morpho = new MorphoBlueAdapter();
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        cold = makeAddr("cold wallet");
        bundler = makeAddr("bundler");
        vault = factory.createVault(Roots.ecdsa(root), 1);
        vm.deal(vault, 10 ether);
        deal(USDG, vault, 1000e6);
        assertEq(IERC20(USDG).balanceOf(vault), 1000e6, "USDG funded");
        sponsor = new SponsorPaymaster(vault);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));
    }

    /*//////////////////////////////////////////////////////////////
                             K7: MULTISIG
    //////////////////////////////////////////////////////////////*/

    function test_MultisigRootNeedsThreshold() public {
        (address a, uint256 aPk) = makeAddrAndKey("member a");
        (address b,) = makeAddrAndKey("member b");
        (address c, uint256 cPk) = makeAddrAndKey("member c");
        (, uint256 strangerPk) = makeAddrAndKey("stranger");
        address multi = factory.createVault(_ecdsaRoot(_three(a, b, c), 2), 2);
        vm.deal(multi, 1 ether);
        bytes memory callData =
            _single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));

        PackedUserOperation memory op = _op(multi, callData);
        bytes32 hash = ENTRY_POINT.getUserOpHash(op);

        op.signature = _multisig(hash, _ids(0), _keys(aPk));
        _handle(op, _aa24());

        op.signature = _multisig(hash, _ids(0, 0), _keys(aPk, aPk));
        _handle(op, _aa24());

        op.signature = _multisig(hash, _ids(2, 0), _keys(cPk, aPk));
        _handle(op, _aa24());

        op.signature = _multisig(hash, _ids(0, 1), _keys(aPk, strangerPk));
        _handle(op, _aa24());

        op.signature = _multisig(hash, _ids(0, 3), _keys(aPk, cPk));
        _handle(op, _aa24());

        op.signature = _multisig(hash, _ids(0, 2), _keys(aPk, cPk));
        _handle(op, "");
        assertTrue(gate.isAgent(multi, agent), "two of three signed");
    }

    function test_RevertWhen_RootInvalid() public {
        (address a,) = makeAddrAndKey("member a");
        (address b,) = makeAddrAndKey("member b");
        (address c,) = makeAddrAndKey("member c");
        vm.expectRevert();
        factory.createVault(_ecdsaRoot(_three(a, b, c), 0), 3);
        vm.expectRevert();
        factory.createVault(_ecdsaRoot(_three(a, b, c), 4), 3);
        vm.expectRevert();
        factory.createVault(_ecdsaRoot(_three(a, b, a), 2), 3);
        vm.expectRevert();
        factory.createVault(_ecdsaRoot(new address[](0), 1), 3);
        address[] memory eleven = new address[](11);
        for (uint256 i; i < 11; ++i) {
            eleven[i] = address(uint160(0x1000 + i));
        }
        vm.expectRevert();
        factory.createVault(_ecdsaRoot(eleven, 2), 3);

        vm.prank(vault);
        vm.expectRevert(MortiseRootValidator.InvalidRoot.selector);
        validator.setRootKey(_ecdsaRoot(_three(a, b, a), 2));
    }

    function test_RootMovesToMultisig() public {
        (address a, uint256 aPk) = makeAddrAndKey("member a");
        (address b, uint256 bPk) = makeAddrAndKey("member b");
        address[] memory members = new address[](2);
        members[0] = a;
        members[1] = b;
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setRootKey, (_ecdsaRoot(members, 2))))
        );

        bytes memory callData =
            _single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        PackedUserOperation memory op = _op(vault, callData);
        // The old one-key signature is no longer a valid encoding for a two-key root.
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handleExpectingAnyRevert(op);

        op.signature = _multisig(ENTRY_POINT.getUserOpHash(op), _ids(0, 1), _keys(aPk, bPk));
        _handle(op, "");
        assertTrue(gate.isAgent(vault, agent), "the new root signed");
    }

    /*//////////////////////////////////////////////////////////////
                         K8: GUARDIAN RECOVERY
    //////////////////////////////////////////////////////////////*/

    function test_GuardiansReplaceTheRootAfterTheDelay() public {
        address[] memory guardians = _guardians();
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 2, 7 days)))
        );
        (address newOwner, uint256 newPk) = makeAddrAndKey("new owner");
        bytes memory newRoot = Roots.ecdsa(newOwner);
        bytes32 rootHash = keccak256(newRoot);

        vm.prank(guardians[0]);
        validator.approveRecovery(vault, newRoot);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, rootHash));
        validator.executeRecovery(vault, newRoot);

        vm.expectEmit(address(validator));
        emit MortiseRootValidator.RecoveryReady(vault, rootHash, block.timestamp + 7 days, newRoot);
        vm.prank(guardians[2]);
        validator.approveRecovery(vault, newRoot);

        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, rootHash));
        validator.executeRecovery(vault, newRoot);
        vm.warp(block.timestamp + 1);
        validator.executeRecovery(vault, newRoot);

        bytes memory callData =
            _single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        PackedUserOperation memory op = _op(vault, callData);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, _aa24());
        op.signature = _sign(newPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, "");
        assertTrue(gate.isAgent(vault, agent), "the recovered root signed");

        // A finished recovery cannot run again.
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, rootHash));
        validator.executeRecovery(vault, newRoot);
    }

    function test_RevertWhen_RecoveryNotByGuardians() public {
        address[] memory guardians = _guardians();
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 2, 7 days)))
        );
        address stranger = makeAddr("stranger");
        bytes memory newRoot = Roots.ecdsa(stranger);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.NotGuardian.selector, stranger));
        validator.approveRecovery(vault, newRoot);

        // One guardian approving twice is still one approval.
        vm.startPrank(guardians[0]);
        validator.approveRecovery(vault, newRoot);
        validator.approveRecovery(vault, newRoot);
        vm.stopPrank();
        assertEq(validator.recoveryOf(vault, keccak256(newRoot)).readyAt, 0, "one guardian is not enough");

        // Guardians of one vault are nobody for another.
        address other = factory.createVault(Roots.ecdsa(root), 9);
        vm.prank(guardians[0]);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.NotGuardian.selector, guardians[0]));
        validator.approveRecovery(other, newRoot);
    }

    function test_RootCancelsRecovery() public {
        address[] memory guardians = _guardians();
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 2, 7 days)))
        );
        bytes memory newRoot = Roots.ecdsa(makeAddr("new owner"));
        _approveTwice(guardians, newRoot);

        _rootRuns(_single(address(validator), 0, abi.encodeCall(MortiseRootValidator.cancelRecovery, ())));
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, keccak256(newRoot)));
        validator.executeRecovery(vault, newRoot);
    }

    function test_RootOrGuardianChangeVoidsRecovery() public {
        address[] memory guardians = _guardians();
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 2, 7 days)))
        );
        bytes memory newRoot = Roots.ecdsa(makeAddr("new owner"));

        _approveTwice(guardians, newRoot);
        _rootRuns(_single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setRootKey, (Roots.ecdsa(root)))));
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, keccak256(newRoot)));
        validator.executeRecovery(vault, newRoot);

        _approveTwice(guardians, newRoot);
        _rootRuns(
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 3, 7 days)))
        );
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(abi.encodeWithSelector(MortiseRootValidator.RecoveryNotReady.selector, keccak256(newRoot)));
        validator.executeRecovery(vault, newRoot);
    }

    function test_RevertWhen_GuardiansInvalid() public {
        address[] memory g = _guardians();
        vm.startPrank(vault);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 2, 7 days - 1);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 2, 90 days + 1);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 0, 7 days);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 4, 7 days);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(new address[](0), 1, 0);
        g[2] = g[0];
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 2, 7 days);
        g[2] = vault;
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 2, 7 days);
        g[2] = address(0);
        vm.expectRevert(MortiseRootValidator.InvalidGuardians.selector);
        validator.setGuardians(g, 2, 7 days);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                       K9 AND K10: AGENT TIME, PAUSE
    //////////////////////////////////////////////////////////////*/

    function test_AgentStopsAtItsTime() public {
        uint64 until = uint64(block.timestamp + 1 hours);
        _rootRuns(_single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, until))));
        vm.prank(agent);
        gate.execute(vault, new Action[](0));
        assertTrue(gate.isAgent(vault, agent), "agent before its time");

        vm.warp(until);
        assertFalse(gate.isAgent(vault, agent), "agent after its time");
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, agent));
        gate.execute(vault, new Action[](0));
    }

    function test_PauseFreezesAgentsUntilTheRootLifts() public {
        address pauser = makeAddr("pauser");
        address module = makeAddr("module");
        Execution[] memory settings = new Execution[](3);
        settings[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        settings[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setModule, (module, true, "")));
        settings[2] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (pauser)));
        _rootRuns(_batch(settings));

        vm.prank(pauser);
        gate.pause(vault);
        assertTrue(gate.isPaused(vault), "paused");

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault));
        gate.execute(vault, new Action[](0));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault));
        gate.trigger(vault, module);

        // The pauser has no settings of its own to reach the vault's.
        vm.startPrank(pauser);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, pauser));
        gate.unpause();
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, pauser));
        gate.setAgent(pauser, type(uint64).max);
        vm.stopPrank();

        // The root still moves funds while the vault is paused.
        _rootRuns(_single(cold, 1 ether, ""));
        assertEq(cold.balance, 1 ether, "root withdrew while paused");

        _rootRuns(_single(address(gate), 0, abi.encodeCall(MortiseGate.unpause, ())));
        vm.prank(agent);
        gate.execute(vault, new Action[](0));
    }

    function test_RevertWhen_StrangerPauses() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotPauser.selector, stranger));
        gate.pause(vault);
    }

    /*//////////////////////////////////////////////////////////////
                   K11 AND K12: TIMELOCK AND DESTINATIONS
    //////////////////////////////////////////////////////////////*/

    function test_TighteningRunsAtOnce() public {
        address agent2 = _withTimelock();
        Execution[] memory calls = new Execution[](12);
        calls[0] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent2, uint64(block.timestamp + 1 hours)))
        );
        calls[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setModule, (makeAddr("module"), false, "")));
        calls[2] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(morpho), false)));
        calls[3] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(morpho), MARKET_ID, false)));
        calls[4] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 50e6, 1 days)));
        calls[5] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, 0.995e48)));
        calls[6] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.pause, (vault)));
        calls[7] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setModule, (makeAddr("other"), false, "")));
        calls[8] = Execution(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancelAll, ()));
        calls[9] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, 0)));
        calls[10] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(morpho), false)));
        calls[11] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setOpenFloor, (agent, false)));
        _rootRuns(_batch(calls));
        assertFalse(gate.isAgent(vault, agent), "agent removed");
        assertTrue(gate.isPaused(vault), "paused");
        assertEq(gate.cap(vault, agent, USDG).limit, 50e6, "cap lowered");

        // Removing the Gate drops every agent and module at once, and says so.
        vm.expectEmit(address(gate));
        emit MortiseGate.Uninstalled(vault);
        _rootRuns(
            abi.encodeCall(
                IERC7579Account.uninstallModule,
                (MODULE_TYPE_EXECUTOR, address(gate), abi.encode(address(1), bytes("")))
            )
        );
        assertFalse(gate.installed(vault), "Gate removed");
    }

    function test_WideningNeedsASchedule() public {
        address agent2 = _withTimelock();
        address stranger = makeAddr("stranger");
        bytes[] memory wide = new bytes[](26);
        wide[0] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (stranger, type(uint64).max)));
        wide[1] = _single(
            address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent2, uint64(block.timestamp + 30 days)))
        );
        wide[2] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setModule, (stranger, true, "")));
        wide[3] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, stranger, true)));
        wide[4] = _single(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(morpho), bytes32(uint256(1)), true))
        );
        wide[5] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 200e6, 1 days)));
        wide[6] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 100e6, 2 days)));
        wide[7] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, 0.98e48)));
        wide[8] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (USDE, USDG, 0.99e48)));
        wide[9] = _single(address(gate), 0, abi.encodeCall(MortiseGate.unpause, ()));
        wide[10] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (stranger)));
        wide[11] =
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setRootKey, (Roots.ecdsa(stranger))));
        wide[12] = _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.setDelay, (1 days)));
        wide[13] = _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.setDestination, (stranger, true)));
        wide[14] = _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.setDestination, (cold, false)));
        wide[15] = _single(stranger, 1 ether, "");
        wide[16] = _single(USDG, 0, abi.encodeCall(IERC20.transfer, (stranger, 1e6)));
        wide[17] = _single(USDG, 0, abi.encodeCall(IERC20.approve, (stranger, 1e6)));
        wide[18] = abi.encodeCall(IERC7579Account.uninstallModule, (MODULE_TYPE_HOOK, address(timelock), ""));
        wide[19] = abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(timelock), ""));
        wide[20] = _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.cancelRecovery, ()));
        wide[21] = _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (false)));
        wide[22] = _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (true)));
        wide[23] = _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.setDelay, (DELAY + 1 days)));
        wide[24] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(morpho), true)));
        wide[25] = _single(address(gate), 0, abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        for (uint256 i; i < wide.length; ++i) {
            _assertNeedsSchedule(wide[i]);
        }

        // A delegatecall, even to a registered destination.
        bytes memory delegate = abi.encodeCall(
            IERC7579Account.execute,
            (
                ModeLib.encode(
                    CallType.wrap(0xFF), ExecType.wrap(0x00), ModeSelector.wrap(0x00), ModePayload.wrap(bytes22(0))
                ),
                abi.encodePacked(cold, bytes(""))
            )
        );
        _assertNeedsSchedule(delegate);

        // One widening call spoils a batch of tightening ones.
        Execution[] memory mixed = new Execution[](2);
        mixed[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.pause, (vault)));
        mixed[1] = Execution(stranger, 1 ether, "");
        _assertNeedsSchedule(_batch(mixed));

        // Turning one open-trading flag off does not carry turning another on.
        Execution[] memory flags = new Execution[](2);
        flags[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setOpenFloor, (agent, false)));
        flags[1] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(morpho), true)));
        _assertNeedsSchedule(_batch(flags));

        // A call to the vault itself.
        _assertNeedsSchedule(
            _single(
                vault, 0, abi.encodeCall(IERC7579Account.uninstallModule, (MODULE_TYPE_HOOK, address(timelock), ""))
            )
        );

        assertEq(stranger.balance, 0, "no ETH left");
        assertFalse(gate.isAgent(vault, stranger), "no agent added");
        assertTrue(ISafe7579Hooks(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "hook stays");
    }

    function test_ScheduledWideningRunsOnceInItsWindow() public {
        _withTimelock();
        address payee = makeAddr("payee");
        bytes memory wide = _single(payee, 1 ether, "");
        bytes32 op = keccak256(wide);

        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (wide))));
        uint256 ready = block.timestamp + DELAY;
        assertEq(timelock.readyAtOf(vault, op), ready, "ready time");

        vm.warp(ready - 1);
        _assertPreCheckReverts(wide, abi.encodeWithSelector(MortiseTimelock.NotReady.selector, op, ready));
        _rootFails(wide);

        vm.warp(ready);
        _rootRuns(wide);
        assertEq(payee.balance, 1 ether, "scheduled transfer ran");
        assertEq(timelock.readyAtOf(vault, op), 0, "schedule used up");
        _assertNeedsSchedule(wide);
        assertEq(payee.balance, 1 ether, "it ran once");

        // A matured schedule left too long expires.
        bytes memory other = _single(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (makeAddr("pauser"))));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (other))));
        vm.warp(block.timestamp + DELAY + timelock.GRACE());
        _assertPreCheckReverts(other, abi.encodeWithSelector(MortiseTimelock.Expired.selector, keccak256(other)));
        _rootFails(other);

        // A cancelled schedule never runs.
        bytes memory third =
            _single(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (makeAddr("third"), type(uint64).max)));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (third))));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancel, (keccak256(third)))));
        vm.warp(block.timestamp + DELAY);
        _assertNeedsSchedule(third);
    }

    function test_WithdrawToDestinationRunsAtOnce() public {
        _withTimelock();
        Execution[] memory out = new Execution[](2);
        out[0] = Execution(cold, 3 ether, "");
        out[1] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (cold, 400e6)));
        _rootRuns(_batch(out));
        assertEq(cold.balance, 3 ether, "ETH out");
        assertEq(IERC20(USDG).balanceOf(cold), 400e6, "USDG out");
    }

    /// @dev Found in review: without this, a stolen root could remove the Gate and leave Uniswap positions
    /// stuck in the vault until the guardians act. An ERC-721 of the vault's own goes to a registered
    /// destination at once; to anyone else, or not the vault's own, it waits.
    function test_PositionToDestinationRunsAtOnce() public {
        _withTimelock();
        uint256 first = _mintPosition();
        uint256 second = _mintPosition();
        address stranger = makeAddr("stranger");
        _assertNeedsSchedule(_single(POSITION_MANAGER, 0, _nftTransfer(true, vault, stranger, first)));
        _assertNeedsSchedule(_single(POSITION_MANAGER, 0, _nftTransfer(false, stranger, cold, first)));
        _assertNeedsSchedule(_single(POSITION_MANAGER, 1, _nftTransfer(false, vault, cold, first)));

        Execution[] memory out = new Execution[](2);
        out[0] = Execution(POSITION_MANAGER, 0, _nftTransfer(true, vault, cold, first));
        out[1] = Execution(POSITION_MANAGER, 0, _nftTransfer(false, vault, cold, second));
        _rootRuns(_batch(out));
        assertEq(IERC721Owner(POSITION_MANAGER).ownerOf(first), cold, "first position out");
        assertEq(IERC721Owner(POSITION_MANAGER).ownerOf(second), cold, "second position out");
    }

    function test_StolenRootCannotDrain() public {
        _withTimelock();
        address thief = makeAddr("thief");
        bytes memory steal = _single(thief, 10 ether, "");
        bytes memory cutRescue =
            _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.setDestination, (cold, false)));

        // The thief holds the root key: direct theft and cutting the rescue path both need a schedule.
        _rootFails(steal);
        _rootFails(cutRescue);
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (steal))));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (cutRescue))));

        // The owner, with the same key, cancels both and moves everything to the registered cold wallet at once.
        Execution[] memory rescue = new Execution[](4);
        rescue[0] = Execution(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancel, (keccak256(steal))));
        rescue[1] = Execution(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancel, (keccak256(cutRescue))));
        // 9 of the vault's 10 ETH; the sponsor pays this userOp's gas, so any amount would do.
        rescue[2] = Execution(cold, 9 ether, "");
        rescue[3] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (cold, 1000e6)));
        _rootRuns(_batch(rescue));

        vm.warp(block.timestamp + DELAY);
        _rootFails(steal);
        assertEq(thief.balance, 0, "thief got nothing");
        assertEq(cold.balance, 9 ether, "ETH rescued");
        assertEq(IERC20(USDG).balanceOf(cold), 1000e6, "USDG rescued");
    }

    function test_AgentsStillWorkUnderTheTimelock() public {
        _withTimelock();
        Action[] memory actions = new Action[](1);
        actions[0] =
            Action(address(morpho), abi.encode(MorphoBlueAdapter.Op.Supply, _market(), uint256(40e6), uint256(0)));
        vm.prank(agent);
        gate.execute(vault, actions);
        assertEq(IERC20(USDG).balanceOf(vault), 960e6, "the agent supplied through the Gate");
    }

    function test_RevertWhen_HookEmergencyUninstalled() public {
        _withTimelock();
        ISafe7579Hooks.EmergencyUninstall memory data = ISafe7579Hooks.EmergencyUninstall({
            hook: address(timelock), hookType: MODULE_TYPE_HOOK, deInitData: "", nonce: 1
        });
        bytes memory rootSig = _sign(rootPk, keccak256("emergency"));
        // Through the root validator, which signs no ERC-1271 message.
        vm.expectRevert();
        ISafe7579Hooks(vault).emergencyUninstallHook(data, abi.encodePacked(address(validator), rootSig));
        // Through Safe's own check, whose only owner is sealed.
        data.nonce = 2;
        vm.expectRevert();
        ISafe7579Hooks(vault).emergencyUninstallHook(data, abi.encodePacked(address(0), rootSig));
        assertTrue(ISafe7579Hooks(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "hook stays");
    }

    /// @dev Found in review: a signer that answered while the timelock was on would let a stolen
    /// root remove the hook through Safe7579's one-day emergency path. The signer stays silent under a hook.
    function test_RevertWhen_SignerUsedToRemoveTheTimelock() public {
        MortiseSigner signer = new MortiseSigner(address(validator));
        _rootRuns(
            _single(
                vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""))
            )
        );
        bytes32 message = keccak256("\x19Ethereum Signed Message:\n5hello");
        bytes memory messageSig = _sign(rootPk, _personalDigest(message));
        assertEq(
            IERC1271(vault).isValidSignature(message, abi.encodePacked(address(signer), messageSig)),
            bytes4(0x1626ba7e),
            "signs without a hook"
        );

        _withTimelock();
        assertEq(
            IERC1271(vault).isValidSignature(message, abi.encodePacked(address(signer), messageSig)),
            bytes4(0xffffffff),
            "silent under the timelock"
        );
        ISafe7579Hooks.EmergencyUninstall memory data = ISafe7579Hooks.EmergencyUninstall({
            hook: address(timelock), hookType: MODULE_TYPE_HOOK, deInitData: "", nonce: 1
        });
        bytes32 hash = keccak256(
            abi.encodePacked(
                hex"1901",
                ISafeDomain(vault).domainSeparator(),
                keccak256(
                    abi.encode(
                        keccak256("EmergencyUninstall(address hook,uint256 hookType,bytes deInitData,uint256 nonce)"),
                        data.hook,
                        data.hookType,
                        keccak256(data.deInitData),
                        data.nonce
                    )
                )
            )
        );
        vm.prank(makeAddr("anyone"));
        vm.expectRevert();
        ISafe7579Hooks(vault)
            .emergencyUninstallHook(data, abi.encodePacked(address(signer), _sign(rootPk, _personalDigest(hash))));
        assertTrue(ISafe7579Hooks(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "hook stays");
    }

    function test_RevertWhen_DestinationOrDelayInvalid() public {
        vm.prank(vault);
        validator.setPaymasterOnly(true);
        address[] memory bad = new address[](9);
        bad[0] = address(0);
        bad[1] = vault;
        bad[2] = address(timelock);
        bad[3] = address(gate);
        bad[4] = address(validator);
        bad[5] = SAFE7579;
        bad[6] = address(ENTRY_POINT);
        // Tokens sent to these would be stuck.
        bad[7] = timelock.SUB_VAULTS();
        bad[8] = timelock.SIGNER();
        for (uint256 i; i < bad.length; ++i) {
            address[] memory one = new address[](1);
            one[0] = bad[i];
            vm.prank(vault);
            vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.InvalidDestination.selector, bad[i]));
            timelock.onInstall(abi.encode(DELAY, one));
        }
        vm.startPrank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.InvalidDelay.selector, uint32(1 days - 1)));
        timelock.onInstall(abi.encode(uint32(1 days - 1), new address[](0)));
        vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.InvalidDelay.selector, uint32(30 days + 1)));
        timelock.onInstall(abi.encode(uint32(30 days + 1), new address[](0)));
        vm.stopPrank();
    }

    function test_RootCallsOnlyTheAccountEntryPoints() public {
        // Safe7579's validateUserOp, reached as callData, would move the vault's ETH into its EntryPoint deposit.
        PackedUserOperation memory fake;
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeWithSelector(bytes4(0x19822f7c), fake, bytes32(0), uint256(9 ether));
        calls[1] = abi.encodeWithSignature("initializeAccountWithValidators((address,bytes,uint256)[])", new bytes[](0));
        calls[2] = hex"";
        for (uint256 i; i < calls.length; ++i) {
            PackedUserOperation memory op = _op(vault, calls[i]);
            op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
            _handle(op, _aa24());
        }
        assertEq(ENTRY_POINT.balanceOf(vault), 0, "nothing deposited");
    }

    function test_PaymasterOnlyStopsGasFeeDrain() public {
        _withTimelock();
        assertTrue(validator.isPaymasterOnly(vault), "the timelock needs paymaster-only mode");

        // A thief with the root key signs a userOp with a huge gas price and fee and bundles it himself.
        address thief = makeAddr("thief");
        uint256 vaultEth = vault.balance;
        PackedUserOperation memory op = _op(vault, _single(thief, 1 ether, ""));
        op.paymasterAndData = "";
        op.accountGasLimits = bytes32((uint256(400_000) << 128) | uint256(400_000));
        op.preVerificationGas = 9_000_000;
        op.gasFees = bytes32((uint256(1e12) << 128) | uint256(1e12));
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.expectRevert(_aa24());
        vm.prank(thief, thief);
        ENTRY_POINT.handleOps(ops, payable(thief));
        assertEq(vault.balance, vaultEth, "vault ETH untouched");
        assertEq(thief.balance, 0, "thief got nothing");

        // The same root signature passes the validator once a paymaster is named.
        op.paymasterAndData = abi.encodePacked(makeAddr("paymaster"), uint128(100_000), uint128(100_000));
        bytes32 hash = ENTRY_POINT.getUserOpHash(op);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(hash));
        vm.prank(vault);
        assertEq(validator.validateUserOp(op, hash), 0, "valid with a paymaster");
    }

    /// @dev Found in review: EntryPoint v0.7 treats a paymaster field of address(0) as no paymaster and charges
    /// the account, so a stolen root could drain the vault's ETH through gas fees despite paymaster-only mode.
    function test_RevertWhen_PaymasterIsZero() public {
        _withTimelock();
        address thief = makeAddr("thief");
        uint256 vaultEth = vault.balance;
        PackedUserOperation memory op =
            _op(vault, _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancelAll, ())));
        op.paymasterAndData = abi.encodePacked(address(0), uint128(0), uint128(0));
        uint256 pvg = 20_000_000;
        uint256 fee = vaultEth / (800_000 + pvg);
        op.accountGasLimits = bytes32((uint256(400_000) << 128) | uint256(400_000));
        op.preVerificationGas = pvg;
        op.gasFees = bytes32((fee << 128) | fee);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.expectRevert(_aa24());
        vm.prank(thief, thief);
        ENTRY_POINT.handleOps(ops, payable(thief));
        assertEq(vault.balance, vaultEth, "vault ETH untouched");
        assertEq(thief.balance, 0, "thief got nothing");

        // Fewer than 20 bytes cannot name a paymaster either.
        op.paymasterAndData = hex"01";
        bytes32 hash = ENTRY_POINT.getUserOpHash(op);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(hash));
        vm.prank(vault);
        assertEq(validator.validateUserOp(op, hash), 1, "no paymaster named");
    }

    function test_GuardiansBeatAStolenRoot() public {
        _withTimelock();
        address[] memory guardians = _guardians();
        bytes memory setGuardians =
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setGuardians, (guardians, 2, 7 days)));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (setGuardians))));
        vm.warp(block.timestamp + DELAY);
        _rootRuns(setGuardians);

        (address newOwner, uint256 newPk) = makeAddrAndKey("new owner");
        bytes memory newRoot = Roots.ecdsa(newOwner);
        _approveTwice(guardians, newRoot);
        uint256 ready = block.timestamp + 7 days;

        // The thief cannot cancel the recovery at once. He schedules it under two encodings; the owner clears
        // every schedule with one call before they mature.
        bytes memory stop = _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.cancelRecovery, ()));
        Execution[] memory one = new Execution[](1);
        one[0] = Execution(address(validator), 0, abi.encodeCall(MortiseRootValidator.cancelRecovery, ()));
        bytes memory stop2 = _batch(one);
        _rootFails(stop);
        _rootFails(stop2);
        for (uint256 i; i < 4; ++i) {
            _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (stop))));
            _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (stop2))));
            vm.warp(block.timestamp + DELAY - 1);
            _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.cancelAll, ())));
            assertEq(timelock.readyAtOf(vault, keccak256(stop)), 0, "cleared");
            assertEq(timelock.readyAtOf(vault, keccak256(stop2)), 0, "cleared");
        }
        assertGe(block.timestamp, ready, "the recovery delay has passed");
        validator.executeRecovery(vault, newRoot);

        PackedUserOperation memory op = _op(vault, stop);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, _aa24());
        op.signature = _sign(newPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, "");
    }

    function test_PaymasterOnlyStaysWhileTheHookIsInstalled() public {
        _withTimelock();
        bytes memory drop =
            _single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (false)));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (drop))));
        vm.warp(block.timestamp + DELAY);
        // The schedule has matured, but the validator refuses while a hook is installed.
        _rootFails(drop);
        assertTrue(validator.isPaymasterOnly(vault), "still paymaster-only");
        vm.prank(vault);
        vm.expectRevert(MortiseRootValidator.HookInstalled.selector);
        validator.setPaymasterOnly(false);
    }

    function test_RevertWhen_TimelockWithoutPaymasterOnly() public {
        address[] memory none = new address[](0);
        _rootFails(
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_HOOK, address(timelock), abi.encode(DELAY, none))
            )
        );
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseTimelock.PaymasterRequired.selector, vault));
        timelock.onInstall(abi.encode(DELAY, none));
    }

    function test_DirectOnUninstallLeavesTheHookRemovable() public {
        _withTimelock();
        bytes memory direct = _single(address(timelock), 0, abi.encodeCall(MortiseTimelock.onUninstall, ("")));
        bytes memory later = _single(address(gate), 0, abi.encodeCall(MortiseGate.unpause, ()));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (later))));
        _rootRuns(_single(address(timelock), 0, abi.encodeCall(MortiseTimelock.schedule, (direct))));
        vm.warp(block.timestamp + DELAY);
        _rootRuns(direct);
        assertFalse(timelock.installed(vault), "the hook state is cleared");
        // Views no longer report the cleared install.
        assertEq(timelock.delayOf(vault), 0, "no delay");
        assertEq(timelock.readyAtOf(vault, keccak256(later)), 0, "no schedule");

        // Safe7579 still lists the hook, and the root can remove it.
        _rootRuns(abi.encodeCall(IERC7579Account.uninstallModule, (MODULE_TYPE_HOOK, address(timelock), "")));
        assertFalse(ISafe7579Hooks(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "removed");
    }

    /// @dev Any single Gate setting the root sends without a schedule either runs and leaves the vault no
    /// looser, or does not run at all.
    function testFuzz_UnscheduledGateCallsOnlyTighten(
        uint8 which,
        uint8 actorPick,
        uint64 until,
        uint128 limit,
        uint64 period,
        uint256 rate,
        bool flag
    ) public {
        address agent2 = _withTimelock();
        address[3] memory actors = [agent, agent2, makeAddr("someone")];
        address actor = actors[actorPick % 3];
        bytes memory data;
        uint8 w = which % 8;
        if (w == 0) data = abi.encodeCall(MortiseGate.setAgent, (actor, until));
        else if (w == 1) data = abi.encodeCall(MortiseGate.setModule, (actor, flag, ""));
        else if (w == 2) data = abi.encodeCall(MortiseGate.setAdapterAccess, (actor, address(morpho), flag));
        else if (w == 3) data = abi.encodeCall(MortiseGate.setMarket, (address(morpho), MARKET_ID, flag));
        else if (w == 4) data = abi.encodeCall(MortiseGate.setCap, (actor, USDG, limit, period));
        else if (w == 5) data = abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, rate));
        else if (w == 6) data = abi.encodeCall(MortiseGate.setPauser, (actor));
        else data = abi.encodeCall(MortiseGate.unpause, ());

        uint64 untilBefore = gate.agentUntil(vault, actor);
        bool moduleBefore = gate.isModule(vault, actor);
        bool useBefore = gate.canUse(vault, actor, address(morpho));
        bool marketBefore = gate.isMarket(vault, address(morpho), MARKET_ID);
        MortiseGate.Cap memory capBefore = gate.cap(vault, actor, USDG);
        uint256 rateBefore = gate.minRate(vault, USDG, USDE);
        address pauserBefore = gate.pauser(vault);

        _send(_single(address(gate), 0, data));

        assertLe(gate.agentUntil(vault, actor), untilBefore, "agent time");
        assertTrue(!gate.isModule(vault, actor) || moduleBefore, "module");
        assertTrue(!gate.canUse(vault, actor, address(morpho)) || useBefore, "adapter access");
        assertTrue(!gate.isMarket(vault, address(morpho), MARKET_ID) || marketBefore, "market");
        MortiseGate.Cap memory capAfter = gate.cap(vault, actor, USDG);
        assertEq(capAfter.period, capBefore.period, "cap period");
        assertLe(capAfter.limit, capBefore.limit, "cap limit");
        assertGe(gate.minRate(vault, USDG, USDE), rateBefore, "floor");
        assertEq(gate.pauser(vault), pauserBefore, "pauser");
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Gives the vault an agent, a second agent that expires, Morpho access and limits, then installs the
    /// timelock with `cold` as its only destination. Returns the second agent.
    /// @dev A full-range WETH/USDG position (0.01% pool) minted straight to the vault.
    function _mintPosition() internal returns (uint256 tokenId) {
        deal(WETH, vault, 0.01 ether);
        deal(USDG, vault, IERC20(USDG).balanceOf(vault) + 50e6);
        vm.startPrank(vault);
        IERC20(WETH).approve(POSITION_MANAGER, 0.01 ether);
        IERC20(USDG).approve(POSITION_MANAGER, 50e6);
        (tokenId,,,) = INonfungibleMint(POSITION_MANAGER)
            .mint(
                INonfungibleMint.MintParams(
                    WETH, USDG, 100, -887272, 887272, 0.01 ether, 50e6, 0, 0, vault, block.timestamp
                )
            );
        IERC20(WETH).approve(POSITION_MANAGER, 0);
        IERC20(USDG).approve(POSITION_MANAGER, 0);
        vm.stopPrank();
    }

    function _nftTransfer(bool safe, address from, address to, uint256 tokenId) internal pure returns (bytes memory) {
        return safe
            ? abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", from, to, tokenId)
            : abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, tokenId);
    }

    function _withTimelock() internal returns (address agent2) {
        agent2 = makeAddr("agent 2");
        Execution[] memory settings = new Execution[](7);
        settings[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        settings[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent2, uint64(block.timestamp + 1 days)))
        );
        settings[2] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(morpho), true)));
        settings[3] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(morpho), MARKET_ID, true)));
        settings[4] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (agent, USDG, 100e6, 1 days)));
        settings[5] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, 0.99e48)));
        settings[6] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setModule, (makeAddr("module"), true, "")));
        _rootRuns(_batch(settings));
        _rootRuns(_single(address(validator), 0, abi.encodeCall(MortiseRootValidator.setPaymasterOnly, (true))));

        address[] memory destinations = new address[](1);
        destinations[0] = cold;
        _rootRuns(
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_HOOK, address(timelock), abi.encode(DELAY, destinations))
            )
        );
        assertTrue(timelock.isDestination(vault, cold), "cold wallet registered");
        assertEq(timelock.delayOf(vault), DELAY, "delay");
    }

    /// @dev The root userOp fails, and the hook names the missing schedule as the reason.
    function _assertNeedsSchedule(bytes memory callData) internal {
        _assertPreCheckReverts(
            callData, abi.encodeWithSelector(MortiseTimelock.NotScheduled.selector, keccak256(callData))
        );
        _rootFails(callData);
    }

    /// @dev Calls the hook exactly as Safe7579 does for a root userOp: from the vault, with the EntryPoint as
    /// sender and the callData followed by the EntryPoint's address.
    function _assertPreCheckReverts(bytes memory callData, bytes memory reason) internal {
        vm.prank(vault);
        vm.expectRevert(reason);
        timelock.preCheck(address(ENTRY_POINT), 0, abi.encodePacked(callData, address(ENTRY_POINT)));
    }

    function _rootRuns(bytes memory callData) internal {
        assertTrue(_send(callData), "root userOp should run");
    }

    function _rootFails(bytes memory callData) internal {
        assertFalse(_send(callData), "root userOp should fail");
    }

    /// @dev Sends a root-signed userOp and returns whether its execution succeeded.
    function _send(bytes memory callData) internal returns (bool success) {
        PackedUserOperation memory op = _op(vault, callData);
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        vm.recordLogs();
        _handle(op, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == USER_OP_EVENT) {
                (, success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                return success;
            }
        }
        revert("no UserOperationEvent");
    }

    function _op(address sender, bytes memory callData) internal view returns (PackedUserOperation memory) {
        return PackedUserOperation({
            sender: sender,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(sender, address(validator)),
            initCode: "",
            callData: callData,
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            // In paymaster-only mode the vault's gas comes from the sponsor's deposit.
            paymasterAndData: validator.isPaymasterOnly(sender) && sender == vault
                ? abi.encodePacked(address(sponsor), uint128(200_000), uint128(50_000))
                : bytes(""),
            signature: ""
        });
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

    function _handle(PackedUserOperation memory op, bytes memory expectedRevert) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        if (expectedRevert.length != 0) vm.expectRevert(expectedRevert);
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }

    function _handleExpectingAnyRevert(PackedUserOperation memory op) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.expectRevert();
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }

    function _aa24() internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error");
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _multisig(bytes32 userOpHash, uint256[] memory ids, uint256[] memory pks)
        internal
        pure
        returns (bytes memory)
    {
        MortiseRootValidator.MemberSignature[] memory sigs = new MortiseRootValidator.MemberSignature[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            sigs[i] =
                MortiseRootValidator.MemberSignature(ids[i], _sign(pks[i], ECDSA.toEthSignedMessageHash(userOpHash)));
        }
        return abi.encode(sigs);
    }

    /// @dev ERC-7739 PersonalSign digest for the vault, written from the ERC-7739 text.
    function _personalDigest(bytes32 hash) internal view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Mortise"),
                keccak256("1"),
                block.chainid,
                vault
            )
        );
        bytes32 structHash = keccak256(abi.encode(keccak256("PersonalSign(bytes prefixed)"), hash));
        return keccak256(abi.encodePacked(hex"1901", domain, structHash));
    }

    function _ecdsaRoot(address[] memory signers, uint256 threshold) internal pure returns (bytes memory) {
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](signers.length);
        for (uint256 i; i < signers.length; ++i) {
            members[i] =
                MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, signers[i], bytes32(0), bytes32(0));
        }
        return abi.encode(members, threshold);
    }

    function _guardians() internal returns (address[] memory g) {
        g = _three(makeAddr("guardian 1"), makeAddr("guardian 2"), makeAddr("guardian 3"));
    }

    function _approveTwice(address[] memory guardians, bytes memory newRoot) internal {
        vm.prank(guardians[0]);
        validator.approveRecovery(vault, newRoot);
        vm.prank(guardians[1]);
        validator.approveRecovery(vault, newRoot);
    }

    function _market() internal pure returns (MarketParams memory) {
        return MarketParams({
            loanToken: USDG,
            collateralToken: USDE,
            oracle: 0xE64849bd4AD03DfaBbe02bb521de19997a19055f,
            irm: 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1,
            lltv: 0.915e18
        });
    }

    function _three(address a, address b, address c) internal pure returns (address[] memory list) {
        list = new address[](3);
        list[0] = a;
        list[1] = b;
        list[2] = c;
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory list) {
        list = new uint256[](2);
        list[0] = a;
        list[1] = b;
    }

    function _keys(uint256 a) internal pure returns (uint256[] memory list) {
        return _ids(a);
    }

    function _keys(uint256 a, uint256 b) internal pure returns (uint256[] memory list) {
        return _ids(a, b);
    }
}
