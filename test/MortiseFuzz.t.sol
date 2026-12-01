// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IMorphoBase, MarketParams} from "morpho-blue/interfaces/IMorpho.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action, CallRule, Plan, ANY_TOKEN, ANY_FAMILY_VAULT} from "../src/interfaces/IMortise.sol";
import {IPermit2Approve} from "../src/interfaces/IApprovals.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {Roots} from "./Roots.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MorphoBlueAdapter} from "../src/adapters/MorphoBlueAdapter.sol";
import {
    UniswapV4Adapter,
    PoolKey,
    ExactInputSingleParams,
    IUniversalRouter
} from "../src/adapters/UniswapV4Adapter.sol";
import {HostileAdapter} from "./MortiseRedTeam.t.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice Fuzzed I1 and I2 on a Robinhood Chain fork: the Gate's call checks against any call shape, and
/// the adapters' plans for any input.
contract MortiseFuzzForkTest is Test {
    uint256 internal constant FORK_BLOCK = 125574635;
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    // The first five targets are banned outright; the rest are ordinary contracts and an EOA.
    uint256 internal constant BANNED = 5;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    MorphoBlueAdapter internal morpho;
    UniswapV4Adapter internal uniswap;
    HostileAdapter internal hostile;
    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;
    address[] internal targets;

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
        morpho = new MorphoBlueAdapter();
        uniswap = new UniswapV4Adapter(address(gate));
        hostile = new HostileAdapter();
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");
        vault = factory.createVault(Roots.ecdsa(root), 1);
        vm.deal(vault, 2 ether);

        Execution[] memory settings = new Execution[](3);
        settings[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        settings[1] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(hostile), true)));
        settings[2] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(hostile), bytes32(0), true)));
        _rootBatch(settings);
        assertTrue(gate.isMarket(vault, address(hostile), bytes32(0)), "settings landed");

        address[11] memory list = [
            vault,
            address(gate),
            SAFE7579,
            address(ENTRY_POINT),
            address(validator),
            USDG,
            AAPL,
            PERMIT2,
            UNIVERSAL_ROUTER,
            MORPHO,
            agent
        ];
        for (uint256 i; i < list.length; ++i) {
            targets.push(list[i]);
        }
    }

    // I1: whatever rule an adapter declares, a banned target, undeclared ETH or a call outside the rules
    // is refused, with the Gate's own error.

    function testFuzz_GateRefusesOutsideRulesAndBans(
        uint256 targetSeed,
        uint256 ruleSeed,
        bytes4 selector,
        bytes4 otherSelector,
        bool sameSelector,
        uint256 value,
        bool declareEth
    ) public {
        uint256 index = targetSeed % targets.length;
        address target = targets[index];
        uint256 ruleIndex = ruleSeed % (targets.length + 2);
        address ruleTarget = ruleIndex < targets.length
            ? targets[ruleIndex]
            : (ruleIndex == targets.length ? ANY_TOKEN : ANY_FAMILY_VAULT);
        bytes4 ruleSelector = sameSelector ? selector : otherSelector;
        value = bound(value, 0, 1 ether);

        address[] memory tokens = new address[](declareEth ? 2 : 1);
        tokens[0] = USDG;
        if (declareEth) tokens[1] = ETH;
        // A selector of zero stands for empty call data, as in the Gate.
        bytes memory callData = selector == bytes4(0) ? bytes("") : abi.encodePacked(selector, bytes32(0));

        // No family links exist here, so ANY_FAMILY_VAULT never matches.
        bool matches = ruleSelector == selector && (ruleTarget == target || (ruleTarget == ANY_TOKEN && target == USDG));
        bytes memory expected;
        if (index < BANNED) {
            expected = abi.encodeWithSelector(MortiseGate.ForbiddenTarget.selector, target);
        } else if (value != 0 && !declareEth) {
            expected = abi.encodeWithSelector(MortiseGate.UndeclaredEth.selector);
        } else if (!matches) {
            expected = abi.encodeWithSelector(MortiseGate.CallNotAllowed.selector, target, selector);
        }
        // Calls that pass every check run against real contracts; they are covered by the fork tests.
        vm.assume(expected.length != 0);

        CallRule[] memory rules = new CallRule[](1);
        rules[0] = CallRule(ruleTarget, ruleSelector);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(target, value, callData);
        hostile.load(rules, calls, tokens);

        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(hostile), "");
        uint256 ethBefore = vault.balance;
        vm.prank(agent);
        vm.expectRevert(expected);
        gate.execute(vault, actions);
        assertEq(vault.balance, ethBefore, "nothing left the vault");
    }

    // I2: the Morpho adapter always keeps the vault as position owner and receiver, and approves Morpho
    // for exactly the supplied amount.

    function testFuzz_MorphoPlanKeepsTheVault(
        address anyVault,
        MarketParams memory params,
        uint256 assets,
        uint256 shares,
        bool supply
    ) public view {
        MorphoBlueAdapter.Op op = supply ? MorphoBlueAdapter.Op.Supply : MorphoBlueAdapter.Op.Withdraw;
        bytes memory data = abi.encode(op, params, assets, shares);
        if (supply && (assets == 0 || shares != 0)) {
            try morpho.plan(anyVault, data) {
                revert("plan accepted a bad supply");
            } catch (bytes memory reason) {
                assertEq(reason, abi.encodeWithSelector(MorphoBlueAdapter.InvalidAmount.selector), "InvalidAmount");
            }
            return;
        }

        Plan memory p = morpho.plan(anyVault, data);
        assertEq(p.market, keccak256(abi.encode(params)), "market id");
        assertEq(p.tokens.length, 1, "one token");
        assertEq(p.tokens[0], params.loanToken, "loan token");
        assertFalse(p.isSwap, "not a swap");
        if (supply) {
            assertEq(p.calls.length, 2, "approve and supply");
            _assertCall(p.calls[0], params.loanToken, 0, abi.encodeCall(IERC20.approve, (MORPHO, assets)));
            _assertCall(
                p.calls[1], MORPHO, 0, abi.encodeCall(IMorphoBase.supply, (params, assets, 0, anyVault, bytes("")))
            );
        } else {
            assertEq(p.calls.length, 1, "withdraw");
            _assertCall(
                p.calls[0],
                MORPHO,
                0,
                abi.encodeCall(IMorphoBase.withdraw, (params, assets, shares, anyVault, anyVault))
            );
        }
    }

    // I2: the Uniswap adapter only ever builds SWAP_EXACT_IN_SINGLE, SETTLE_ALL and TAKE_ALL, which pays
    // the caller (the vault), approves exactly amountIn, and never asks for less than the vault's floor.

    function testFuzz_UniswapPlanPaysTheVault(
        PoolKey memory key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 amountOutMinimum,
        uint256 rate
    ) public {
        rate = bound(rate, 0, 1e54);
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;
        vm.prank(vault);
        gate.setMinRate(tokenIn, tokenOut, rate);
        bytes memory data = abi.encode(key, zeroForOne, amountIn, amountOutMinimum);

        if (amountIn == 0) {
            vm.expectRevert(UniswapV4Adapter.ZeroAmount.selector);
            uniswap.plan(vault, data);
            return;
        }
        // The floor is amountIn * rate / 1e36 rounded up; a product past 256 bits is refused.
        if (rate != 0 && uint256(amountIn) > type(uint256).max / rate) {
            vm.expectRevert(FixedPointMathLib.MulDivFailed.selector);
            uniswap.plan(vault, data);
            return;
        }
        uint256 floor = _floorOf(amountIn, rate);
        if (floor > type(uint128).max) {
            vm.expectRevert(SafeCastLib.Overflow.selector);
            uniswap.plan(vault, data);
            return;
        }
        uint128 minOut = floor > amountOutMinimum ? SafeCastLib.toUint128(floor) : amountOutMinimum;

        Plan memory p = uniswap.plan(vault, data);
        assertEq(p.market, keccak256(abi.encode(key)), "pool id");
        assertTrue(p.isSwap, "swap");
        assertEq(p.swapIn, tokenIn, "swap in");
        assertEq(p.swapOut, tokenOut, "swap out");
        assertEq(p.tokens.length, 2, "two tokens");
        assertEq(p.tokens[0], tokenIn, "token in");
        assertEq(p.tokens[1], tokenOut, "token out");

        bytes memory swap = _expectedSwap(key, zeroForOne, amountIn, minOut, tokenIn, tokenOut);
        if (tokenIn == ETH) {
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
    }

    /// @dev amountIn * rate / 1e36, rounded up.
    function _floorOf(uint128 amountIn, uint256 rate) internal pure returns (uint256) {
        uint256 product = uint256(amountIn) * rate;
        return product / 1e36 + (product % 1e36 == 0 ? 0 : 1);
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
        bytes[] memory inputs = new bytes[](tokenIn == ETH ? 2 : 1);
        // SWAP_EXACT_IN_SINGLE (0x06), SETTLE_ALL (0x0c), TAKE_ALL (0x0f).
        inputs[0] = abi.encode(bytes(hex"060c0f"), params);
        // V4_SWAP (0x10).
        if (tokenIn != ETH) return abi.encodeCall(IUniversalRouter.execute, (bytes(hex"10"), inputs, block.timestamp));
        // ETH in: then SWEEP (0x04) of the router's ETH to the vault.
        inputs[1] = abi.encode(address(0), vault, uint256(0));
        return abi.encodeCall(IUniversalRouter.execute, (bytes(hex"1004"), inputs, block.timestamp));
    }

    function _assertCall(Execution memory c, address target, uint256 value, bytes memory callData) internal pure {
        assertEq(c.target, target, "target");
        assertEq(c.value, value, "value");
        assertEq(c.callData, callData, "call data");
    }

    function _rootBatch(Execution[] memory executions) internal {
        PackedUserOperation memory op = PackedUserOperation({
            sender: vault,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(vault, address(validator)),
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
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        op.signature = abi.encodePacked(r, s, v);
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }
}
