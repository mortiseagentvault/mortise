// SPDX-License-Identifier: UNLICENSED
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
/// Safe, Safe7579, Uniswap and Morpho.
contract MortiseHalmosTest is Test {
    // MortiseGate storage slots, checked against real calls in setUp before any check writes to them.
    uint256 internal constant SLOT_INSTALLED = 0;
    uint256 internal constant SLOT_EPOCH = 1;
    uint256 internal constant SLOT_PARENT = 2;
    uint256 internal constant SLOT_PROPOSED = 3;
    uint256 internal constant SLOT_CHILD_COUNT = 4;
    uint256 internal constant SLOT_PARENT_EPOCH = 5;
    uint256 internal constant SLOT_MODULE_STATE = 8;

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
        bool isAgent;
        bool isModule;
        bytes32 moduleState;
        bool canUse;
        bool isMarket;
        MortiseGate.Cap cap;
        uint256 minRate;
        bool installed;
        uint256 epoch;
    }

    MortiseGate internal gate;
    MortiseRootValidator internal validator;
    MorphoBlueAdapter internal morpho;
    UniswapV4Adapter internal uniswap;
    FamilyTransferAdapter internal family;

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
        morpho = new MorphoBlueAdapter();
        uniswap = new UniswapV4Adapter(address(gate));
        family = new FamilyTransferAdapter(address(gate));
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
        gate.setAgent(x, true);
        gate.setModule(x, true, "state");
        gate.setAdapterAccess(x, y, true);
        gate.setMarket(x, market, true);
        gate.setCap(x, y, limit, period);
        gate.setMinRate(x, y, rate);
        gate.onUninstall("");
        gate.onInstall("");
        vm.stopPrank();

        assertFalse(gate.isAgent(v, x), "agent");
        assertFalse(gate.isModule(v, x), "module");
        assertEq(_moduleStateSlot(v, x), bytes32(0), "module state");
        assertFalse(gate.canUse(v, x, y), "adapter access");
        assertFalse(gate.isMarket(v, x, market), "market");
        MortiseGate.Cap memory c = gate.cap(v, x, y);
        assertEq(uint256(c.limit) + c.used + c.period + c.windowStart, 0, "cap");
        assertEq(gate.minRate(v, x, y), 0, "floor");
    }

    function check_OnlyAgentsAndModulesRunActions(address v, address agent, address caller, address module) public {
        vm.assume(caller != agent);
        vm.startPrank(v);
        gate.onInstall("");
        gate.setAgent(agent, true);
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
            bytes memory swap = _expectedSwap(key, zeroForOne, amountIn, amountOutMinimum, tokenIn, tokenOut);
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

    function check_RootKeyChangesOnlyTheCallersKey(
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
        validator.onInstall(abi.encode(MortiseRootValidator.KeyType.Ecdsa, signerOfB, bytes32(0), bytes32(0)));
        MortiseRootValidator.RootKey memory before = validator.rootKey(b);

        MortiseRootValidator.KeyType keyType =
            ecdsa ? MortiseRootValidator.KeyType.Ecdsa : MortiseRootValidator.KeyType.None;
        bytes memory data = abi.encode(keyType, signer, x, y);
        vm.prank(a);
        if (op % 3 == 0) {
            try validator.onInstall(data) {} catch {}
        } else if (op % 3 == 1) {
            try validator.setRootKey(data) {} catch {}
        } else {
            validator.onUninstall("");
        }
        MortiseRootValidator.RootKey memory afterward = validator.rootKey(b);
        assertEq(uint8(afterward.keyType), uint8(before.keyType), "key type");
        assertEq(afterward.signer, before.signer, "signer");
        assertEq(afterward.x, before.x, "x");
        assertEq(afterward.y, before.y, "y");
    }

    function check_NoKeyNeverValidates(address account, bytes32 hash, bytes calldata signature) public {
        PackedUserOperation memory op;
        op.sender = account;
        op.signature = signature;
        vm.prank(account);
        assertEq(validator.validateUserOp(op, hash), 1, "validated without a key");
    }

    function _trySetting(address caller, uint8 which, Setting memory s) internal returns (bool ok) {
        vm.prank(caller);
        uint8 w = which % 6;
        if (w == 0) {
            try gate.setAgent(s.x, s.flag) {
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
        } else {
            try gate.setMinRate(s.x, s.y, s.rate) {
                ok = true;
            } catch {}
        }
    }

    function _settingsOf(address v, address p1, address p2, bytes32 market)
        internal
        view
        returns (Snapshot memory snap)
    {
        snap.isAgent = gate.isAgent(v, p1);
        snap.isModule = gate.isModule(v, p1);
        snap.moduleState = _moduleStateSlot(v, p1);
        snap.canUse = gate.canUse(v, p1, p2);
        snap.isMarket = gate.isMarket(v, p1, market);
        snap.cap = gate.cap(v, p1, p2);
        snap.minRate = gate.minRate(v, p1, p2);
        snap.installed = gate.installed(v);
        snap.epoch = gate.epoch(v);
    }

    /// @dev Field by field: a hash of the whole snapshot gives the solver needless hash terms.
    function _assertSame(Snapshot memory x, Snapshot memory y) internal pure {
        assertEq(x.isAgent, y.isAgent, "agent");
        assertEq(x.isModule, y.isModule, "module");
        assertEq(x.moduleState, y.moduleState, "module state");
        assertEq(x.canUse, y.canUse, "adapter access");
        assertEq(x.isMarket, y.isMarket, "market");
        assertEq(x.cap.limit, y.cap.limit, "cap limit");
        assertEq(x.cap.used, y.cap.used, "cap used");
        assertEq(x.cap.period, y.cap.period, "cap period");
        assertEq(x.cap.windowStart, y.cap.windowStart, "cap window");
        assertEq(x.minRate, y.minRate, "floor");
        assertEq(x.installed, y.installed, "installed");
        assertEq(x.epoch, y.epoch, "epoch");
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

    function _expectedSwap(
        PoolKey memory key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 minOut,
        address tokenIn,
        address tokenOut
    ) internal view returns (bytes memory) {
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInputSingleParams(key, zeroForOne, amountIn, minOut, 0, ""));
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(tokenOut, uint256(minOut));
        bytes[] memory inputs = new bytes[](1);
        // SWAP_EXACT_IN_SINGLE (0x06), SETTLE_ALL (0x0c), TAKE_ALL (0x0f).
        inputs[0] = abi.encode(bytes(hex"060c0f"), params);
        // V4_SWAP (0x10).
        return abi.encodeCall(IUniversalRouter.execute, (bytes(hex"10"), inputs, block.timestamp));
    }

    function _assertCall(Execution memory c, address target, uint256 value, bytes memory callData) internal pure {
        assertEq(c.target, target, "target");
        assertEq(c.value, value, "value");
        assertEq(c.callData, callData, "call data");
    }
}
