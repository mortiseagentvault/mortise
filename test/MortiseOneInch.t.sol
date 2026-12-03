// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {AggregatorVault} from "./AggregatorVault.sol";
import {OneInchAdapter, OneInchSwapDescription, IOneInchRouter} from "../src/adapters/OneInchAdapter.sol";

/// @notice OneInchAdapter against the live Gate and the real 1inch AggregationRouterV6 on Robinhood Chain.
contract MortiseOneInchForkTest is AggregatorVault {
    uint256 internal constant FORK_BLOCK = 128318583;

    OneInchAdapter internal oneInch;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        oneInch = new OneInchAdapter(address(GATE));
        _setUpAggregator(address(oneInch));
    }

    function _oneInch(
        address src,
        address dst,
        address srcReceiver,
        address dstReceiver,
        uint256 amount,
        uint256 minRet
    ) internal view returns (bytes memory) {
        OneInchSwapDescription memory d = OneInchSwapDescription(src, dst, srcReceiver, dstReceiver, amount, minRet, 0);
        bytes memory call = abi.encodeCall(IOneInchRouter.swap, (address(executor), d, ""));
        return abi.encode(dst == NATIVE ? ETH : dst, src == NATIVE ? amount : 0, call);
    }

    /// @dev An unoswap dex word for the v2 WETH/USDG pair (token0 WETH): bit 247 sells token0, bit 252 unwraps
    /// WETH output to ETH.
    function _dex(bool sellWeth, bool unwrap) internal pure returns (uint256) {
        return uint256(uint160(V2_WETH_USDG)) | (sellWeth ? 1 << 247 : 0) | (unwrap ? 1 << 252 : 0);
    }

    function test_EthToUsdgAndBack() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, _floor(0.1 ether, ETH_USDG_RATE)));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, _floor(0.1 ether, ETH_USDG_RATE), "at least the floor");
        assertEq(GATE.cap(vault, agent, ETH).used, 0.1 ether, "ETH charged");

        uint256 ethBefore = vault.balance;
        _run(address(oneInch), _oneInch(USDG, NATIVE, V2_WETH_USDG, address(0), 100e6, _floor(100e6, USDG_ETH_RATE)));
        assertGe(vault.balance - ethBefore, _floor(100e6, USDG_ETH_RATE), "ETH back to the vault, at least the floor");
        assertEq(IERC20(USDG).allowance(vault, oneInch.ROUTER()), 0, "no allowance left");
    }

    function test_UnoswapEthToUsdgAndBack() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        bytes memory call =
            abi.encodeCall(IOneInchRouter.ethUnoswap, (_floor(0.1 ether, ETH_USDG_RATE), _dex(true, false)));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, _floor(0.1 ether, ETH_USDG_RATE), "at least the floor");
        assertEq(GATE.cap(vault, agent, ETH).used, 0.1 ether, "ETH charged");

        uint256 ethBefore = vault.balance;
        call = abi.encodeCall(
            IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, _floor(100e6, USDG_ETH_RATE), _dex(false, true))
        );
        _run(address(oneInch), abi.encode(ETH, uint256(0), call));
        assertGe(vault.balance - ethBefore, _floor(100e6, USDG_ETH_RATE), "ETH back to the vault, at least the floor");
        assertEq(IERC20(USDG).allowance(vault, oneInch.ROUTER()), 0, "no allowance left");
    }

    function test_RevertWhen_OutputNotToVault() public {
        bytes memory call = _oneInch(NATIVE, USDG, address(0), thief, 0.1 ether, _floor(0.1 ether, ETH_USDG_RATE));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.WrongReceiver.selector, thief));
        _run(address(oneInch), call);
    }

    function test_RevertWhen_UnoswapToElsewhere() public {
        uint256 minRet = _floor(0.1 ether, ETH_USDG_RATE);
        bytes memory call =
            abi.encodeCall(IOneInchRouter.ethUnoswapTo, (uint256(uint160(thief)), minRet, _dex(true, false)));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.WrongReceiver.selector, thief));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));

        call = abi.encodeCall(IOneInchRouter.ethUnoswapTo, (0, minRet, _dex(true, false)));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.WrongReceiver.selector, address(type(uint160).max)));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));
    }

    function test_RevertWhen_MinReturnBelowFloor() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.MinReturnBelowFloor.selector, floor - 1, floor));
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor - 1));
    }

    function test_RevertWhen_PairUnpriced() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 0)));
        _rootBatch(s);
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.UnpricedPair.selector, ETH, USDG));
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, 1));
    }

    function test_RevertWhen_NotSwap() public {
        bytes memory call = abi.encodeWithSignature(
            "clipperSwap(address,uint256,address,uint256,uint256,uint256,bytes32,bytes32)",
            address(0),
            0,
            address(0),
            0,
            0,
            0,
            bytes32(0),
            bytes32(0)
        );
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.NotSwap.selector, bytes4(call)));
        _run(address(oneInch), abi.encode(USDG, uint256(0), call));
    }

    /// @dev The route is the agent's choice: a route that keeps part of the output still has to pay the vault at
    /// least the floor, and one that pays less does not settle.
    function test_DishonestRouteBoundedByFloor() public {
        uint256 floor = _floor(0.1 ether, ETH_USDG_RATE);
        executor.setKeepBps(500);
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor));
        assertGe(IERC20(USDG).balanceOf(vault) - usdgBefore, floor, "the vault still got the floor");

        executor.setKeepBps(9_000);
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(address(oneInch), _oneInch(NATIVE, USDG, address(0), vault, 0.1 ether, floor));
    }

    /// @dev unoswap calldata does not name the output token. A wrong declaration is caught by the Gate, which
    /// sees no increase of the declared token.
    function test_RevertWhen_TokenOutMisdeclared() public {
        Execution[] memory s = new Execution[](3);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, USDG_ETH_RATE)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(oneInch), _pair(USDG, WETH), true)));
        s[2] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, WETH, 1 ether, 1 days)));
        _rootBatch(s);
        deal(USDG, vault, 100e6);
        bytes memory call = abi.encodeCall(
            IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, _floor(100e6, USDG_ETH_RATE), _dex(false, true))
        );
        vm.expectRevert(MortiseGate.SwapNotSettled.selector);
        _run(address(oneInch), abi.encode(WETH, uint256(0), call));
    }

    function test_RevertWhen_FlagsOrEthWrong() public {
        uint256 dex = _dex(false, true) | (1 << 250);
        bytes memory call = abi.encodeCall(IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, 1e18, dex));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.UnsupportedFlags.selector, dex));
        _run(address(oneInch), abi.encode(ETH, uint256(0), call));

        call = abi.encodeCall(IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, 1e18, _dex(false, true)));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.WrongEthAmount.selector, 1, 0));
        _run(address(oneInch), abi.encode(ETH, uint256(1), call));

        uint256 v3 = uint256(uint160(V2_WETH_USDG)) | (uint256(1) << 253);
        call = abi.encodeCall(IOneInchRouter.ethUnoswap, (1e18, v3));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.UnsupportedFlags.selector, v3));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));

        uint256 noWrap = _dex(true, false) | (1 << 251);
        call = abi.encodeCall(IOneInchRouter.ethUnoswap, (1e18, noWrap));
        vm.expectRevert(abi.encodeWithSelector(OneInchAdapter.UnsupportedFlags.selector, noWrap));
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));

        call = abi.encodeCall(IOneInchRouter.unoswap, (uint256(uint160(USDG)), 100e6, 1e18, _dex(false, true)));
        call = abi.encodePacked(call, uint256(0));
        vm.expectRevert(OneInchAdapter.BadLayout.selector);
        _run(address(oneInch), abi.encode(ETH, uint256(0), call));
    }

    /// @dev On unoswap v2 hops the router trusts the reserves the pool reports, so an agent-made pool can satisfy
    /// the router's minimum and pay nothing. The Gate's balance check is what stops it.
    function test_RevertWhen_PoolLies() public {
        LyingPair liar = new LyingPair();
        uint256 dex = uint256(uint160(address(liar))) | (1 << 247);
        bytes memory call = abi.encodeCall(IOneInchRouter.ethUnoswap, (_floor(0.1 ether, ETH_USDG_RATE), dex));
        vm.expectRevert(MortiseGate.SwapNotSettled.selector);
        _run(address(oneInch), abi.encode(USDG, uint256(0.1 ether), call));
    }
}

/// @notice A fake v2 pair that reports deep reserves and pays nothing.
contract LyingPair {
    function getReserves() external pure returns (uint112, uint112, uint32) {
        return (1, type(uint112).max, 0);
    }

    function swap(uint256, uint256, address, bytes calldata) external {}
}
