// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action, CallRule, Plan, ANY_FAMILY_VAULT} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {UniswapV4Adapter, PoolKey} from "../src/adapters/UniswapV4Adapter.sol";
import {FamilyTransferAdapter, IERC20Transfer} from "../src/adapters/FamilyTransferAdapter.sol";
import {HostileAdapter} from "./MortiseRedTeam.t.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice Vault families on a Robinhood Chain fork: links need both sides, stay one level deep, end from
/// either side or when either side removes the Gate, and family transfers only ever reach a family vault.
contract MortiseFamilyForkTest is Test {
    uint256 internal constant FORK_BLOCK = 125574635;
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    bytes32 internal constant ETH_POOL_ID = 0x387bf619da4d3fb62bb276482693dba1b9b3520f573cabdfe033384a24125982;
    // Safe7579's executor list starts at this sentinel entry.
    address internal constant SENTINEL = address(1);

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    UniswapV4Adapter internal uniswap;
    FamilyTransferAdapter internal family;
    HostileAdapter internal hostile;
    uint256 internal parentPk;
    uint256 internal childPk;
    address internal parent;
    address internal child;
    address internal sibling;
    address internal outsider;
    address internal grandchild;
    address internal otherParent;
    address internal agent;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), FORK_BLOCK);
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }

        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        uniswap = new UniswapV4Adapter(address(gate));
        family = new FamilyTransferAdapter(address(gate));
        hostile = new HostileAdapter();
        address parentRoot;
        address childRoot;
        (parentRoot, parentPk) = makeAddrAndKey("parent root");
        (childRoot, childPk) = makeAddrAndKey("child root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");

        // The parent and the children are held by different root keys: each side consents with its own key.
        parent = _createVault(parentRoot, 1);
        otherParent = _createVault(parentRoot, 2);
        child = _createVault(childRoot, 3);
        sibling = _createVault(childRoot, 4);
        outsider = _createVault(childRoot, 5);
        grandchild = _createVault(childRoot, 6);
        address[6] memory all = [parent, otherParent, child, sibling, outsider, grandchild];
        for (uint256 i; i < all.length; ++i) {
            vm.deal(all[i], 1 ether);
        }
        vm.deal(child, 2 ether);

        Execution[] memory settings = new Execution[](12);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, true)));
        settings[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(family), true)));
        settings[2] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(uniswap), true)));
        settings[3] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(hostile), true)));
        settings[4] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(family), _tokenMarket(USDG), true)));
        settings[5] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(family), _tokenMarket(ETH), true)));
        settings[6] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(uniswap), ETH_POOL_ID, true)));
        settings[7] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(hostile), bytes32(0), true)));
        settings[8] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 1 ether, 1 days)));
        settings[9] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1000e6, 1 days)));
        settings[10] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 1500e6)));
        settings[11] = _gateCall(abi.encodeCall(MortiseGate.proposeParent, (parent)));
        _rootBatch(child, childPk, settings);
        _rootBatch(sibling, childPk, _one(_gateCall(abi.encodeCall(MortiseGate.proposeParent, (parent)))));

        Execution[] memory accept = new Execution[](2);
        accept[0] = _gateCall(abi.encodeCall(MortiseGate.acceptChild, (child)));
        accept[1] = _gateCall(abi.encodeCall(MortiseGate.acceptChild, (sibling)));
        _rootBatch(parent, parentPk, accept);

        // EntryPoint does not revert when a batch fails, so check that everything landed.
        assertTrue(gate.canUse(child, agent, address(hostile)), "child settings");
        assertEq(gate.parentVault(child), parent, "child linked");
        assertEq(gate.parentVault(sibling), parent, "sibling linked");
        assertEq(gate.childCount(parent), 2, "two children");
    }

    // Links

    function test_LinkNeedsBothSides() public {
        _rootBatch(outsider, childPk, _one(_gateCall(abi.encodeCall(MortiseGate.proposeParent, (otherParent)))));
        assertEq(gate.proposedParent(outsider), otherParent, "proposed");
        assertFalse(gate.isFamily(outsider, otherParent), "not family before the parent accepts");

        _rootBatch(otherParent, parentPk, _one(_gateCall(abi.encodeCall(MortiseGate.acceptChild, (outsider)))));
        assertEq(gate.parentVault(outsider), otherParent, "linked");
        assertEq(gate.proposedParent(outsider), address(0), "proposal cleared");
        assertEq(gate.childCount(otherParent), 1, "child counted");
        assertTrue(gate.isFamily(outsider, otherParent) && gate.isFamily(otherParent, outsider), "family both ways");
        assertFalse(gate.isFamily(outsider, child), "other families stay apart");
    }

    function test_RevertWhen_LinkNotConsented() public {
        // A parent cannot adopt a vault that never proposed it.
        vm.prank(otherParent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotProposedParent.selector, outsider));
        gate.acceptChild(outsider);

        // A vault proposes only for itself, and only when the Gate is installed on it.
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, stranger));
        gate.proposeParent(otherParent);
    }

    function test_RevertWhen_VaultAdoptsItself() public {
        // Found by the Halmos family proof: a vault that proposed itself could become its own parent.
        vm.prank(outsider);
        gate.proposeParent(outsider);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotProposedParent.selector, outsider));
        gate.acceptChild(outsider);
        assertEq(gate.parentVault(outsider), address(0), "no self link");
    }

    function test_RevertWhen_FamilyDeeperThanOneLevel() public {
        // A child cannot take children of its own.
        vm.prank(grandchild);
        gate.proposeParent(child);
        vm.prank(child);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotProposedParent.selector, grandchild));
        gate.acceptChild(grandchild);

        // A linked child cannot be adopted by a second parent.
        vm.prank(child);
        gate.proposeParent(otherParent);
        vm.prank(otherParent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotProposedParent.selector, child));
        gate.acceptChild(child);

        // A parent cannot become a child.
        vm.prank(parent);
        gate.proposeParent(otherParent);
        vm.prank(otherParent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotProposedParent.selector, parent));
        gate.acceptChild(parent);
    }

    function test_UnlinkFromEitherSide() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotLinked.selector, sibling));
        gate.unlink(sibling);

        _rootBatch(child, childPk, _one(_gateCall(abi.encodeCall(MortiseGate.unlink, (child)))));
        assertEq(gate.parentVault(child), address(0), "child left");
        assertEq(gate.childCount(parent), 1, "one child left");
        assertFalse(gate.isFamily(child, parent), "no longer family with the parent");
        assertFalse(gate.isFamily(child, sibling), "no longer family with the sibling");
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, parent));
        _runExpectingRevert(address(family), abi.encode(ETH, parent, uint256(0.1 ether)));

        _rootBatch(parent, parentPk, _one(_gateCall(abi.encodeCall(MortiseGate.unlink, (sibling)))));
        assertEq(gate.parentVault(sibling), address(0), "parent let the sibling go");
        assertEq(gate.childCount(parent), 0, "no children left");
    }

    function test_GateReinstallStartsClean() public {
        Execution memory uninstall = Execution(
            child,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule, (MODULE_TYPE_EXECUTOR, address(gate), abi.encode(SENTINEL, bytes("")))
            )
        );
        _rootBatch(child, childPk, _one(uninstall));
        assertFalse(IERC7579Account(child).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(gate), ""), "removed");
        assertFalse(gate.installed(child), "Gate knows it was removed");
        assertEq(gate.parentVault(child), address(0), "removal ends the link");
        assertEq(gate.childCount(parent), 1, "parent count follows");

        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(family), abi.encode(ETH, parent, uint256(0.1 ether)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, child));
        gate.execute(child, actions);

        Execution memory install = Execution(
            child, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(gate), ""))
        );
        _rootBatch(child, childPk, _one(install));
        assertTrue(gate.installed(child), "installed again");
        assertEq(gate.epoch(child), 2, "new epoch");
        assertFalse(gate.isAgent(child, agent), "old agent gone");
        assertFalse(gate.canUse(child, agent, address(family)), "old access gone");
        assertEq(gate.cap(child, agent, ETH).limit, 0, "old cap gone");
        assertEq(gate.minRate(child, ETH, USDG), 0, "old floor gone");
    }

    function test_ParentGateRemovalEndsTheFamily() public {
        Execution memory uninstall = Execution(
            parent,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule, (MODULE_TYPE_EXECUTOR, address(gate), abi.encode(SENTINEL, bytes("")))
            )
        );
        _rootBatch(parent, parentPk, _one(uninstall));
        assertFalse(gate.installed(parent), "parent removed the Gate");
        assertEq(gate.parentVault(child), parent, "the raw link stays until someone unlinks");
        assertEq(gate.liveParent(child), address(0), "but it no longer counts");
        assertFalse(gate.isFamily(child, parent), "no longer family with the parent");
        assertFalse(gate.isFamily(child, sibling), "no longer family with the sibling");
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, parent));
        _runExpectingRevert(address(family), abi.encode(ETH, parent, uint256(0.1 ether)));
        _assertZeroIsNotFamily();

        // A new install of the Gate on the parent does not bring the old links back.
        Execution memory install = Execution(
            parent, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(gate), ""))
        );
        _rootBatch(parent, parentPk, _one(install));
        assertEq(gate.epoch(parent), 2, "parent on a new epoch");
        assertFalse(gate.isFamily(child, parent), "old link stays lapsed");
        assertFalse(gate.isFamily(child, sibling), "siblings stay apart");

        // The child can leave the lapsed link and both sides can link again.
        Execution[] memory again = new Execution[](2);
        again[0] = _gateCall(abi.encodeCall(MortiseGate.unlink, (child)));
        again[1] = _gateCall(abi.encodeCall(MortiseGate.proposeParent, (parent)));
        _rootBatch(child, childPk, again);
        _rootBatch(parent, parentPk, _one(_gateCall(abi.encodeCall(MortiseGate.acceptChild, (child)))));
        assertEq(gate.parentEpoch(child), 2, "linked on the new epoch");
        assertEq(gate.liveParent(child), parent, "live again");
        assertTrue(gate.isFamily(child, parent), "family again");
        assertFalse(gate.isFamily(child, sibling), "the sibling's link is still the lapsed one");
    }

    // Family transfers

    function test_FamilyTransferUsdgToParent() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        uint256 childBefore = IERC20(USDG).balanceOf(child);
        uint256 parentBefore = IERC20(USDG).balanceOf(parent);

        _run(address(family), abi.encode(USDG, parent, uint256(50e6)));
        assertEq(childBefore - IERC20(USDG).balanceOf(child), 50e6, "left the child");
        assertEq(IERC20(USDG).balanceOf(parent) - parentBefore, 50e6, "reached the parent");
        assertEq(gate.cap(child, agent, USDG).used, 50e6, "charged to the agent's cap");
    }

    function test_FamilyTransferEthToSibling() public {
        uint256 siblingBefore = sibling.balance;
        _run(address(family), abi.encode(ETH, sibling, uint256(0.2 ether)));
        assertEq(sibling.balance - siblingBefore, 0.2 ether, "reached the sibling");
        assertEq(gate.cap(child, agent, ETH).used, 0.2 ether, "charged to the agent's cap");
    }

    function test_RevertWhen_TransferOutsideFamily() public {
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, outsider));
        _runExpectingRevert(address(family), abi.encode(ETH, outsider, uint256(0.1 ether)));

        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, child));
        _runExpectingRevert(address(family), abi.encode(USDG, child, uint256(1e6)));

        vm.expectRevert(FamilyTransferAdapter.ZeroAmount.selector);
        _runExpectingRevert(address(family), abi.encode(USDG, parent, uint256(0)));
    }

    function test_RevertWhen_TransferTokenNotAllowed() public {
        address usde = 0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34;
        vm.expectRevert(
            abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(family), _tokenMarket(usde))
        );
        _runExpectingRevert(address(family), abi.encode(usde, parent, uint256(1e18)));
    }

    function test_GateMatchesFamilyRuleItself() public {
        // A hostile adapter with the family rule can reach a family vault, and nothing else.
        CallRule[] memory rules = new CallRule[](1);
        rules[0] = CallRule(ANY_FAMILY_VAULT, bytes4(0));
        address[] memory tokens = new address[](1);
        tokens[0] = ETH;

        hostile.load(rules, _ethTo(outsider, 0.1 ether), tokens);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CallNotAllowed.selector, outsider, bytes4(0)));
        _runExpectingRevert(address(hostile), "");

        uint256 parentBefore = parent.balance;
        hostile.load(rules, _ethTo(parent, 0.1 ether), tokens);
        _run(address(hostile), "");
        assertEq(parent.balance - parentBefore, 0.1 ether, "family vault reached");
    }

    function test_ZeroAddressIsNeverFamily() public {
        // The parent has no parent of its own, the case where address(0) could pass for one.
        assertFalse(gate.isFamily(parent, address(0)), "parent and zero");
        assertFalse(gate.isFamily(address(0), parent), "zero and parent");
        assertFalse(gate.isFamily(outsider, address(0)), "unlinked vault and zero");
        assertFalse(gate.isFamily(address(0), address(0)), "zero and zero");
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, address(0)));
        family.plan(parent, abi.encode(ETH, address(0), uint256(1)));
        _assertZeroIsNotFamily();
    }

    function testFuzz_FamilyPlanPaysOnlyFamily(address token, address anyone, uint8 pick, uint256 amount) public {
        address[6] memory candidates = [parent, sibling, child, outsider, otherParent, anyone];
        address to = candidates[pick % candidates.length];
        bytes memory data = abi.encode(token, to, amount);
        if (amount == 0) {
            vm.expectRevert(FamilyTransferAdapter.ZeroAmount.selector);
            family.plan(child, data);
            return;
        }
        if (to != parent && to != sibling) {
            vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, to));
            family.plan(child, data);
            return;
        }

        Plan memory p = family.plan(child, data);
        assertEq(p.market, _tokenMarket(token), "market is the token");
        assertEq(p.tokens.length, 1, "one token");
        assertEq(p.tokens[0], token, "declared token");
        assertFalse(p.isSwap, "not a swap");
        assertEq(p.calls.length, 1, "one call");
        if (token == ETH) {
            assertEq(p.calls[0].target, to, "ETH goes to the family vault");
            assertEq(p.calls[0].value, amount, "ETH amount");
            assertEq(p.calls[0].callData.length, 0, "plain ETH transfer");
        } else {
            assertEq(p.calls[0].target, token, "token call");
            assertEq(p.calls[0].value, 0, "no ETH");
            assertEq(p.calls[0].callData, abi.encodeCall(IERC20Transfer.transfer, (to, amount)), "transfer to family");
        }
    }

    /// @dev The child's agent cannot pay address(0) through the family adapter, linked or not.
    function _assertZeroIsNotFamily() internal {
        assertFalse(gate.isFamily(child, address(0)), "child and zero");
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, address(0)));
        _runExpectingRevert(address(family), abi.encode(ETH, address(0), uint256(0.1 ether)));
        vm.expectRevert(abi.encodeWithSelector(FamilyTransferAdapter.NotFamily.selector, address(0)));
        _runExpectingRevert(address(family), abi.encode(USDG, address(0), uint256(1e6)));
    }

    function _ethTo(address to, uint256 amount) internal pure returns (Execution[] memory calls) {
        calls = new Execution[](1);
        calls[0] = Execution(to, amount, "");
    }

    function _tokenMarket(address token) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(token)));
    }

    function _ethPool() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: ETH, currency1: USDG, fee: 500, tickSpacing: 10, hooks: address(0)});
    }

    function _createVault(address rootSigner, uint256 salt) internal returns (address) {
        return
            factory.createVault(
                abi.encode(MortiseRootValidator.KeyType.Ecdsa, rootSigner, bytes32(0), bytes32(0)), salt
            );
    }

    function _gateCall(bytes memory data) internal view returns (Execution memory) {
        return Execution(address(gate), 0, data);
    }

    function _one(Execution memory e) internal pure returns (Execution[] memory list) {
        list = new Execution[](1);
        list[0] = e;
    }

    function _run(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        bytes[][] memory results = gate.execute(child, actions);
        assertEq(results.length, 1, "one action ran");
    }

    function _runExpectingRevert(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        gate.execute(child, actions);
    }

    function _rootBatch(address account, uint256 pk, Execution[] memory executions) internal {
        PackedUserOperation memory op = PackedUserOperation({
            sender: account,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(account, address(validator)),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(executions))
            ),
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        op.signature = abi.encodePacked(r, s, v);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }
}
