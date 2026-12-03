// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {UniswapV3LiquidityAdapter} from "../src/adapters/UniswapV3LiquidityAdapter.sol";
import {CompoundModule} from "../src/modules/CompoundModule.sol";
import {LiveVault} from "./LiveVault.sol";

interface IV3Pool {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata)
        external
        returns (int256 amount0, int256 amount1);
}

interface IPositions {
    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96,
            address,
            address,
            address,
            uint24,
            int24,
            int24,
            uint128 liquidity,
            uint256,
            uint256,
            uint128,
            uint128
        );
}

/// @notice CompoundModule against the live Gate on Robinhood Chain, compounding a real Uniswap v3 WETH/USDG
/// position whose fees come from real swaps through the pool.
contract MortiseCompoundForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128560000;
    address internal constant POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;
    address internal constant NPM = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    uint160 internal constant MIN_SQRT = 4295128740;
    uint160 internal constant MAX_SQRT = 1461446703485210103287273052203988822378723970341;
    // In the Increase template, abi.encode(Op, abi.encode(Change)): amount0 and amount1 are words 5 and 6.
    uint16 internal constant WORD0 = 5;
    uint16 internal constant WORD1 = 6;
    // Least amounts worth a deposit: 1e6 wei of WETH, 0.0001 USDG.
    uint256 internal constant MIN0 = 1e6;
    uint256 internal constant MIN1 = 100;

    UniswapV3LiquidityAdapter internal lp;
    CompoundModule internal compound;
    address internal keeper;
    uint256 internal tokenId;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        lp = new UniswapV3LiquidityAdapter(address(GATE));
        compound = new CompoundModule(address(GATE));
        keeper = makeAddr("keeper");
        deal(WETH, vault, 2 ether);
        deal(USDG, vault, 5000e6);

        Execution[] memory s = new Execution[](10);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        s[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(lp), true)));
        s[2] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(lp), _addr(POOL), true)));
        s[3] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, WETH, 10 ether, 1 days)));
        s[4] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 10_000e6, 1 days)));
        // ETH between 1000 and 3000 USDG, the band the adapter checks the pool price against.
        s[5] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (WETH, USDG, 1000e24)));
        s[6] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, uint256(1e54) / 3000e6)));
        s[7] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (address(compound), address(lp), true)));
        s[8] = _gateCall(abi.encodeCall(MortiseGate.setCap, (address(compound), WETH, 1 ether, 1 days)));
        s[9] = _gateCall(abi.encodeCall(MortiseGate.setCap, (address(compound), USDG, 1000e6, 1 days)));
        _rootBatch(s);

        (, int24 tick,,,,,) = IV3Pool(POOL).slot0();
        UniswapV3LiquidityAdapter.Mint memory m =
            UniswapV3LiquidityAdapter.Mint(WETH, USDG, 100, tick - 60, tick + 60, 1 ether, 5000e6, 0, 0);
        vm.recordLogs();
        _run(address(lp), abi.encode(UniswapV3LiquidityAdapter.Op.Mint, abi.encode(m)));
        tokenId = _mintedId();
    }

    function test_CollectsThenDepositsOnlyTheFees() public {
        _install(_position(MIN0, MIN1));
        _trade();
        uint128 before = _liquidity();
        uint256 weth0 = IERC20(WETH).balanceOf(vault);
        uint256 usdg0 = IERC20(USDG).balanceOf(vault);

        _trigger();
        uint256 fee0 = IERC20(WETH).balanceOf(vault) - weth0;
        uint256 fee1 = IERC20(USDG).balanceOf(vault) - usdg0;
        assertGt(fee0, 0, "WETH fees collected");
        assertGt(fee1, 0, "USDG fees collected");
        assertEq(_liquidity(), before, "the collect does not deposit");
        CompoundModule.Position memory p = _state()[0];
        assertEq(p.collectedAt, block.timestamp, "round open");
        assertEq(p.base0, weth0, "WETH balance noted before the fees");
        assertEq(p.base1, usdg0, "USDG balance noted before the fees");

        _trigger();
        assertGt(_liquidity(), before, "fees deposited back into the position");
        assertGe(IERC20(WETH).balanceOf(vault), weth0, "no WETH beyond the fees");
        assertGe(IERC20(USDG).balanceOf(vault), usdg0, "no USDG beyond the fees");
        assertLe(GATE.cap(vault, address(compound), WETH).used, fee0, "WETH spent is at most the fees");
        assertLe(GATE.cap(vault, address(compound), USDG).used, fee1, "USDG spent is at most the fees");
        assertEq(IERC20(WETH).allowance(vault, NPM), 0, "WETH approval reset");
        assertEq(IERC20(USDG).allowance(vault, NPM), 0, "USDG approval reset");
        assertEq(_state()[0].collectedAt, 0, "round closed");

        vm.expectRevert(CompoundModule.NothingToRun.selector);
        _trigger();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _trigger();
        assertEq(_state()[0].collectedAt, vm.getBlockTimestamp(), "next round after the interval");
    }

    function test_DepositCutToTheCap() public {
        _capModule(USDG, 10 * MIN1);
        _install(_position(MIN0, MIN1));
        _trade();
        _trigger();
        _trigger();
        assertEq(GATE.cap(vault, address(compound), USDG).used, 10 * MIN1, "USDG cut to the cap");
        assertGt(GATE.cap(vault, address(compound), WETH).used, 0, "the deposit ran");
    }

    function test_DustLeftByTheCapDoesNotBlockTheKeeper() public {
        _capModule(WETH, 1);
        _install(_position(MIN0, MIN1));
        _trade();
        _trigger();
        uint128 before = _liquidity();
        _trigger();
        assertEq(_liquidity(), before, "no dust deposit");
        assertEq(_state()[0].collectedAt, 0, "round closed without reverting");
    }

    function _capModule(address token, uint256 amount) internal {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setCap, (address(compound), token, uint128(amount), 1 days)));
        _rootBatch(s);
    }

    function test_RoundEndsWithoutDepositAfterTheWindow() public {
        _install(_position(MIN0, MIN1));
        _trade();
        _trigger();
        uint128 before = _liquidity();
        vm.warp(vm.getBlockTimestamp() + compound.DEPOSIT_WINDOW() + 1);
        uint256 weth = IERC20(WETH).balanceOf(vault);
        _trigger();
        assertEq(_liquidity(), before, "no deposit after the window");
        assertEq(IERC20(WETH).balanceOf(vault), weth, "fees stay in the vault");
        assertEq(_state()[0].collectedAt, 0, "round closed");
    }

    function test_RoundEndsWithoutDepositBelowTheLeast() public {
        _install(_position(MIN0, 1_000_000e6));
        _trade();
        _trigger();
        uint128 before = _liquidity();
        _trigger();
        assertEq(_liquidity(), before, "fees below the least stay in the vault");
        assertEq(_state()[0].collectedAt, 0, "round closed");
    }

    function test_OneSidedFeesDoNotBlockTheKeeper() public {
        _install(_position(MIN0, MIN1));
        // One swap one way: the position earns WETH only.
        IV3Pool(POOL).swap(address(this), true, int256(0.5 ether), MIN_SQRT, "");
        _trigger();
        assertEq(IERC20(USDG).balanceOf(vault), _state()[0].base1, "no USDG fees");
        uint128 before = _liquidity();
        _trigger();
        assertEq(_liquidity(), before, "no single-token deposit");
        assertEq(_state()[0].collectedAt, 0, "round closed without reverting");
    }

    function test_RevertWhen_NotTheKeeper() public {
        _install(_position(MIN0, MIN1));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CompoundModule.NothingToRun.selector);
        GATE.trigger(vault, address(compound));
    }

    function test_RevertWhen_PoolNotListedForTheModule() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (address(compound), address(lp), false)));
        _rootBatch(s);
        _install(_position(MIN0, MIN1));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, address(lp)));
        GATE.trigger(vault, address(compound));
    }

    function test_RevertWhen_BadPositions() public {
        CompoundModule.Position[] memory ps = new CompoundModule.Position[](1);
        ps[0] = _position(MIN0, MIN1);
        ps[0].word1 = WORD0;
        vm.expectRevert(abi.encodeWithSelector(CompoundModule.BadTemplate.selector, 0));
        compound.encodePositions(ps);

        ps[0] = _position(MIN0, MIN1);
        ps[0].deposit = _increase(1);
        vm.expectRevert(abi.encodeWithSelector(CompoundModule.BadTemplate.selector, 0));
        compound.encodePositions(ps);

        ps[0] = _position(MIN0, MIN1);
        ps[0].interval = 0;
        vm.expectRevert(CompoundModule.InvalidPositions.selector);
        compound.encodePositions(ps);

        ps[0] = _position(MIN0, MIN1);
        ps[0].base0 = 1;
        vm.expectRevert(CompoundModule.InvalidPositions.selector);
        compound.encodePositions(ps);

        ps[0] = _position(0, MIN1);
        vm.expectRevert(CompoundModule.InvalidPositions.selector);
        compound.encodePositions(ps);
    }

    function _position(uint256 min0, uint256 min1) internal view returns (CompoundModule.Position memory p) {
        p.keeper = keeper;
        p.nextAt = uint64(vm.getBlockTimestamp());
        p.interval = 1 days;
        p.collect = Action(address(lp), abi.encode(UniswapV3LiquidityAdapter.Op.Collect, abi.encode(tokenId)));
        p.deposit = _increase(0);
        p.token0 = WETH;
        p.token1 = USDG;
        p.word0 = WORD0;
        p.word1 = WORD1;
        p.min0 = min0;
        p.min1 = min1;
    }

    function _increase(uint256 amount0) internal view returns (Action memory) {
        UniswapV3LiquidityAdapter.Change memory c = UniswapV3LiquidityAdapter.Change(tokenId, 0, amount0, 0, 0, 0);
        return Action(address(lp), abi.encode(UniswapV3LiquidityAdapter.Op.Increase, abi.encode(c)));
    }

    function _install(CompoundModule.Position memory p) internal {
        CompoundModule.Position[] memory ps = new CompoundModule.Position[](1);
        ps[0] = p;
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setModule, (address(compound), true, compound.encodePositions(ps))));
        _rootBatch(s);
    }

    function _trigger() internal {
        vm.prank(keeper);
        GATE.trigger(vault, address(compound));
    }

    function _state() internal view returns (CompoundModule.Position[] memory) {
        return abi.decode(GATE.moduleState(vault, address(compound)), (CompoundModule.Position[]));
    }

    function _liquidity() internal view returns (uint128 liquidity) {
        (,,,,,,, liquidity,,,,) = IPositions(NPM).positions(tokenId);
    }

    /// @dev Real swaps through the pool, both ways, so the position earns fees in both tokens.
    function _trade() internal {
        for (uint256 i; i < 3; ++i) {
            (, int256 out1) = IV3Pool(POOL).swap(address(this), true, int256(20 ether), MIN_SQRT, "");
            IV3Pool(POOL).swap(address(this), false, -out1, MAX_SQRT, "");
        }
    }

    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata) external {
        require(msg.sender == POOL, "not the pool");
        if (amount0 > 0) _pay(WETH, uint256(amount0));
        if (amount1 > 0) _pay(USDG, uint256(amount1));
    }

    function _pay(address token, uint256 amount) internal {
        deal(token, address(this), amount);
        require(IERC20(token).transfer(POOL, amount), "pay");
    }

    function _mintedId() internal view returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 transferTopic = keccak256("Transfer(address,address,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == NPM && logs[i].topics[0] == transferTopic && logs[i].topics.length == 4) {
                return uint256(logs[i].topics[3]);
            }
        }
        revert("no position minted");
    }
}
