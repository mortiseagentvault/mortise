// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {OneInchSwapDescription, IOneInchRouter} from "../src/adapters/OneInchAdapter.sol";
import {OneInchAdapterV2} from "../src/adapters/OneInchAdapterV2.sol";
import {AggregatorVault} from "./AggregatorVault.sol";

interface IEscrowReclaim {
    function reclaim(bytes32 nonce) external;
}

/// @notice An executor of the agent's own: keeps the ETH the router passes it and makes the x402 escrow refund an
/// expired payment to the vault, which the first 1inch adapter's unoswap path let count as swap output.
contract ReclaimingExecutor {
    address internal immutable ESCROW;
    bytes32 internal immutable NONCE;
    uint256 internal immutable CLAIMED;

    constructor(address escrow, bytes32 nonce, uint256 claimed) {
        ESCROW = escrow;
        NONCE = nonce;
        CLAIMED = claimed;
    }

    receive() external payable {}

    /// @dev Declares the floor as paid, so the router's own minReturn check passes and only its payout can fail.
    function execute(address) external payable returns (uint256) {
        IEscrowReclaim(ESCROW).reclaim(NONCE);
        return CLAIMED;
    }
}

/// @notice OneInchAdapterV2 plans against a real MortiseGate. No chain is needed: plan only reads the Gate's floors.
contract OneInchAdapterV2Test is Test {
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    uint256 internal constant ETH_USDG_RATE = 1000e24;

    MortiseGate internal gate;
    OneInchAdapterV2 internal oneInch;
    address internal vault;
    address internal executor;

    function setUp() public {
        gate = new MortiseGate();
        oneInch = new OneInchAdapterV2(address(gate));
        vault = makeAddr("vault");
        executor = makeAddr("executor");
        vm.startPrank(vault);
        gate.onInstall("");
        gate.setMinRate(address(0), USDG, ETH_USDG_RATE);
        gate.setMinRate(USDG, address(0), 1e54 / 5000e6);
        vm.stopPrank();
    }

    function _swap(address src, address dst, address receiver, uint256 amount, uint256 minRet, uint256 flags)
        internal
        view
        returns (bytes memory)
    {
        OneInchSwapDescription memory d = OneInchSwapDescription(src, dst, executor, receiver, amount, minRet, flags);
        return abi.encodeCall(IOneInchRouter.swap, (executor, d, ""));
    }

    function _data(address tokenOut, uint256 ethIn, bytes memory call) internal pure returns (bytes memory) {
        return abi.encode(tokenOut, ethIn, call);
    }

    function test_OnlySwapIsARule() public view {
        CallRule[] memory r = oneInch.rules();
        assertEq(r.length, 2, "swap and the approval");
        assertEq(r[0].target, oneInch.ROUTER());
        assertEq(r[0].selector, IOneInchRouter.swap.selector);
    }

    function test_PlansAnEthSwap() public view {
        bytes memory call = _swap(NATIVE, USDG, address(0), 0.5 ether, 500e6, 0);
        Plan memory p = oneInch.plan(vault, _data(USDG, 0.5 ether, call));
        assertEq(p.calls.length, 1, "one router call");
        assertEq(p.calls[0].target, oneInch.ROUTER());
        assertEq(p.calls[0].value, 0.5 ether);
        assertEq(p.calls[0].callData, call);
        assertEq(p.tokens[0], address(0));
        assertEq(p.tokens[1], USDG);
        assertTrue(p.isSwap);
        assertEq(p.market, keccak256(abi.encode(address(0), USDG)));
    }

    function test_PlansAnErc20SwapWithAnExactApproval() public view {
        bytes memory call = _swap(USDG, NATIVE, vault, 100e6, 0.02 ether, 0);
        Plan memory p = oneInch.plan(vault, _data(address(0), 0, call));
        assertEq(p.calls.length, 2, "approve and swap");
        assertEq(p.calls[0].target, USDG);
        assertEq(p.calls[0].callData, abi.encodeWithSelector(IERC20.approve.selector, oneInch.ROUTER(), 100e6));
        assertEq(p.calls[1].callData, call);
    }

    /// @dev Found in review (P1): the unoswap family trusts the pools in the calldata. None of it is accepted.
    function test_RevertWhen_Unoswap() public {
        bytes memory call = abi.encodeCall(IOneInchRouter.ethUnoswap, (500e6, uint256(uint160(executor))));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, IOneInchRouter.ethUnoswap.selector));
        oneInch.plan(vault, _data(USDG, 0.5 ether, call));
        call = abi.encodeCall(IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, 1, uint256(uint160(executor))));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, IOneInchRouter.unoswap.selector));
        oneInch.plan(vault, _data(address(0), 0, call));
        call = abi.encodeCall(
            IOneInchRouter.unoswapTo2, (uint256(uint160(vault)), uint256(uint160(USDG)), 100e6, 1, 0, 0)
        );
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, IOneInchRouter.unoswapTo2.selector));
        oneInch.plan(vault, _data(address(0), 0, call));
    }

    function test_RevertWhen_OutputNotToTheVault() public {
        address thief = makeAddr("thief");
        bytes memory call = _swap(NATIVE, USDG, thief, 0.5 ether, 500e6, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.WrongReceiver.selector, thief));
        oneInch.plan(vault, _data(USDG, 0.5 ether, call));
    }

    function test_RevertWhen_FlagsOrAmountsWrong() public {
        for (uint256 f; f < 3; ++f) {
            bytes memory call = _swap(NATIVE, USDG, vault, 0.5 ether, 500e6, 1 << f);
            vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.UnsupportedFlags.selector, 1 << f));
            oneInch.plan(vault, _data(USDG, 0.5 ether, call));
        }
        bytes memory c = _swap(NATIVE, USDG, vault, 0.5 ether, 500e6, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.WrongEthAmount.selector, 0.4 ether, 0.5 ether));
        oneInch.plan(vault, _data(USDG, 0.4 ether, c));
        c = _swap(USDG, NATIVE, vault, 100e6, 0.02 ether, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.WrongEthAmount.selector, 1, 0));
        oneInch.plan(vault, _data(address(0), 1, c));
        c = _swap(NATIVE, USDG, vault, 0, 0, 0);
        vm.expectRevert(OneInchAdapterV2.ZeroAmount.selector);
        oneInch.plan(vault, _data(USDG, 0, c));
        c = _swap(USDG, USDG, vault, 100e6, 0, 0);
        vm.expectRevert(OneInchAdapterV2.SameToken.selector);
        oneInch.plan(vault, _data(USDG, 0, c));
    }

    function test_RevertWhen_GateIsZeroOrCallTooShort() public {
        vm.expectRevert(OneInchAdapterV2.ZeroAddress.selector);
        new OneInchAdapterV2(address(0));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, bytes4(0x12345600)));
        oneInch.plan(vault, _data(USDG, 0, hex"123456"));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, bytes4(0)));
        oneInch.plan(vault, _data(USDG, 0, ""));
    }

    function test_RevertWhen_TokenOutOrLayoutWrong() public {
        bytes memory call = _swap(NATIVE, USDG, vault, 0.5 ether, 500e6, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.WrongTokenOut.selector, address(0), USDG));
        oneInch.plan(vault, _data(address(0), 0.5 ether, call));
        vm.expectRevert(OneInchAdapterV2.BadLayout.selector);
        oneInch.plan(vault, abi.encode(USDG, uint256(0.5 ether)));
        bytes memory bad = _data(USDG, 0.5 ether, call);
        bad[95] = 0x80; // the offset word of the router calldata
        vm.expectRevert(OneInchAdapterV2.BadLayout.selector);
        oneInch.plan(vault, bad);
    }

    function test_RevertWhen_BelowTheFloorOrUnpriced() public {
        uint256 floor = 500e6;
        bytes memory call = _swap(NATIVE, USDG, vault, 0.5 ether, floor - 1, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.MinReturnBelowFloor.selector, floor - 1, floor));
        oneInch.plan(vault, _data(USDG, 0.5 ether, call));
        vm.prank(vault);
        gate.setMinRate(address(0), USDG, 0);
        call = _swap(NATIVE, USDG, vault, 0.5 ether, floor, 0);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.UnpricedPair.selector, address(0), USDG));
        oneInch.plan(vault, _data(USDG, 0.5 ether, call));
    }
}

/// @notice OneInchAdapterV2 against the live Gate, the deployed x402 adapter and escrow, and the real 1inch
/// AggregationRouterV6 on Robinhood Chain.
contract MortiseOneInchV2ForkTest is AggregatorVault {
    uint256 internal constant FORK_BLOCK = 133440185;
    address internal constant X402 = 0xa3e7A52413be4c050f9d613c00b614f5dc59cCEb;
    address internal constant ESCROW = 0x0fCB7f2e7023e94eCD7c31D831b3f172931723e1;

    OneInchAdapterV2 internal oneInch;
    address internal server;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        oneInch = new OneInchAdapterV2(address(GATE));
        _setUpAggregator(address(oneInch));
        server = makeAddr("x402 server");
        _allow(X402, _addr(server));
        deal(USDG, vault, 600e6);
    }

    function _oneInch(
        address src,
        address dst,
        address srcReceiver,
        address dstReceiver,
        uint256 amount,
        uint256 minRet,
        address exec
    ) internal pure returns (bytes memory) {
        OneInchSwapDescription memory d = OneInchSwapDescription(src, dst, srcReceiver, dstReceiver, amount, minRet, 0);
        bytes memory call = abi.encodeCall(IOneInchRouter.swap, (exec, d, ""));
        return abi.encode(dst == NATIVE ? ETH : dst, src == NATIVE ? amount : 0, call);
    }

    function test_EthToUsdgAndBack() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor, address(executor)));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, floor, "at least the floor");
        assertEq(GATE.cap(vault, agent, ETH).used, 0.1 ether, "ETH charged");

        uint256 ethBefore = vault.balance;
        uint256 back = _floor(100e6, USDG_ETH_RATE);
        _run(address(oneInch), _oneInch(USDG, NATIVE, V2_WETH_USDG, address(0), 100e6, back, address(executor)));
        assertGe(vault.balance - ethBefore, back, "ETH back to the vault, at least the floor");
        assertEq(IERC20(USDG).allowance(vault, oneInch.ROUTER()), 0, "no allowance left");
    }

    /// @dev A route that keeps part of the output still pays at least the floor, and one that pays less fails.
    function test_DishonestRouteBoundedByFloor() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        executor.setKeepBps(500);
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor, address(executor)));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, floor, "the vault still got the floor");

        executor.setKeepBps(9_000);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor, address(executor)));
    }

    /// @dev Found in review (P1): the agent funds an x402 payment it never hands over, lets it expire, then "sells"
    /// ETH through an executor of its own that keeps the ETH and makes the escrow refund the payment to the vault.
    /// Through swap() the router pays the output from its own balance, so the refund counts for nothing there: the
    /// executor declares the floor as paid, the router cannot pay it, and the swap fails. The vault keeps its ETH and
    /// the payment stays in the escrow.
    function test_EscrowRefundCannotStandInForOutput() public {
        uint256 amountIn = 0.5 ether;
        uint256 floor = _floor(amountIn, ETH_USDG_RATE);
        bytes32 nonce = keccak256("v2 review");
        uint256 validBefore = vm.getBlockTimestamp() + 10 minutes;
        _run(X402, abi.encode(server, floor, uint256(0), validBefore, nonce));
        vm.warp(validBefore);

        uint256 ethBefore = vault.balance;
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        // The refund is really there at this time: anyone reclaiming now pays the vault the floor.
        uint256 snapshot = vm.snapshotState();
        IEscrowReclaim(ESCROW).reclaim(nonce);
        assertEq(IERC20(USDG).balanceOf(vault), usdgBefore + floor, "the refund is available");
        vm.revertToState(snapshot);
        // The router holds less than the floor, so it cannot pay what the executor declares.
        assertLt(IERC20(USDG).balanceOf(oneInch.ROUTER()), floor, "router balance below the floor");

        ReclaimingExecutor evil = new ReclaimingExecutor(ESCROW, nonce, floor);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(evil), vault, amountIn, floor, address(evil)));

        assertEq(vault.balance, ethBefore, "the vault kept its ETH");
        assertEq(IERC20(USDG).balanceOf(vault), usdgBefore, "no refund rode along");
        assertGe(IERC20(USDG).balanceOf(ESCROW), floor, "the payment is still in the escrow");
    }

    function test_RevertWhen_UnoswapEvenWithARealPool() public {
        uint256 dex = uint256(uint160(V2_WETH_USDG)) | (1 << 247);
        bytes memory call = abi.encodeCall(IOneInchRouter.ethUnoswap, (_floor(0.1 ether, ETH_USDG_RATE), dex));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.NotSwap.selector, IOneInchRouter.ethUnoswap.selector));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));
    }

    function test_RevertWhen_OutputNotToVault() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        bytes memory call = _oneInch(NATIVE, USDG, address(0), thief, 0.1 ether, floor, address(executor));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapterV2.WrongReceiver.selector, thief));
        _run(address(oneInch), call);
    }
}
