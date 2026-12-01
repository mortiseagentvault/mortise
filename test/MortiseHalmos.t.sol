// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IMorphoBase, MarketParams} from "morpho-blue/interfaces/IMorpho.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action, Plan} from "../src/interfaces/IMortise.sol";
import {IPermit2Approve} from "../src/interfaces/IApprovals.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {Roots} from "./Roots.sol";
import {MorphoBlueAdapter} from "../src/adapters/MorphoBlueAdapter.sol";
import {
    UniswapV4Adapter,
    PoolKey,
    ExactInputSingleParams,
    IUniversalRouter
} from "../src/adapters/UniswapV4Adapter.sol";
import {FamilyTransferAdapter, IERC20Transfer} from "../src/adapters/FamilyTransferAdapter.sol";

/// @notice Symbolic proofs with Halmos: every check_ function holds for all values of its arguments.
/// These contracts need no chain state, so no fork is involved; the fork tests cover the paths that call
/// Safe, Safe7579, Uniswap and Morpho. Loops are unrolled four times unless a check says otherwise.
/// @custom:halmos --loop 4
contract MortiseHalmosTest is Test {
    // MortiseGate storage slots, checked against real calls in setUp before any check writes to them.
    uint256 internal constant SLOT_INSTALLED = 0;
    uint256 internal constant SLOT_EPOCH = 1;
    uint256 internal constant SLOT_PARENT = 2;
    uint256 internal constant SLOT_PROPOSED = 3;
    uint256 internal constant SLOT_CHILD_COUNT = 4;
    uint256 internal constant SLOT_PARENT_EPOCH = 5;
    uint256 internal constant SLOT_MODULE_STATE = 8;
    address internal constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    // MortiseTimelock.MIN_DELAY, as a constant so no getter call consumes a prank.
    uint32 internal constant MIN_DELAY = 1 days;
    // MortiseRootValidator: _roots is its first variable.
    uint256 internal constant SLOT_ROOTS = 0;

    // The closed set of vaults the family proof runs over.
    address internal constant V1 = address(0x1001);
    address internal constant V2 = address(0x1002);
    address internal constant V3 = address(0x1003);

    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;

    /// @dev Arguments for any one Gate setting call.
    struct Setting {
        address x;
        address y;
        bytes32 market;
        bool flag;
        uint128 limit;
        uint64 period;
        uint256 rate;
        uint64 until;
    }

    /// @dev A family link as stored: the parent, the parent's epoch when it accepted, and the parent now.
    struct Link {
        address parent;
        uint256 linkedAt;
        bool parentInstalled;
        uint256 parentEpoch;
    }

    /// @dev Everything one vault's settings read back for one probe.
    struct Snapshot {
        uint64 agentUntil;
        bool isModule;
        bytes32 moduleState;
        bool canUse;
        bool isMarket;
        MortiseGate.Cap cap;
        uint256 minRate;
        bool openMarkets;
        bool openFloor;
        bool installed;
        uint256 epoch;
        bool paused;
        address pauser;
    }

    MortiseGate internal gate;
    MortiseRootValidator internal validator;
    MorphoBlueAdapter internal morpho;
    UniswapV4Adapter internal uniswap;
    FamilyTransferAdapter internal family;
    MortiseTimelock internal timelock;

    function setUp() public {
        MortiseGate probe = new MortiseGate();
        vm.startPrank(V1);
        probe.onInstall("");
        probe.proposeParent(V2);
        vm.stopPrank();
        vm.prank(V2);
        probe.onInstall("");
        vm.prank(V2);
        probe.acceptChild(V1);
        assertEq(_read(probe, V1, SLOT_INSTALLED), 1, "installed slot");
        assertEq(_read(probe, V1, SLOT_EPOCH), 1, "epoch slot");
        assertEq(_read(probe, V1, SLOT_PARENT), uint160(V2), "parent slot");
        assertEq(_read(probe, V2, SLOT_CHILD_COUNT), 1, "child count slot");
        assertEq(_read(probe, V1, SLOT_PARENT_EPOCH), 1, "parent epoch slot");
        vm.prank(V3);
        probe.onInstall("");
        vm.prank(V3);
        probe.proposeParent(V1);
        assertEq(_read(probe, V3, SLOT_PROPOSED), uint160(V1), "proposed slot");
        vm.prank(V3);
        probe.setModule(V2, true, "state");
        bytes32 key = keccak256(abi.encode(V3, probe.epoch(V3)));
        bytes32 slot = keccak256(abi.encode(V2, keccak256(abi.encode(key, SLOT_MODULE_STATE))));
        // A short byte string is stored as its bytes followed by twice its length.
        assertEq(
            vm.load(address(probe), slot),
            bytes32(abi.encodePacked(bytes5("state"), bytes26(0), uint8(10))),
            "state slot"
        );

        gate = new MortiseGate();
        validator = new MortiseRootValidator();
        vm.prank(V1);
        validator.onInstall(Roots.ecdsa(address(0xA11CE)));
        assertEq(_rootHash(V1), _ecdsaRootHash(address(0xA11CE)), "root slots");
        vm.prank(V1);
        validator.onUninstall("");
        assertEq(_rootHash(V1), _rootHash(address(0)), "root slots cleared");
        morpho = new MorphoBlueAdapter();
        uniswap = new UniswapV4Adapter(address(gate));
        family = new FamilyTransferAdapter(address(gate));
        timelock = new MortiseTimelock(
            address(gate),
            address(validator),
            address(new MortiseSubVaults(address(gate))),
            address(new MortiseSigner(address(validator)))
        );
        assertEq(timelock.MIN_DELAY(), MIN_DELAY, "min delay");
    }

    // I6: a vault's settings change only through that vault's own calls.

    function check_SettingsChangeOnlyTheCallersVault(
        address a,
        address b,
        uint8 which,
        Setting memory setting,
        address p1,
        address p2,
        bytes32 probeMarket
    ) public {
        vm.assume(a != b);
        vm.prank(a);
        gate.onInstall("");
        vm.prank(b);
        gate.onInstall("");
        Snapshot memory before = _settingsOf(b, p1, p2, probeMarket);

        _trySetting(a, which, setting);
        _assertSame(_settingsOf(b, p1, p2, probeMarket), before);
    }

    function check_SettingsNeedTheGateInstalled(address caller, uint8 which, Setting memory setting) public {
        assertFalse(_trySetting(caller, which, setting), "setting without the Gate");
        vm.prank(caller);
        try gate.proposeParent(setting.x) {
            assertTrue(false, "proposal without the Gate");
        } catch {}
        vm.prank(caller);
        try gate.acceptChild(setting.x) {
            assertTrue(false, "adoption without the Gate");
        } catch {}
    }

    function check_ReinstallStartsClean(
        address v,
        address x,
        address y,
        bytes32 market,
        uint128 limit,
        uint64 period,
        uint256 rate
    ) public {
        vm.assume(period != 0);
        vm.startPrank(v);
        gate.onInstall("");
        gate.setAgent(x, type(uint64).max);
        gate.setModule(x, true, "state");
        gate.setAdapterAccess(x, y, true);
        gate.setMarket(x, market, true);
        gate.setCap(x, y, limit, period);
        gate.setMinRate(x, y, rate);
        gate.setOpenMarkets(x, y, true);
        gate.setOpenFloor(x, true);
        gate.setPauser(x);
        gate.pause(v);
        gate.onUninstall("");
        gate.onInstall("");
        vm.stopPrank();

        assertFalse(gate.isPaused(v), "paused");
        assertEq(gate.pauser(v), address(0), "pauser");

        assertFalse(gate.isAgent(v, x), "agent");
        assertFalse(gate.isModule(v, x), "module");
        assertEq(_moduleStateSlot(v, x), bytes32(0), "module state");
        assertFalse(gate.canUse(v, x, y), "adapter access");
        assertFalse(gate.isMarket(v, x, market), "market");
        MortiseGate.Cap memory c = gate.cap(v, x, y);
        assertEq(uint256(c.limit) + c.used + c.period + c.windowStart, 0, "cap");
        assertEq(gate.minRate(v, x, y), 0, "floor");
        assertFalse(gate.hasOpenMarkets(v, x, y), "open markets");
        assertFalse(gate.hasOpenFloor(v, x), "open floor");
    }

    function check_OnlyAgentsAndModulesRunActions(address v, address agent, address caller, address module) public {
        vm.assume(caller != agent);
        vm.startPrank(v);
        gate.onInstall("");
        gate.setAgent(agent, type(uint64).max);
        vm.stopPrank();

        vm.prank(caller);
        try gate.execute(v, new Action[](0)) {
            assertTrue(false, "a non-agent ran actions");
        } catch {}
        try gate.trigger(v, module) {
            assertTrue(false, "a module that was never enabled ran");
        } catch {}
        vm.prank(agent);
        assertEq(gate.execute(v, new Action[](0)).length, 0, "the agent runs");
    }

    function check_AgentStopsAtItsTime(address v, address agent, uint64 until, uint64 at) public {
        vm.startPrank(v);
        gate.onInstall("");
        gate.setAgent(agent, until);
        vm.stopPrank();
        vm.warp(at);
        vm.prank(agent);
        try gate.execute(v, new Action[](0)) {
            assertLt(uint256(at), uint256(until), "ran after its time");
        } catch {
            assertGe(uint256(at), uint256(until), "refused before its time");
        }
    }

    // K10: a paused vault runs no agent or module; the pauser can only pause.

    function check_PauseStopsAgentsAndModules(address v, address agent, address module, address pauser_, bool byPauser)
        public
    {
        vm.assume(pauser_ != v);
        vm.startPrank(v);
        gate.onInstall("");
        gate.setAgent(agent, type(uint64).max);
        gate.setModule(module, true, "");
        gate.setPauser(pauser_);
        vm.stopPrank();

        vm.prank(byPauser ? pauser_ : v);
        gate.pause(v);
        vm.prank(agent);
        try gate.execute(v, new Action[](0)) {
            assertTrue(false, "an agent ran while paused");
        } catch {}
        try gate.trigger(v, module) {
            assertTrue(false, "a module ran while paused");
        } catch {}
        vm.prank(pauser_);
        try gate.unpause() {} catch {}
        assertTrue(gate.isPaused(v), "the pauser unpaused the vault");
    }

    function check_PauserOnlyPauses(
        address v,
        address pauser_,
        uint8 which,
        Setting memory setting,
        address p1,
        address p2,
        bytes32 probeMarket
    ) public {
        vm.assume(pauser_ != v);
        vm.startPrank(v);
        gate.onInstall("");
        gate.setPauser(pauser_);
        vm.stopPrank();
        Snapshot memory before = _settingsOf(v, p1, p2, probeMarket);

        _trySetting(pauser_, which, setting);
        Snapshot memory afterward = _settingsOf(v, p1, p2, probeMarket);
        // Pausing is the one change the pauser may make.
        afterward.paused = before.paused;
        _assertSame(afterward, before);
    }

    // Families: for any state of three vaults where every link is one level deep, child counts are exact and
    // no vault is its own parent, every family call keeps it that way. With the empty start state this covers
    // every state the three vaults can reach.

    function check_FamilyStaysOneLevelDeep(
        address[3] memory parents,
        address[3] memory proposals,
        bool[3] memory installedFlags,
        uint256[3] memory counts,
        uint8 op,
        address actor,
        address target
    ) public {
        address[3] memory vaults = [V1, V2, V3];
        for (uint256 i; i < 3; ++i) {
            vm.assume(_inSetOrZero(parents[i]) && _inSetOrZero(proposals[i]));
            _write(vaults[i], SLOT_PARENT, uint160(parents[i]));
            _write(vaults[i], SLOT_PROPOSED, uint160(proposals[i]));
            _write(vaults[i], SLOT_INSTALLED, installedFlags[i] ? 1 : 0);
            _write(vaults[i], SLOT_CHILD_COUNT, counts[i]);
        }
        vm.assume(_familyInvariant());
        vm.assume(_inSet(actor) && _inSetOrZero(target));

        vm.prank(actor);
        if (op % 4 == 0) {
            try gate.proposeParent(target) {} catch {}
        } else if (op % 4 == 1) {
            try gate.acceptChild(target) {} catch {}
        } else if (op % 4 == 2) {
            try gate.unlink(target) {} catch {}
        } else {
            gate.onUninstall("");
        }
        assertTrue(_familyInvariant(), "family invariant broken");
    }

    function check_FamilyIsSymmetric(address a, address b, Link memory linkA, Link memory linkB) public {
        _writeLink(a, linkA);
        _writeLink(b, linkB);
        assertEq(gate.isFamily(a, b), gate.isFamily(b, a), "family is not symmetric");
    }

    /// @dev address(0) is never a family vault, whatever the link state.
    function check_ZeroIsNeverFamily(address a, Link memory link) public {
        vm.assume(a != address(0));
        _writeLink(a, link);
        assertFalse(gate.isFamily(a, address(0)), "zero is family");
        assertFalse(gate.isFamily(address(0), a), "zero is family");
        assertFalse(gate.isFamily(address(0), address(0)), "zero is family with itself");
    }

    /// @dev Once the parent removes the Gate, alone or followed by a new install, no link through it counts.
    function check_FamilyLapsesWhenTheParentLeaves(address parent, address child, address sibling, bool reinstall)
        public
    {
        vm.assume(parent != address(0) && child != address(0) && sibling != address(0));
        vm.assume(parent != child && parent != sibling && child != sibling);
        vm.prank(parent);
        gate.onInstall("");
        address[2] memory children = [child, sibling];
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(children[i]);
            gate.onInstall("");
            gate.proposeParent(parent);
            vm.stopPrank();
            vm.prank(parent);
            gate.acceptChild(children[i]);
        }
        assertTrue(gate.isFamily(child, parent) && gate.isFamily(child, sibling), "linked");

        vm.startPrank(parent);
        gate.onUninstall("");
        if (reinstall) gate.onInstall("");
        vm.stopPrank();
        assertFalse(gate.isFamily(child, parent), "child still with the parent");
        assertFalse(gate.isFamily(sibling, parent), "sibling still with the parent");
        assertFalse(gate.isFamily(child, sibling), "siblings still linked");
    }

    // I2: adapters keep the vault as owner and receiver, for every input.

    function check_MorphoPlanKeepsTheVault(
        address vault,
        MarketParams memory params,
        uint256 assets,
        uint256 shares,
        bool supply
    ) public view {
        MorphoBlueAdapter.Op op = supply ? MorphoBlueAdapter.Op.Supply : MorphoBlueAdapter.Op.Withdraw;
        try morpho.plan(vault, abi.encode(op, params, assets, shares)) returns (Plan memory p) {
            assertEq(p.market, keccak256(abi.encode(params)), "market id");
            assertEq(p.tokens.length, 1, "one token");
            assertEq(p.tokens[0], params.loanToken, "loan token");
            assertFalse(p.isSwap, "not a swap");
            if (supply) {
                assertTrue(assets != 0 && shares == 0, "bad supply accepted");
                assertEq(p.calls.length, 2, "approve and supply");
                _assertCall(p.calls[0], params.loanToken, 0, abi.encodeCall(IERC20.approve, (MORPHO, assets)));
                _assertCall(
                    p.calls[1], MORPHO, 0, abi.encodeCall(IMorphoBase.supply, (params, assets, 0, vault, bytes("")))
                );
            } else {
                assertEq(p.calls.length, 1, "withdraw");
                _assertCall(
                    p.calls[0], MORPHO, 0, abi.encodeCall(IMorphoBase.withdraw, (params, assets, shares, vault, vault))
                );
            }
        } catch {
            assertTrue(supply && (assets == 0 || shares != 0), "good input refused");
        }
    }

    function check_UniswapPlanPaysTheVault(
        address vault,
        PoolKey memory key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 amountOutMinimum
    ) public view {
        // No floor set for this vault: the agent's minimum is used as given.
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;
        try uniswap.plan(vault, abi.encode(key, zeroForOne, amountIn, amountOutMinimum)) returns (Plan memory p) {
            assertTrue(amountIn != 0, "zero input accepted");
            assertEq(p.market, keccak256(abi.encode(key)), "pool id");
            assertTrue(p.isSwap, "swap");
            assertEq(p.swapIn, tokenIn, "swap in");
            assertEq(p.swapOut, tokenOut, "swap out");
            assertEq(p.tokens.length, 2, "two tokens");
            assertEq(p.tokens[0], tokenIn, "token in");
            assertEq(p.tokens[1], tokenOut, "token out");
            bytes memory swap = _expectedSwap(vault, key, zeroForOne, amountIn, amountOutMinimum);
            if (tokenIn == address(0)) {
                assertEq(p.calls.length, 1, "one call for ETH in");
                _assertCall(p.calls[0], UNIVERSAL_ROUTER, amountIn, swap);
            } else {
                assertEq(p.calls.length, 3, "approve, Permit2 approve, swap");
                _assertCall(p.calls[0], tokenIn, 0, abi.encodeCall(IERC20.approve, (PERMIT2, amountIn)));
                _assertCall(
                    p.calls[1],
                    PERMIT2,
                    0,
                    abi.encodeCall(IPermit2Approve.approve, (tokenIn, UNIVERSAL_ROUTER, amountIn, uint48(0)))
                );
                _assertCall(p.calls[2], UNIVERSAL_ROUTER, 0, swap);
            }
        } catch {
            assertEq(amountIn, 0, "good input refused");
        }
    }

    function check_FamilyPlanPaysOnlyFamily(
        address vault,
        address token,
        address to,
        uint256 amount,
        Link memory linkOfVault,
        Link memory linkOfTo
    ) public {
        _writeLink(vault, linkOfVault);
        _writeLink(to, linkOfTo);
        bool allowed = amount != 0 && to != vault && gate.isFamily(vault, to);
        try family.plan(vault, abi.encode(token, to, amount)) returns (Plan memory p) {
            assertTrue(allowed, "paid outside the family");
            assertTrue(to != address(0), "paid to address(0)");
            assertEq(p.market, bytes32(uint256(uint160(token))), "market is the token");
            assertEq(p.tokens.length, 1, "one token");
            assertEq(p.tokens[0], token, "declared token");
            assertEq(p.calls.length, 1, "one call");
            if (token == address(0)) {
                _assertCall(p.calls[0], to, amount, "");
            } else {
                _assertCall(p.calls[0], token, 0, abi.encodeCall(IERC20Transfer.transfer, (to, amount)));
            }
        } catch {
            assertFalse(allowed, "family transfer refused");
        }
    }

    // I4 and root keys.

    function check_ValidatorNeverSignsMessages(address sender, bytes32 hash, bytes calldata signature) public view {
        assertEq(validator.isValidSignatureWithSender(sender, hash, signature), bytes4(0xffffffff), "signed");
    }

    /// @custom:halmos --loop 11
    function check_RootChangesOnlyTheCallersRoot(
        address a,
        address b,
        address signerOfB,
        uint8 op,
        bool ecdsa,
        address signer,
        bytes32 x,
        bytes32 y
    ) public {
        vm.assume(a != b && signerOfB != address(0));
        vm.prank(b);
        validator.onInstall(Roots.ecdsa(signerOfB));
        bytes32 before = _rootHash(b);

        MortiseRootValidator.KeyType keyType =
            ecdsa ? MortiseRootValidator.KeyType.Ecdsa : MortiseRootValidator.KeyType.None;
        bytes memory data = Roots.single(keyType, signer, x, y);
        vm.prank(a);
        uint8 w = op % 5;
        if (w == 0) {
            try validator.onInstall(data) {} catch {}
        } else if (w == 1) {
            try validator.setRootKey(data) {} catch {}
        } else if (w == 2) {
            validator.onUninstall("");
        } else if (w == 3) {
            validator.cancelRecovery();
        } else {
            try validator.executeRecovery(b, data) {} catch {}
        }
        assertEq(_rootHash(b), before, "root of another vault changed");
    }

    // Recovery: guardians can replace the root only with threshold approvals of the same root, after the delay,
    // unless the root cancelled or changed since.

    function check_RecoveryNeedsGuardiansAndTheDelay(
        address v,
        address g1,
        address g2,
        address g3,
        address first,
        address second,
        address newSigner,
        uint32 wait
    ) public {
        vm.assume(v != address(0) && newSigner != address(0));
        _installWithGuardians(v, g1, g2, g3);
        bytes memory newRoot = Roots.ecdsa(newSigner);
        uint256 start = block.timestamp;

        vm.prank(first);
        try validator.approveRecovery(v, newRoot) {} catch {}
        vm.prank(second);
        try validator.approveRecovery(v, newRoot) {} catch {}
        vm.warp(start + wait);
        try validator.executeRecovery(v, newRoot) {
            bool firstIsGuardian = first == g1 || first == g2 || first == g3;
            bool secondIsGuardian = second == g1 || second == g2 || second == g3;
            assertTrue(firstIsGuardian && secondIsGuardian && first != second, "two guardians approved");
            assertGe(uint256(wait), validator.MIN_RECOVERY_DELAY(), "the delay passed");
            assertEq(_rootHash(v), _ecdsaRootHash(newSigner), "new root");
        } catch {}
    }

    function check_CancelVoidsRecovery(address v, address g1, address g2, address g3, uint8 how, uint32 later) public {
        vm.assume(v != address(0));
        _installWithGuardians(v, g1, g2, g3);
        bytes memory newRoot = Roots.ecdsa(address(0xBEEF));
        vm.prank(g1);
        validator.approveRecovery(v, newRoot);
        vm.prank(g2);
        validator.approveRecovery(v, newRoot);

        vm.prank(v);
        uint8 w = how % 3;
        if (w == 0) {
            validator.cancelRecovery();
        } else if (w == 1) {
            validator.setRootKey(Roots.ecdsa(address(0xCAFE)));
        } else {
            address[] memory none = new address[](0);
            validator.setGuardians(none, 0, 0);
        }
        vm.warp(block.timestamp + validator.MIN_RECOVERY_DELAY() + later);
        try validator.executeRecovery(v, newRoot) {
            assertTrue(false, "a cancelled recovery ran");
        } catch {}
    }

    // K11: the timelock. Root userOps that are not execute or uninstallModule are never immediate, so these
    // checks cover the schedule itself; the fork tests cover what counts as immediate.

    function check_ScheduledOpRunsOnceInItsWindow(address v, bytes4 sel, bytes28 rest, uint32 delay, uint32 wait)
        public
    {
        vm.assume(sel != IERC7579Account.execute.selector && sel != IERC7579Account.uninstallModule.selector);
        vm.assume(delay >= timelock.MIN_DELAY() && delay <= timelock.MAX_DELAY());
        bytes memory callData = abi.encodePacked(sel, rest);
        bytes memory msgData = abi.encodePacked(callData, ENTRY_POINT);
        _installTimelock(v, delay);
        vm.startPrank(v);
        timelock.schedule(callData);
        uint256 start = block.timestamp;
        vm.warp(start + wait);
        try timelock.preCheck(ENTRY_POINT, 0, msgData) {
            assertGe(uint256(wait), uint256(delay), "ran before the delay");
            assertLt(uint256(wait), uint256(delay) + timelock.GRACE(), "ran after it expired");
            try timelock.preCheck(ENTRY_POINT, 0, msgData) {
                assertTrue(false, "ran twice");
            } catch {}
        } catch {}
        vm.stopPrank();
    }

    function check_UnscheduledOpNeverRuns(address v, bytes4 sel, bytes28 rest, uint32 wait) public {
        vm.assume(sel != IERC7579Account.execute.selector && sel != IERC7579Account.uninstallModule.selector);
        _installTimelock(v, MIN_DELAY);
        vm.startPrank(v);
        vm.warp(block.timestamp + wait);
        try timelock.preCheck(ENTRY_POINT, 0, abi.encodePacked(sel, rest, ENTRY_POINT)) {
            assertTrue(false, "an unscheduled op ran");
        } catch {}
        vm.stopPrank();
    }

    function check_HookIgnoresOtherSenders(address v, address sender, bytes calldata data) public {
        vm.assume(sender != ENTRY_POINT);
        _installTimelock(v, MIN_DELAY);
        vm.prank(v);
        assertEq(timelock.preCheck(sender, 0, data).length, 0, "passes through");
    }

    function check_TimelockChangesOnlyTheCallersVault(
        address a,
        address b,
        uint8 which,
        bytes32 op,
        address destination,
        uint32 delay
    ) public {
        vm.assume(a != b);
        _installTimelock(a, MIN_DELAY);
        _installTimelock(b, MIN_DELAY);
        vm.prank(b);
        timelock.schedule(abi.encodePacked(op));
        bytes32 bOp = keccak256(abi.encodePacked(op));
        uint256 readyBefore = timelock.readyAtOf(b, bOp);
        bool destBefore = timelock.isDestination(b, destination);

        vm.startPrank(a);
        uint8 w = which % 7;
        if (w == 6) {
            timelock.cancelAll();
        } else if (w == 0) {
            try timelock.schedule(abi.encodePacked(op)) {} catch {}
        } else if (w == 1) {
            try timelock.cancel(bOp) {} catch {}
        } else if (w == 2) {
            try timelock.setDelay(delay) {} catch {}
        } else if (w == 3) {
            try timelock.setDestination(destination, true) {} catch {}
        } else if (w == 4) {
            timelock.onUninstall("");
        } else {
            try timelock.preCheck(ENTRY_POINT, 0, abi.encodePacked(op, ENTRY_POINT)) {} catch {}
        }
        vm.stopPrank();

        assertEq(timelock.readyAtOf(b, bOp), readyBefore, "schedule of another vault");
        assertEq(timelock.isDestination(b, destination), destBefore, "destination of another vault");
        assertEq(timelock.delayOf(b), MIN_DELAY, "delay of another vault");
        assertTrue(timelock.installed(b), "install state of another vault");
    }

    function check_ValidatorRefusesOtherAccountCalls(
        address account,
        bytes4 sel,
        bytes32 rest,
        bytes32 hash,
        bytes calldata signature,
        bool paymasterOnly,
        bool withPaymaster
    ) public {
        vm.startPrank(account);
        validator.onInstall(Roots.ecdsa(address(0xA11CE)));
        if (paymasterOnly) validator.setPaymasterOnly(true);
        vm.stopPrank();
        PackedUserOperation memory op;
        op.sender = account;
        op.callData = abi.encodePacked(sel, rest);
        op.signature = signature;
        if (withPaymaster) op.paymasterAndData = abi.encodePacked(address(0xBEEF), uint256(0));
        bool rootCall = sel == IERC7579Account.execute.selector || sel == IERC7579Account.installModule.selector
            || sel == IERC7579Account.uninstallModule.selector;
        vm.prank(account);
        uint256 result = validator.validateUserOp(op, hash);
        if (!rootCall || (paymasterOnly && !withPaymaster)) assertEq(result, 1, "validated a refused userOp");
    }

    function check_NoKeyNeverValidates(address account, bytes32 hash, bytes calldata signature) public {
        PackedUserOperation memory op;
        op.sender = account;
        // A call the validator accepts, so only the missing key can refuse it.
        op.callData = abi.encodePacked(IERC7579Account.execute.selector);
        op.signature = signature;
        vm.prank(account);
        assertEq(validator.validateUserOp(op, hash), 1, "validated without a key");
    }

    /// @dev A one-key root in paymaster-only mode, then the timelock with no destinations.
    function _installTimelock(address v, uint32 delay) internal {
        vm.startPrank(v);
        validator.onInstall(Roots.ecdsa(address(0xA11CE)));
        validator.setPaymasterOnly(true);
        timelock.onInstall(abi.encode(delay, new address[](0)));
        vm.stopPrank();
    }

    /// @dev Installs an ECDSA root at v with guardians g1, g2, g3, threshold 2 and the minimum delay.
    function _installWithGuardians(address v, address g1, address g2, address g3) internal {
        vm.assume(g1 != address(0) && g2 != address(0) && g3 != address(0));
        vm.assume(g1 != g2 && g1 != g3 && g2 != g3 && g1 != v && g2 != v && g3 != v);
        address[] memory guardians = new address[](3);
        guardians[0] = g1;
        guardians[1] = g2;
        guardians[2] = g3;
        vm.startPrank(v);
        validator.onInstall(Roots.ecdsa(address(0xA11CE)));
        validator.setGuardians(guardians, 2, validator.MIN_RECOVERY_DELAY());
        vm.stopPrank();
    }

    /// @dev The stored threshold, count and first member of the account's root, read raw: rootOf allocates
    /// memory by the stored count, which a symbolic account leaves symbolic.
    function _rootHash(address account) internal view returns (bytes32) {
        uint256 base = uint256(keccak256(abi.encode(account, SLOT_ROOTS)));
        bytes32[5] memory words;
        for (uint256 i; i < 5; ++i) {
            words[i] = vm.load(address(validator), bytes32(base + i));
        }
        return keccak256(abi.encode(words));
    }

    /// @dev _rootHash of a one-key ECDSA root: threshold 1, count 1, then (keyType, signer) packed, x, y.
    function _ecdsaRootHash(address signer) internal pure returns (bytes32) {
        bytes32[5] memory words;
        words[0] = bytes32(uint256(1));
        words[1] = bytes32(uint256(1));
        words[2] = bytes32((uint256(uint160(signer)) << 8) | uint256(MortiseRootValidator.KeyType.Ecdsa));
        return keccak256(abi.encode(words));
    }

    function _trySetting(address caller, uint8 which, Setting memory s) internal returns (bool ok) {
        vm.prank(caller);
        uint8 w = which % 11;
        if (w == 9) {
            try gate.setOpenMarkets(s.x, s.y, s.flag) {
                ok = true;
            } catch {}
        } else if (w == 10) {
            try gate.setOpenFloor(s.x, s.flag) {
                ok = true;
            } catch {}
        } else if (w == 0) {
            try gate.setAgent(s.x, s.until) {
                ok = true;
            } catch {}
        } else if (w == 1) {
            try gate.setModule(s.x, s.flag, "state") {
                ok = true;
            } catch {}
        } else if (w == 2) {
            try gate.setAdapterAccess(s.x, s.y, s.flag) {
                ok = true;
            } catch {}
        } else if (w == 3) {
            try gate.setMarket(s.x, s.market, s.flag) {
                ok = true;
            } catch {}
        } else if (w == 4) {
            try gate.setCap(s.x, s.y, s.limit, s.period) {
                ok = true;
            } catch {}
        } else if (w == 5) {
            try gate.setMinRate(s.x, s.y, s.rate) {
                ok = true;
            } catch {}
        } else if (w == 6) {
            try gate.setPauser(s.x) {
                ok = true;
            } catch {}
        } else if (w == 7) {
            try gate.pause(s.y) {
                ok = true;
            } catch {}
        } else {
            try gate.unpause() {
                ok = true;
            } catch {}
        }
    }

    function _settingsOf(address v, address p1, address p2, bytes32 market)
        internal
        view
        returns (Snapshot memory snap)
    {
        snap.agentUntil = gate.agentUntil(v, p1);
        snap.isModule = gate.isModule(v, p1);
        snap.moduleState = _moduleStateSlot(v, p1);
        snap.canUse = gate.canUse(v, p1, p2);
        snap.isMarket = gate.isMarket(v, p1, market);
        snap.cap = gate.cap(v, p1, p2);
        snap.minRate = gate.minRate(v, p1, p2);
        snap.openMarkets = gate.hasOpenMarkets(v, p1, p2);
        snap.openFloor = gate.hasOpenFloor(v, p1);
        snap.installed = gate.installed(v);
        snap.epoch = gate.epoch(v);
        snap.paused = gate.isPaused(v);
        snap.pauser = gate.pauser(v);
    }

    /// @dev Field by field: a hash of the whole snapshot gives the solver needless hash terms.
    function _assertSame(Snapshot memory x, Snapshot memory y) internal pure {
        assertEq(x.agentUntil, y.agentUntil, "agent");
        assertEq(x.isModule, y.isModule, "module");
        assertEq(x.moduleState, y.moduleState, "module state");
        assertEq(x.canUse, y.canUse, "adapter access");
        assertEq(x.isMarket, y.isMarket, "market");
        assertEq(x.cap.limit, y.cap.limit, "cap limit");
        assertEq(x.cap.used, y.cap.used, "cap used");
        assertEq(x.cap.period, y.cap.period, "cap period");
        assertEq(x.cap.windowStart, y.cap.windowStart, "cap window");
        assertEq(x.minRate, y.minRate, "floor");
        assertEq(x.openMarkets, y.openMarkets, "open markets");
        assertEq(x.openFloor, y.openFloor, "open floor");
        assertEq(x.installed, y.installed, "installed");
        assertEq(x.epoch, y.epoch, "epoch");
        assertEq(x.paused, y.paused, "paused");
        assertEq(x.pauser, y.pauser, "pauser");
    }

    /// @dev The storage slot that holds a module's state (short byte strings, as every check writes, sit
    /// entirely in it). Read raw, because copying a byte string of symbolic length has no loop bound.
    function _moduleStateSlot(address v, address module) internal view returns (bytes32) {
        bytes32 key = keccak256(abi.encode(v, gate.epoch(v)));
        bytes32 inner = keccak256(abi.encode(key, SLOT_MODULE_STATE));
        return vm.load(address(gate), keccak256(abi.encode(module, inner)));
    }

    /// @dev One level deep, exact child counts and no self-parent, over V1, V2 and V3. Branch-free, so the
    /// solver gets one formula instead of one path per case.
    function _familyInvariant() internal view returns (bool ok) {
        address[3] memory vaults = [V1, V2, V3];
        address[3] memory parentOf;
        for (uint256 i; i < 3; ++i) {
            parentOf[i] = gate.parentVault(vaults[i]);
        }
        ok = true;
        for (uint256 i; i < 3; ++i) {
            address v = vaults[i];
            address p = parentOf[i];
            uint256 grandparentIsZero = _isZero(gate.parentVault(p));
            uint256 count = _eq(parentOf[0], v) + _eq(parentOf[1], v) + _eq(parentOf[2], v);
            bool rowOk;
            uint256 storedCount = gate.childCount(v);
            assembly ("memory-safe") {
                rowOk := and(and(iszero(eq(p, v)), or(iszero(p), grandparentIsZero)), eq(storedCount, count))
            }
            assembly ("memory-safe") {
                ok := and(ok, rowOk)
            }
        }
    }

    function _eq(address a, address b) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            r := eq(a, b)
        }
    }

    function _isZero(address a) internal pure returns (uint256 r) {
        assembly ("memory-safe") {
            r := iszero(a)
        }
    }

    function _inSet(address a) internal pure returns (bool) {
        return _eq(a, V1) + _eq(a, V2) + _eq(a, V3) == 1;
    }

    function _inSetOrZero(address a) internal pure returns (bool) {
        return _isZero(a) + _eq(a, V1) + _eq(a, V2) + _eq(a, V3) == 1;
    }

    /// @dev Any link state for v: its parent, the epoch it was linked at, and the parent's install state.
    function _writeLink(address v, Link memory link) internal {
        _write(v, SLOT_PARENT, uint160(link.parent));
        _write(v, SLOT_PARENT_EPOCH, link.linkedAt);
        _write(link.parent, SLOT_INSTALLED, link.parentInstalled ? 1 : 0);
        _write(link.parent, SLOT_EPOCH, link.parentEpoch);
    }

    function _write(address v, uint256 slot, uint256 value) internal {
        vm.store(address(gate), keccak256(abi.encode(v, slot)), bytes32(value));
    }

    function _read(MortiseGate g, address v, uint256 slot) internal view returns (uint256) {
        return uint256(vm.load(address(g), keccak256(abi.encode(v, slot))));
    }

    function _expectedSwap(address vault, PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut)
        internal
        view
        returns (bytes memory)
    {
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInputSingleParams(key, zeroForOne, amountIn, minOut, 0, ""));
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(zeroForOne ? key.currency1 : key.currency0, uint256(minOut));
        bytes[] memory inputs = new bytes[](tokenIn == address(0) ? 2 : 1);
        // SWAP_EXACT_IN_SINGLE (0x06), SETTLE_ALL (0x0c), TAKE_ALL (0x0f).
        inputs[0] = abi.encode(bytes(hex"060c0f"), params);
        // V4_SWAP (0x10).
        if (tokenIn != address(0)) {
            return abi.encodeCall(IUniversalRouter.execute, (bytes(hex"10"), inputs, block.timestamp));
        }
        // ETH in: then SWEEP (0x04) of the router's ETH to the vault.
        inputs[1] = abi.encode(address(0), vault, uint256(0));
        return abi.encodeCall(IUniversalRouter.execute, (bytes(hex"1004"), inputs, block.timestamp));
    }

    function _assertCall(Execution memory c, address target, uint256 value, bytes memory callData) internal pure {
        assertEq(c.target, target, "target");
        assertEq(c.value, value, "value");
        assertEq(c.callData, callData, "call data");
    }
}
