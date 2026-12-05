// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action, Plan} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate, IPermit2Allowance} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {UniswapV3Adapter, Swap} from "../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter, PoolKey} from "../src/adapters/UniswapV4Adapter.sol";
import {PonsV2Adapter, PonsV2Trader} from "../src/adapters/PonsV2Adapter.sol";
import {FlapAdapter, FlapExactInput} from "../src/adapters/FlapAdapter.sol";
import {UniswapV4LiquidityAdapter} from "../src/adapters/UniswapV4LiquidityAdapter.sol";
import {DcaModule} from "../src/modules/DcaModule.sol";
import {Roots} from "./Roots.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface IPositionManagerView {
    function nextTokenId() external view returns (uint256);
    function ownerOf(uint256 tokenId) external view returns (address);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
}

interface IPoolManagerInit {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
}

interface IPoolManagerView {
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IERC20Like {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

/// @notice The swap venues on a Robinhood Chain fork, run through the Gate by an agent: Uniswap v3
/// pools of the official factory, a Long.xyz pool on Uniswap v4 with its hook, and Pons V2 bonding curves
/// paired with ETH and with USDG. Pools, curves and tokens were read from chain data on 1 Dec 2026.
contract MortiseVenuesForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    bytes32 internal constant USER_OP_EVENT =
        keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant CRCL = 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5;
    // Official v3 pools: WETH/USDG fee 0.01% and CRCL/USDG fee 0.3%.
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant WETH_USDG_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;
    address internal constant CRCL_USDG_POOL = 0x654E4143e82a5824445Ade0824351C2A9ACD95a8;
    // Long.xyz: SPXC paired with the SPCX stock token in a v4 pool whose hook is Long's Doppler initializer.
    address internal constant SPCX = 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa;
    address internal constant SPXC = 0x726306308f4a286b4a3a5b527aaaC73Aa0071e18;
    address internal constant LONG_HOOK = 0x4e3468951D49f2EEa976eD0D6e75fFCb44a9a544;
    // Pons V2 tokens on their curves: VELTRUE paired with ETH, 24/7ers paired with USDG.
    address internal constant VELTRUE = 0xfFAE7282950724aC5E7042be362d590be38B986f;
    address internal constant VELTRUE_CURVE = 0xCFCB5Dd9E27bF0172fc1CDf39864b051f2B2d596;
    address internal constant SEVENS = 0xe26fe3628442f9be8347bd6750E2e63295555cE9;
    address internal constant SEVENS_CURVE = 0x600a08770bde55CF41Fc2E08138d80606A9a29e6;
    // A Flap token on its bonding curve, with a transfer tax, traded through the Flap Portal.
    address internal constant FLAP_TOKEN = 0x3e821c11306a35B56D5A83BB144e71A1a2FA7777;
    address internal constant FLAP_PORTAL = 0x26605f322f7fF986f381bB9A6e3f5DAb0bEaEb09;
    address internal constant POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    // A block where the live ETH/USDG pool still had the depth this suite's fee test needs.
    uint256 internal constant LIQUID_BLOCK = 128318583;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    UniswapV3Adapter internal v3;
    UniswapV4Adapter internal v4;
    PonsV2Trader internal trader;
    PonsV2Adapter internal pons;
    FlapAdapter internal flap;
    UniswapV4LiquidityAdapter internal lp;
    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;

    function setUp() public {
        _setUpAt(vm.envUint("FORK_BLOCK"));
    }

    function _setUpAt(uint256 blockNumber) internal {
        vm.createSelectFork(vm.rpcUrl("robinhood"), blockNumber);
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        v3 = new UniswapV3Adapter(address(gate));
        v4 = new UniswapV4Adapter(address(gate));
        trader = new PonsV2Trader();
        pons = new PonsV2Adapter(address(gate), address(trader));
        flap = new FlapAdapter(address(gate));
        lp = new UniswapV4LiquidityAdapter(address(gate));
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");
        vault = factory.createVault(Roots.ecdsa(root), 1);
        vm.deal(vault, 10 ether);
        deal(USDG, vault, 10_000e6);

        _gate(abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(v3), true)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(v4), true)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(flap), true)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(lp), true)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 5 ether, 1 days)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 5000e6, 1 days)));
    }

    /*//////////////////////////////////////////////////////////////
                               UNISWAP V3
    //////////////////////////////////////////////////////////////*/

    function test_V3SwapsEthForUsdg() public {
        _allowV3(WETH_USDG_POOL, ETH, USDG, 1000e24);
        uint256 usdgBefore = _balance(USDG);
        uint256 ethBefore = vault.balance;
        uint256 poolWethBefore = IERC20Like(WETH).balanceOf(WETH_USDG_POOL);
        _run(address(v3), abi.encode(Swap(ETH, USDG, 100, 0.5 ether, 0)));
        assertEq(ethBefore - vault.balance, 0.5 ether, "spent exactly the input");
        assertGe(_balance(USDG) - usdgBefore, 500e6, "received at least the floor");
        assertEq(UNIVERSAL_ROUTER.balance, 0, "no ETH left in the router");
        assertEq(IERC20Like(WETH).balanceOf(UNIVERSAL_ROUTER), 0, "no WETH left in the router");
        // The router traded the pool the adapter declared as the market, not another one.
        assertEq(
            IERC20Like(WETH).balanceOf(WETH_USDG_POOL) - poolWethBefore, 0.5 ether, "the declared pool got the input"
        );
    }

    function test_V3SwapsUsdgForEth() public {
        _allowV3(WETH_USDG_POOL, USDG, ETH, 0.0001e18 * 1e30);
        uint256 ethBefore = vault.balance;
        _run(address(v3), abi.encode(Swap(USDG, ETH, 100, 1000e6, 0)));
        assertGe(vault.balance - ethBefore, 0.1 ether, "received at least the floor");
        _assertNoAllowances(USDG, UNIVERSAL_ROUTER);
    }

    function test_V3SwapsUsdgForAStockToken() public {
        _allowV3(CRCL_USDG_POOL, USDG, CRCL, 1);
        uint256 before = _balance(CRCL);
        _run(address(v3), abi.encode(Swap(USDG, CRCL, 3000, 100e6, 0)));
        assertGt(_balance(CRCL), before, "bought CRCL");
        _assertNoAllowances(USDG, UNIVERSAL_ROUTER);
    }

    function test_RevertWhen_V3PoolMissing() public {
        vm.expectRevert(UniswapV3Adapter.NoPool.selector);
        v3.plan(vault, abi.encode(Swap(USDG, CRCL, 77, 100e6, 0)));
    }

    function test_RevertWhen_V3BelowFloor() public {
        // A floor of 100,000 USDG per ETH cannot be met.
        _allowV3(WETH_USDG_POOL, ETH, USDG, 100_000e24);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0.1 ether, 0)));
        vm.prank(agent);
        vm.expectRevert();
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                         UNISWAP V4 WITH A HOOK
    //////////////////////////////////////////////////////////////*/

    /// @dev Found in review: with ETH in, the whole amount is sent as value but the pool may take less; the rest
    /// stayed in the Universal Router for anyone to sweep. A fresh ETH/USDG pool with USDG only just below the
    /// price fills part of the swap; the unused ETH now comes back to the vault in the same call.
    function test_V4EthNotTakenComesBack() public {
        PoolKey memory live = _ethUsdg();
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(live)), uint256(6)));
        uint160 sqrtPrice = uint160(uint256(IPoolManagerView(POOL_MANAGER).extsload(slot)));
        PoolKey memory key = PoolKey(ETH, USDG, 4321, 60, address(0));
        int24 tick = IPoolManagerInit(POOL_MANAGER).initialize(key, sqrtPrice);
        _allowBand(key, 1000e24, 3e44);
        int24 upper = (tick / 60) * 60 - 60;
        uint256 usdgBefore = _balance(USDG);
        _run(
            address(lp),
            abi.encode(
                UniswapV4LiquidityAdapter.Op.Mint,
                abi.encode(UniswapV4LiquidityAdapter.Mint(key, upper - 600, upper, 3e14, 0, 5000e6))
            )
        );
        uint256 inRange = usdgBefore - _balance(USDG);
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(v4), keccak256(abi.encode(key)), true)));

        // 30% more ETH than the range can take at the current price, still above the 1000 USDG floor.
        uint256 price =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(1e18, sqrtPrice, 2 ** 96), sqrtPrice, 2 ** 96);
        uint128 amountIn = uint128(inRange * 1e18 / price * 13 / 10);
        uint256 ethBefore = vault.balance;
        uint256 routerBefore = UNIVERSAL_ROUTER.balance;
        _run(address(v4), abi.encode(key, true, amountIn, uint128(0)));
        assertEq(UNIVERSAL_ROUTER.balance, routerBefore, "nothing left in the router");
        assertLt(ethBefore - vault.balance, amountIn, "only what the pool took left the vault");
        assertGt(ethBefore - vault.balance, 0, "the swap ran");
    }

    function test_V4BuysALongTokenThroughItsHook() public {
        deal(SPCX, vault, 10e18);
        PoolKey memory key = PoolKey(SPCX, SPXC, 0x800000, 8, LONG_HOOK);
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(v4), keccak256(abi.encode(key)), true)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, SPCX, 5e18, 1 days)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (SPCX, SPXC, 1)));
        uint256 before = _balance(SPXC);
        _run(address(v4), abi.encode(key, true, uint128(1e18), uint128(0)));
        assertGt(_balance(SPXC), before, "bought SPXC");
        _assertNoAllowances(SPCX, UNIVERSAL_ROUTER);
    }

    /*//////////////////////////////////////////////////////////////
                             PONS V2 CURVES
    //////////////////////////////////////////////////////////////*/

    function test_PonsBuysAndSellsOnAnEthCurve() public {
        _allowPons(VELTRUE_CURVE, ETH, VELTRUE);
        uint256 ethBefore = vault.balance;
        _run(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        uint256 bought = _balance(VELTRUE);
        assertGt(bought, 0, "bought on the curve");
        assertLe(ethBefore - vault.balance, 0.01 ether, "spent at most the input");
        assertEq(address(trader).balance, 0, "trader keeps nothing");

        _run(address(pons), abi.encode(false, VELTRUE, bought, uint256(1)));
        assertEq(_balance(VELTRUE), 0, "sold everything");
        assertEq(address(trader).balance, 0, "the sale paid the vault, not the trader");
        assertEq(IERC20Like(VELTRUE).balanceOf(address(trader)), 0, "trader keeps no tokens");
        assertGt(vault.balance, ethBefore - 0.01 ether, "ETH came back");
        assertEq(IERC20Like(VELTRUE).allowance(vault, address(trader)), 0, "allowance spent");
    }

    function test_PonsBuysOnAUsdgCurve() public {
        _allowPons(SEVENS_CURVE, USDG, SEVENS);
        _run(address(pons), abi.encode(true, SEVENS, uint256(10e6), uint256(1)));
        assertGt(_balance(SEVENS), 0, "bought on the USDG curve");
        assertEq(IERC20Like(USDG).allowance(vault, address(trader)), 0, "allowance spent");
        assertEq(IERC20Like(USDG).balanceOf(address(trader)), 0, "trader keeps nothing");
        assertEq(IERC20Like(SEVENS).balanceOf(address(trader)), 0, "trader keeps no tokens");
    }

    /// @dev Floors are raw output per 1e36 raw input: a 95% floor for SEVENS, worth about 3.4 raw USDG per 1e18
    /// raw SEVENS, cannot be written per 1e18 but can per 1e36. Both curve adapters ask for exactly that floor.
    function test_CurveFloorsUseTheGateUnit() public {
        uint256 sellRate = 3.27e18; // raw USDG per 1e36 raw SEVENS
        _gate(abi.encodeCall(MortiseGate.setMinRate, (SEVENS, USDG, sellRate)));
        Plan memory p = pons.plan(vault, abi.encode(false, SEVENS, uint256(5e21), uint256(0)));
        (, uint256 amountIn, uint256 minOut) = abi.decode(_args(p.calls[1].callData), (address, uint256, uint256));
        assertEq(amountIn, 5e21, "amount");
        assertEq(minOut, 16_350, "0.01635 USDG for 5,000 SEVENS");
        // A floor that does not divide evenly is rounded up, never down.
        p = pons.plan(vault, abi.encode(false, SEVENS, uint256(5e21 + 1), uint256(0)));
        (,, minOut) = abi.decode(_args(p.calls[1].callData), (address, uint256, uint256));
        assertEq(minOut, 16_351, "pons floor rounded up");

        _gate(abi.encodeCall(MortiseGate.setMinRate, (ETH, FLAP_TOKEN, 7e40 + 1)));
        p = flap.plan(vault, abi.encode(ETH, FLAP_TOKEN, uint256(1e15), uint256(0)));
        FlapExactInput memory input = abi.decode(_args(p.calls[0].callData), (FlapExactInput));
        assertEq(input.minOutputAmount, 7e19 + 1, "flap floor rounded up");

        // 0.0003 ETH per USDG: 1000.5 USDG must bring at least 0.30015 ETH, rounded up.
        _gate(abi.encodeCall(MortiseGate.setMinRate, (USDG, ETH, 0.0003e18 * 1e30 + 1)));
        p = v3.plan(vault, abi.encode(Swap(USDG, ETH, 100, 1000.5e6, 0)));
        (, bytes[] memory inputs,) = abi.decode(_args(p.calls[2].callData), (bytes, bytes[], uint256));
        (, uint256 unwrapMin) = abi.decode(inputs[1], (address, uint256));
        assertEq(unwrapMin, 0.30015e18 + 1, "v3 floor rounded up");
    }

    /// @dev Call data without its selector.
    function _args(bytes memory callData) internal pure returns (bytes memory args) {
        args = new bytes(callData.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = callData[i + 4];
        }
    }

    function test_RevertWhen_PonsTokenNotLaunched() public {
        vm.expectRevert(abi.encodeWithSelector(PonsV2Trader.NotLaunched.selector, CRCL));
        pons.plan(vault, abi.encode(true, CRCL, uint256(1 ether), uint256(1)));
    }

    function test_RevertWhen_PonsCurveNotAllowed() public {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseGate.MarketNotAllowed.selector, address(pons), bytes32(uint256(uint160(VELTRUE_CURVE)))
            )
        );
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                                  FLAP
    //////////////////////////////////////////////////////////////*/

    function test_FlapBuysAndSellsATaxedToken() public {
        bytes32 market =
            ETH < FLAP_TOKEN ? keccak256(abi.encode(ETH, FLAP_TOKEN)) : keccak256(abi.encode(FLAP_TOKEN, ETH));
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(flap), market, true)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (ETH, FLAP_TOKEN, 1)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (FLAP_TOKEN, ETH, 1)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, FLAP_TOKEN, type(uint128).max, 1 days)));
        uint256 ethBefore = vault.balance;
        _run(address(flap), abi.encode(ETH, FLAP_TOKEN, uint256(0.01 ether), uint256(1)));
        uint256 bought = _balance(FLAP_TOKEN);
        assertGt(bought, 0, "bought through the Portal");
        assertEq(ethBefore - vault.balance, 0.01 ether, "spent exactly the input");

        _run(address(flap), abi.encode(FLAP_TOKEN, ETH, bought, uint256(1)));
        assertEq(_balance(FLAP_TOKEN), 0, "sold everything");
        assertGt(vault.balance, ethBefore - 0.01 ether, "ETH came back");
        assertEq(IERC20Like(FLAP_TOKEN).allowance(vault, FLAP_PORTAL), 0, "allowance spent");
    }

    function test_RevertWhen_FlapPairNotAllowed() public {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(flap), abi.encode(ETH, FLAP_TOKEN, uint256(0.01 ether), uint256(1)));
        vm.prank(agent);
        vm.expectRevert();
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                         OPEN TRADING (K14)
    //////////////////////////////////////////////////////////////*/

    /// @dev No market and no floor set for the token: open markets and an open floor let the agent buy it.
    function test_OpenTradingBuysATokenTheOwnerNeverListed() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        _run(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        assertGt(_balance(VELTRUE), 0, "bought a token with no market or floor set");
    }

    /// @dev Caps still bound open trading: the agent cannot spend a token it has no cap for, and cannot spend
    /// more than its cap of a token it has one for.
    function test_RevertWhen_OpenTradingSpendsWithoutOrPastACap() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        _run(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        uint256 bought = _balance(VELTRUE);

        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(pons), abi.encode(false, VELTRUE, bought, uint256(1)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, VELTRUE, bought, 0));
        gate.execute(vault, actions);

        // The 0.01 ETH already spent today plus another 0.01 ETH passes a 0.015 ETH cap.
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 0.015 ether, 1 days)));
        actions[0] = Action(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 0.02 ether, 0.015 ether));
        gate.execute(vault, actions);
    }

    /// @dev Open markets are per agent and per adapter: another adapter still needs its markets set.
    function test_RevertWhen_OpenMarketsUsedOnAnotherAdapter() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(flap), abi.encode(ETH, FLAP_TOKEN, uint256(0.01 ether), uint256(1)));
        bytes32 market = flap.plan(vault, actions[0].data).market;
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(flap), market));
        gate.execute(vault, actions);
    }

    /// @dev Open trading is per agent: another agent of the same vault keeps the owner's lists.
    function test_RevertWhen_OpenTradingUsedByAnotherAgent() public {
        address other = makeAddr("other agent");
        _gate(abi.encodeCall(MortiseGate.setAgent, (other, type(uint64).max)));
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (other, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setCap, (other, ETH, 1 ether, 1 days)));
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        vm.prank(other);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseGate.MarketNotAllowed.selector, address(pons), bytes32(uint256(uint160(VELTRUE_CURVE)))
            )
        );
        gate.execute(vault, actions);
    }

    /// @dev An open floor waives only a missing floor: a floor the owner set still holds.
    function test_RevertWhen_OpenFloorMeetsASetFloor() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(v3), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        // 100,000 USDG per ETH, far above the market.
        _gate(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 100_000e24)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0.1 ether, 0)));
        vm.prank(agent);
        vm.expectRevert();
        gate.execute(vault, actions);
        assertEq(_balance(USDG), 10_000e6, "nothing swapped");
    }

    /// @dev The owner priced ETH to USDG only: an open floor does not open the other direction.
    function test_RevertWhen_OpenFloorSellsThePricedPairTheOtherWay() public {
        _allowV3(WETH_USDG_POOL, ETH, USDG, 1000e24);
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v3), abi.encode(Swap(USDG, ETH, 100, 100e6, 0)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NoMinRate.selector, USDG, ETH));
        gate.execute(vault, actions);
    }

    /// @dev A rate on ETH covers its WETH twin: an open floor does not let WETH trade the priced pair.
    function test_RevertWhen_OpenFloorTradesTheWethTwinOfAPricedPair() public {
        _allowV3(WETH_USDG_POOL, ETH, USDG, 1000e24);
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, WETH, 1 ether, 1 days)));
        deal(WETH, vault, 1 ether);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v3), abi.encode(Swap(WETH, USDG, 100, 0.1 ether, 0)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NoMinRate.selector, WETH, USDG));
        gate.execute(vault, actions);
    }

    /// @dev Without an open floor, a pair with no floor is refused even with open markets.
    function test_RevertWhen_OpenMarketsWithoutAnOpenFloor() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NoMinRate.selector, ETH, VELTRUE));
        gate.execute(vault, actions);
    }

    /// @dev Turning open trading off takes effect for the very next action.
    function test_OpenTradingStopsWhenTurnedOff() public {
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), true)));
        _gate(abi.encodeCall(MortiseGate.setOpenFloor, (agent, true)));
        _run(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        _gate(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(pons), false)));
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(pons), abi.encode(true, VELTRUE, uint256(0.01 ether), uint256(1)));
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseGate.MarketNotAllowed.selector, address(pons), bytes32(uint256(uint160(VELTRUE_CURVE)))
            )
        );
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                                  DCA
    //////////////////////////////////////////////////////////////*/

    function test_DcaBuysOnScheduleUntilItsRunsAreDone() public {
        address keeper = makeAddr("keeper");
        DcaModule dca = _dca(keeper, 1 days, 2, 0.2 ether);

        uint256 before = _balance(USDG);
        vm.prank(keeper);
        gate.trigger(vault, address(dca));
        assertGe(_balance(USDG) - before, 100e6, "first run bought USDG");

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DcaModule.NotDue.selector, uint64(block.timestamp + 1 days)));
        gate.trigger(vault, address(dca));

        vm.warp(block.timestamp + 1 days);
        vm.prank(keeper);
        gate.trigger(vault, address(dca));

        vm.warp(block.timestamp + 1 days);
        vm.prank(keeper);
        vm.expectRevert(DcaModule.Finished.selector);
        gate.trigger(vault, address(dca));
    }

    /// @dev The sandwich the keeper prevents: someone else cannot run the swap inside their own transaction.
    function test_RevertWhen_DcaTriggeredByAnyoneButTheKeeper() public {
        DcaModule dca = _dca(makeAddr("keeper"), 1 days, 2, 0.2 ether);
        address attacker = makeAddr("attacker");
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(DcaModule.NotKeeper.selector, attacker));
        gate.trigger(vault, address(dca));
    }

    function test_RevertWhen_DcaPlanWithoutAKeeper() public {
        DcaModule dca = new DcaModule();
        Action memory buy = Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0.1 ether, 0)));
        vm.expectRevert(DcaModule.ZeroKeeper.selector);
        dca.encodePlan(buy, address(0), 1 days, 0, 1);
    }

    function test_RevertWhen_DcaSpendsPastItsCap() public {
        address keeper = makeAddr("keeper");
        DcaModule dca = _dca(keeper, 1 hours, 10, 0.15 ether);
        vm.prank(keeper);
        gate.trigger(vault, address(dca));
        vm.warp(block.timestamp + 1 hours);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 0.2 ether, 0.15 ether));
        gate.trigger(vault, address(dca));
    }

    /*//////////////////////////////////////////////////////////////
                       UNISWAP V4 LIQUIDITY, PRICE BAND
    //////////////////////////////////////////////////////////////*/

    function test_LiquidityOpensTakesAndClosesAPosition() public {
        PoolKey memory key = _ethUsdg();
        _allowBand(key, 1000e24, 3e44);
        uint256 tokenId = IPositionManagerView(POSITION_MANAGER).nextTokenId();
        uint256 ethBefore = vault.balance;
        _mint(key, 1e12);
        assertEq(IPositionManagerView(POSITION_MANAGER).ownerOf(tokenId), vault, "the vault owns the position");
        assertGt(IPositionManagerView(POSITION_MANAGER).getPositionLiquidity(tokenId), 0, "liquidity added");
        assertLt(vault.balance, ethBefore, "ETH went into the position");
        assertEq(POSITION_MANAGER.balance, 0, "unused ETH swept back");
        _assertNoAllowances(USDG, POSITION_MANAGER);

        uint256 usdgBefore = _balance(USDG);
        _run(
            address(lp),
            abi.encode(
                UniswapV4LiquidityAdapter.Op.Decrease, abi.encode(UniswapV4LiquidityAdapter.Change(tokenId, 5e11, 0, 0))
            )
        );
        assertEq(IPositionManagerView(POSITION_MANAGER).getPositionLiquidity(tokenId), 5e11, "half taken out");
        assertGt(_balance(USDG), usdgBefore, "tokens came back to the vault");

        _run(address(lp), abi.encode(UniswapV4LiquidityAdapter.Op.Burn, abi.encode(tokenId, uint128(0), uint128(0))));
        vm.expectRevert();
        IPositionManagerView(POSITION_MANAGER).ownerOf(tokenId);
    }

    /// @dev Fees the position earned exceed the dust a tiny increase owes, so the vault's delta is positive. Runs at
    /// LIQUID_BLOCK: the live ETH/USDG pool has since thinned out so far that the 1 ETH sale that earns the fees
    /// drops its price from 1,388 to 8.87 USDG per ETH (block 130564748), outside any band.
    function test_LiquidityIncreaseTakesEarnedFeesToTheVault() public {
        _setUpAt(LIQUID_BLOCK);
        PoolKey memory key = _ethUsdg();
        _allowBand(key, 1000e24, 3e44);
        uint256 tokenId = IPositionManagerView(POSITION_MANAGER).nextTokenId();
        _mint(key, 1e13);
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(v4), keccak256(abi.encode(key)), true)));
        _run(address(v4), abi.encode(key, true, uint128(1 ether), uint128(0)));

        uint256 ethBefore = vault.balance;
        _run(
            address(lp),
            abi.encode(
                UniswapV4LiquidityAdapter.Op.Increase,
                abi.encode(UniswapV4LiquidityAdapter.Change(tokenId, 1e6, 1e12, 1e6))
            )
        );
        assertGt(vault.balance, ethBefore, "the earned ETH fees came to the vault");
        _assertNoAllowances(USDG, POSITION_MANAGER);
    }

    function test_RevertWhen_PoolPriceOutsideTheBand() public {
        PoolKey memory key = _ethUsdg();
        // A floor of 100,000 USDG per ETH puts the current price outside the band.
        _allowBand(key, 100_000e24, 3e44);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(lp), _mintData(key, 1e12));
        vm.prank(agent);
        vm.expectRevert(UniswapV4LiquidityAdapter.PriceOutOfBand.selector);
        gate.execute(vault, actions);
    }

    function test_RevertWhen_NoBandSet() public {
        bytes memory data = _mintData(_ethUsdg(), 1e12);
        vm.expectRevert(abi.encodeWithSelector(UniswapV4LiquidityAdapter.NoPriceBand.selector, ETH, USDG));
        lp.plan(vault, data);
    }

    function test_RevertWhen_PositionNotTheVaults() public {
        vm.expectRevert(abi.encodeWithSelector(UniswapV4LiquidityAdapter.NotVaultPosition.selector, uint256(1)));
        lp.plan(
            vault,
            abi.encode(UniswapV4LiquidityAdapter.Op.Decrease, abi.encode(UniswapV4LiquidityAdapter.Change(1, 1, 0, 0)))
        );
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _allowV3(address pool, address tokenIn, address tokenOut, uint256 rate) internal {
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(v3), bytes32(uint256(uint160(pool))), true)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (tokenIn, tokenOut, rate)));
    }

    function _allowPons(address curve, address quote, address token) internal {
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(pons), bytes32(uint256(uint160(curve))), true)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (quote, token, 1)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (token, quote, 1)));
        _gate(abi.encodeCall(MortiseGate.setCap, (agent, token, type(uint128).max, 1 days)));
    }

    /// @dev A DCA plan buying USDG with 0.1 ETH per run on the 0.01% v3 pool, capped at `cap` ETH a day.
    function _dca(address keeper, uint64 interval, uint32 runs, uint256 cap) internal returns (DcaModule dca) {
        dca = new DcaModule();
        Action memory buy = Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0.1 ether, 0)));
        _gate(
            abi.encodeCall(MortiseGate.setModule, (address(dca), true, dca.encodePlan(buy, keeper, interval, 0, runs)))
        );
        _gate(abi.encodeCall(MortiseGate.setAdapterAccess, (address(dca), address(v3), true)));
        _gate(abi.encodeCall(MortiseGate.setCap, (address(dca), ETH, uint128(cap), 1 days)));
        _allowV3(WETH_USDG_POOL, ETH, USDG, 1000e24);
    }

    function _ethUsdg() internal pure returns (PoolKey memory) {
        return PoolKey(ETH, USDG, 500, 10, address(0));
    }

    function _allowBand(PoolKey memory key, uint256 rate01, uint256 rate10) internal {
        _gate(abi.encodeCall(MortiseGate.setMarket, (address(lp), keccak256(abi.encode(key)), true)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (key.currency0, key.currency1, rate01)));
        _gate(abi.encodeCall(MortiseGate.setMinRate, (key.currency1, key.currency0, rate10)));
    }

    function _mint(PoolKey memory key, uint256 liquidity) internal {
        _run(address(lp), _mintData(key, liquidity));
    }

    /// @dev A position 2,000 ticks either side of the current tick, taking at most 1 ETH and 3,000 USDG.
    function _mintData(PoolKey memory key, uint256 liquidity) internal view returns (bytes memory) {
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), uint256(6)));
        int24 tick = int24(int256(uint256(IPoolManagerView(POOL_MANAGER).extsload(slot)) >> 160));
        int24 lower = (tick - 2000) / 10 * 10;
        int24 upper = (tick + 2000) / 10 * 10;
        return abi.encode(
            UniswapV4LiquidityAdapter.Op.Mint,
            abi.encode(UniswapV4LiquidityAdapter.Mint(key, lower, upper, liquidity, 1 ether, 3000e6))
        );
    }

    function _run(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        gate.execute(vault, actions);
    }

    function _balance(address token) internal view returns (uint256) {
        return IERC20Like(token).balanceOf(vault);
    }

    function _assertNoAllowances(address token, address spender) internal view {
        assertEq(IERC20Like(token).allowance(vault, PERMIT2), 0, "ERC-20 allowance to Permit2 spent");
        assertEq(IPermit2Allowance(PERMIT2).allowance(vault, token, spender).amount, 0, "Permit2 allowance spent");
    }

    /// @dev Sends a root-signed userOp that calls the Gate, and requires it to succeed.
    function _gate(bytes memory gateCall) internal {
        bytes memory callData = abi.encodeCall(
            IERC7579Account.execute,
            (ModeLib.encodeSimpleSingle(), ExecutionLib.encodeSingle(address(gate), 0, gateCall))
        );
        PackedUserOperation memory op = PackedUserOperation({
            sender: vault,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(vault, address(validator)),
            initCode: "",
            callData: callData,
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
        vm.recordLogs();
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == USER_OP_EVENT) {
                (, bool success,,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                assertTrue(success, "root userOp failed");
                return;
            }
        }
        revert("no UserOperationEvent");
    }
}
