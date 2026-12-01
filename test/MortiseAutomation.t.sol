// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {UniswapV3Adapter, Swap} from "../src/adapters/UniswapV3Adapter.sol";
import {TransferAdapter} from "../src/adapters/TransferAdapter.sol";
import {WethAdapter} from "../src/adapters/WethAdapter.sol";
import {AcrossAdapter} from "../src/adapters/AcrossAdapter.sol";
import {Erc4626Adapter} from "../src/adapters/Erc4626Adapter.sol";
import {UniswapV3LiquidityAdapter} from "../src/adapters/UniswapV3LiquidityAdapter.sol";
import {AutomationModule} from "../src/modules/AutomationModule.sol";
import {RebalanceModule} from "../src/modules/RebalanceModule.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {Roots} from "./Roots.sol";

interface IToken {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface IFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function decimals() external view returns (uint8);
}

interface IPoolState {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface INpm {
    function ownerOf(uint256 tokenId) external view returns (address);
    function positions(uint256 tokenId)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128);
}

/// @notice The automation modules and their adapters on a Robinhood Chain fork, against the real Uniswap v3 pools and
/// PositionManager, the Across SpokePool, Morpho vaults, WETH and the Chainlink ETH/USD feed.
contract MortiseAutomationForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant WETH_USDG_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;
    address internal constant ETH_USD_FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address internal constant USDG_USD_FEED = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    address internal constant STEAKHOUSE_USDG = 0xBeEff033F34C046626B8D0A041844C5d1A5409dd;
    address internal constant SPOKE_POOL = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    address internal constant NPM = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    // USDC on Ethereum, as the Across output token.
    bytes32 internal constant USDC_MAINNET = bytes32(uint256(uint160(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48)));
    bytes32 internal constant FUNDS_DEPOSITED = keccak256(
        "FundsDeposited(bytes32,bytes32,uint256,uint256,uint256,uint256,uint32,uint32,uint32,bytes32,bytes32,bytes32,bytes)"
    );

    MortiseGate internal gate;
    MortiseFactory internal factory;
    UniswapV3Adapter internal v3;
    TransferAdapter internal transfer;
    WethAdapter internal weth;
    AcrossAdapter internal across;
    Erc4626Adapter internal erc4626;
    UniswapV3LiquidityAdapter internal v3lp;
    AutomationModule internal automation;
    RebalanceModule internal rebalance;
    address internal vault;
    address internal agent;
    address internal keeper;
    address internal cold;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        MortiseRootValidator validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        v3 = new UniswapV3Adapter(address(gate));
        transfer = new TransferAdapter(address(gate));
        weth = new WethAdapter();
        across = new AcrossAdapter(address(gate));
        erc4626 = new Erc4626Adapter(address(gate));
        v3lp = new UniswapV3LiquidityAdapter(address(gate));
        automation = new AutomationModule(address(gate));
        rebalance = new RebalanceModule(address(gate));
        agent = makeAddr("agent");
        keeper = makeAddr("keeper");
        cold = makeAddr("cold wallet");
        vault = factory.createVault(Roots.ecdsa(makeAddr("root")), 1);
        vm.deal(vault, 10 ether);
        deal(USDG, vault, 10_000e6);
        _set(abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        // A wide ETH/USDG floor (ETH at 1000 to 3000 USDG) for swaps and the LP band.
        _set(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 1000e24)));
        _set(abi.encodeCall(MortiseGate.setMinRate, (WETH, USDG, 1000e24)));
        _set(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, uint256(1e54) / 3000e6)));
    }

    /*//////////////////////////////////////////////////////////////
                           TRANSFER AND WETH
    //////////////////////////////////////////////////////////////*/

    function test_TransferOnlyToListedRecipients() public {
        _allow(agent, address(transfer), transfer.marketOf(USDG, cold), USDG, 500e6);
        _act(agent, address(transfer), abi.encode(USDG, cold, uint256(200e6)));
        assertEq(IToken(USDG).balanceOf(cold), 200e6, "listed recipient paid");

        // Open markets never add a recipient.
        _set(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(transfer), true)));
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(TransferAdapter.NotListed.selector, USDG, stranger));
        _act(agent, address(transfer), abi.encode(USDG, stranger, uint256(1e6)));

        // The cap still bounds a listed recipient.
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 501e6, 500e6));
        _act(agent, address(transfer), abi.encode(USDG, cold, uint256(301e6)));
    }

    function test_WrapAndUnwrap() public {
        _allow(agent, address(weth), bytes32(uint256(uint160(WETH))), ETH, 2 ether);
        _set(abi.encodeCall(MortiseGate.setCap, (agent, WETH, 2 ether, 1 days)));
        uint256 ethBefore = vault.balance;
        _act(agent, address(weth), abi.encode(true, uint256(1 ether)));
        assertEq(IToken(WETH).balanceOf(vault), 1 ether, "wrapped");
        _act(agent, address(weth), abi.encode(false, uint256(0.4 ether)));
        assertEq(IToken(WETH).balanceOf(vault), 0.6 ether, "unwrapped");
        assertEq(vault.balance, ethBefore - 0.6 ether, "ETH back in the vault");
    }

    /*//////////////////////////////////////////////////////////////
                                ACROSS
    //////////////////////////////////////////////////////////////*/

    function test_BridgeOnlyOnListedRoutes() public {
        bytes32 to = bytes32(uint256(uint160(cold)));
        bytes32 route = across.routeOf(1, to, USDG, USDC_MAINNET, 0.99e36);
        _allow(agent, address(across), route, USDG, 1000e6);

        uint256 before = IToken(USDG).balanceOf(vault);
        vm.recordLogs();
        _act(agent, address(across), abi.encode(_bridge(to, 0.99e36, 100e6, 99.5e6)));
        assertEq(before - IToken(USDG).balanceOf(vault), 100e6, "input left the vault");
        assertEq(IToken(USDG).allowance(vault, SPOKE_POOL), 0, "approval spent");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == SPOKE_POOL && logs[i].topics[0] == FUNDS_DEPOSITED) {
                found = true;
                // Indexed: destination chain, deposit id, depositor.
                assertEq(uint256(logs[i].topics[1]), 1, "destination chain");
                assertEq(logs[i].topics[3], bytes32(uint256(uint160(vault))), "the vault is the depositor");
                (,,,,,,, bytes32 recipient,,) = abi.decode(
                    logs[i].data, (bytes32, bytes32, uint256, uint256, uint32, uint32, uint32, bytes32, bytes32, bytes)
                );
                assertEq(recipient, to, "the listed recipient");
            }
        }
        assertTrue(found, "deposit recorded by the SpokePool");

        // Too little output for the route's rate.
        vm.expectRevert(abi.encodeWithSelector(AcrossAdapter.OutputTooLow.selector, 98e6, 99e6));
        _act(agent, address(across), abi.encode(_bridge(to, 0.99e36, 100e6, 98e6)));

        // Another recipient, or a lower rate, is another route; open markets never add one.
        _set(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(across), true)));
        bytes32 thief = bytes32(uint256(uint160(makeAddr("thief"))));
        vm.expectRevert(
            abi.encodeWithSelector(
                AcrossAdapter.NotListed.selector, across.routeOf(1, thief, USDG, USDC_MAINNET, 0.99e36)
            )
        );
        _act(agent, address(across), abi.encode(_bridge(thief, 0.99e36, 100e6, 99.5e6)));
        vm.expectRevert(
            abi.encodeWithSelector(AcrossAdapter.NotListed.selector, across.routeOf(1, to, USDG, USDC_MAINNET, 1))
        );
        _act(agent, address(across), abi.encode(_bridge(to, 1, 100e6, 1)));
    }

    /*//////////////////////////////////////////////////////////////
                             MORPHO VAULT
    //////////////////////////////////////////////////////////////*/

    function test_DepositAndWithdrawMorphoVault() public {
        _allow(agent, address(erc4626), bytes32(uint256(uint160(STEAKHOUSE_USDG))), USDG, 2000e6);
        _set(abi.encodeCall(MortiseGate.setCap, (agent, STEAKHOUSE_USDG, type(uint128).max, 1 days)));
        _act(agent, address(erc4626), abi.encode(Erc4626Adapter.Op.Deposit, STEAKHOUSE_USDG, uint256(1000e6)));
        uint256 shares = IToken(STEAKHOUSE_USDG).balanceOf(vault);
        assertGt(shares, 0, "shares to the vault");
        assertEq(IToken(USDG).allowance(vault, STEAKHOUSE_USDG), 0, "approval reset");
        assertEq(IToken(USDG).balanceOf(vault), 9000e6, "assets went in");

        _act(agent, address(erc4626), abi.encode(Erc4626Adapter.Op.Withdraw, STEAKHOUSE_USDG, uint256(400e6)));
        assertEq(IToken(USDG).balanceOf(vault), 9400e6, "assets back");
        _act(
            agent,
            address(erc4626),
            abi.encode(Erc4626Adapter.Op.Redeem, STEAKHOUSE_USDG, IToken(STEAKHOUSE_USDG).balanceOf(vault))
        );
        assertEq(IToken(STEAKHOUSE_USDG).balanceOf(vault), 0, "all shares redeemed");
        assertApproxEqAbs(IToken(USDG).balanceOf(vault), 10_000e6, 2, "everything back, rounding aside");

        // An unlisted vault, even with open markets.
        _set(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(erc4626), true)));
        address other = 0xbEeFF0fb1Dc19344A87b8479dAb60A2e16160737;
        vm.expectRevert(abi.encodeWithSelector(Erc4626Adapter.NotListed.selector, other));
        _act(agent, address(erc4626), abi.encode(Erc4626Adapter.Op.Deposit, other, uint256(1e6)));
    }

    /*//////////////////////////////////////////////////////////////
                             UNISWAP V3 LP
    //////////////////////////////////////////////////////////////*/

    function test_V3PositionLifecycle() public {
        _allow(agent, address(v3lp), bytes32(uint256(uint160(WETH_USDG_POOL))), USDG, type(uint128).max);
        _set(abi.encodeCall(MortiseGate.setCap, (agent, WETH, type(uint128).max, 1 days)));
        deal(WETH, vault, 2 ether);
        (, int24 tick,,,,,) = IPoolState(WETH_USDG_POOL).slot0();
        UniswapV3LiquidityAdapter.Mint memory m = UniswapV3LiquidityAdapter.Mint({
            token0: WETH,
            token1: USDG,
            fee: 100,
            tickLower: tick - 600,
            tickUpper: tick + 600,
            amount0: 1 ether,
            amount1: 3000e6,
            amount0Min: 0,
            amount1Min: 0
        });
        vm.recordLogs();
        _act(agent, address(v3lp), abi.encode(UniswapV3LiquidityAdapter.Op.Mint, abi.encode(m)));
        uint256 tokenId = _mintedId();
        assertEq(INpm(NPM).ownerOf(tokenId), vault, "the vault owns the position");
        assertEq(IToken(WETH).allowance(vault, NPM), 0, "WETH approval reset");
        assertEq(IToken(USDG).allowance(vault, NPM), 0, "USDG approval reset");
        (,,,,,,, uint128 liquidity,,,,) = INpm(NPM).positions(tokenId);
        assertGt(liquidity, 0, "liquidity added");

        UniswapV3LiquidityAdapter.Change memory c = UniswapV3LiquidityAdapter.Change(tokenId, 0, 0.1 ether, 300e6, 0, 0);
        _act(agent, address(v3lp), abi.encode(UniswapV3LiquidityAdapter.Op.Increase, abi.encode(c)));
        (,,,,,,, uint128 more,,,,) = INpm(NPM).positions(tokenId);
        assertGt(more, liquidity, "liquidity increased");

        uint256 usdgBefore = IToken(USDG).balanceOf(vault);
        c = UniswapV3LiquidityAdapter.Change(tokenId, more, 0, 0, 0, 0);
        _act(agent, address(v3lp), abi.encode(UniswapV3LiquidityAdapter.Op.Decrease, abi.encode(c)));
        assertGt(IToken(USDG).balanceOf(vault), usdgBefore, "liquidity paid to the vault");
        _act(agent, address(v3lp), abi.encode(UniswapV3LiquidityAdapter.Op.Burn, abi.encode(tokenId)));
        vm.expectRevert();
        INpm(NPM).ownerOf(tokenId);

        // Someone else's position is refused.
        vm.expectRevert(abi.encodeWithSelector(UniswapV3LiquidityAdapter.NotVaultPosition.selector, 1));
        v3lp.plan(vault, abi.encode(UniswapV3LiquidityAdapter.Op.Collect, abi.encode(uint256(1))));
    }

    function test_V3LiquidityNeedsThePriceBand() public {
        _set(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, 0)));
        (, int24 tick,,,,,) = IPoolState(WETH_USDG_POOL).slot0();
        UniswapV3LiquidityAdapter.Mint memory m =
            UniswapV3LiquidityAdapter.Mint(WETH, USDG, 100, tick - 600, tick + 600, 1 ether, 3000e6, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3LiquidityAdapter.NoPriceBand.selector, WETH, USDG));
        v3lp.plan(vault, abi.encode(UniswapV3LiquidityAdapter.Op.Mint, abi.encode(m)));
        // A band that excludes the pool price.
        _set(abi.encodeCall(MortiseGate.setMinRate, (USDG, WETH, uint256(1e54) / 100e6)));
        vm.expectRevert(UniswapV3LiquidityAdapter.PriceOutOfBand.selector);
        v3lp.plan(vault, abi.encode(UniswapV3LiquidityAdapter.Op.Mint, abi.encode(m)));
    }

    /*//////////////////////////////////////////////////////////////
                              AUTOMATION
    //////////////////////////////////////////////////////////////*/

    function test_RecurringTransferRunsOnSchedule() public {
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(1 days, 3, 0, _noCondition());
        tasks[0].steps[0] = _fixed(Action(address(transfer), abi.encode(USDG, cold, uint256(100e6))));
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(transfer), transfer.marketOf(USDG, cold), USDG, 100e6);

        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(makeAddr("stranger"));
        gate.trigger(vault, address(automation));

        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(IToken(USDG).balanceOf(cold), 100e6, "first run");
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));

        for (uint256 i; i < 2; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            vm.prank(keeper);
            gate.trigger(vault, address(automation));
        }
        assertEq(IToken(USDG).balanceOf(cold), 300e6, "three runs");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
    }

    function test_TakeProfitAndStopLossCancelEachOther() public {
        uint256 price = _ethPrice();
        // Take-profit far above the price, stop-loss just above it: the stop-loss fires and ends the pair.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _task(0, 1, 7, _condition(true, price * 2));
        tasks[0].steps[0] = _sellAllEth();
        tasks[1] = _task(0, 1, 7, _condition(false, price + 1e18));
        tasks[1].steps[0] = _sellAllEth();
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 100 ether);

        uint256 usdgBefore = IToken(USDG).balanceOf(vault);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        // Sold everything above the 1 ETH kept back, at the vault's floor or better.
        assertEq(vault.balance, 1 ether, "sold all but the reserve");
        assertGe(IToken(USDG).balanceOf(vault) - usdgBefore, 9 * 1000e6, "at or above the floor");

        AutomationModule.Task[] memory after_ =
            abi.decode(gate.moduleState(vault, address(automation)), (AutomationModule.Task[]));
        assertEq(after_[0].runsLeft, 0, "take-profit cancelled");
        assertEq(after_[1].runsLeft, 0, "stop-loss used");
        vm.deal(vault, 10 ether);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
    }

    function test_ConditionWaitsForThePrice() public {
        uint256 price = _ethPrice();
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(0, 1, 0, _condition(true, price + 100e18));
        tasks[0].steps[0] = _sellAllEth();
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 100 ether);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));

        // Below the level it runs; once the feed's answer is older than maxAge, it counts as no price.
        tasks[0].condition = _condition(false, price + 100e18);
        _install(address(automation), automation.encodeTasks(tasks));
        uint256 fresh = vm.snapshotState();
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(vault.balance, 1 ether, "ran on a fresh price");
        vm.revertToState(fresh);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
    }

    function test_AutoCompoundDepositsWhatIsAboveTheReserve() public {
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(1 days, 10, 0, _noCondition());
        tasks[0].steps[0] = AutomationModule.Step({
            action: Action(address(erc4626), abi.encode(Erc4626Adapter.Op.Deposit, STEAKHOUSE_USDG, uint256(0))),
            token: USDG,
            keep: 2000e6,
            bps: 10_000,
            word: 2,
            amount: 100e6
        });
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(
            address(automation), address(erc4626), bytes32(uint256(uint160(STEAKHOUSE_USDG))), USDG, type(uint128).max
        );
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(IToken(USDG).balanceOf(vault), 2000e6, "reserve kept");
        assertGt(IToken(STEAKHOUSE_USDG).balanceOf(vault), 0, "the rest earns");

        // Below the minimum, the task waits instead of running.
        deal(USDG, vault, 2050e6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
    }

    function test_RevertWhen_TemplateHasNoPlaceholder() public {
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(0, 1, 0, _noCondition());
        tasks[0].steps[0] = _sellAllEth();
        tasks[0].steps[0].action.data = abi.encode(Swap(ETH, USDG, 100, 1, 0));
        vm.expectRevert(abi.encodeWithSelector(AutomationModule.BadTemplate.selector, 0, 0));
        automation.encodeTasks(tasks);
        tasks[0].steps[0].word = 40;
        vm.expectRevert(abi.encodeWithSelector(AutomationModule.BadTemplate.selector, 0, 0));
        automation.encodeTasks(tasks);
        tasks[0].keeper = address(0);
        vm.expectRevert(AutomationModule.InvalidTasks.selector);
        automation.encodeTasks(tasks);
    }

    function test_RevertWhen_IntervalTooLong() public {
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(automation.MAX_INTERVAL(), 2, 0, _noCondition());
        tasks[0].steps[0] = _sellAllEth();
        automation.encodeTasks(tasks);
        tasks[0].interval = automation.MAX_INTERVAL() + 1;
        vm.expectRevert(AutomationModule.InvalidTasks.selector);
        automation.encodeTasks(tasks);

        RebalanceModule.Pair[] memory pairs = new RebalanceModule.Pair[](1);
        pairs[0] = _pair(5000, 500);
        pairs[0].interval = rebalance.MAX_INTERVAL();
        rebalance.encodePairs(pairs);
        pairs[0].interval = rebalance.MAX_INTERVAL() + 1;
        vm.expectRevert(RebalanceModule.InvalidPairs.selector);
        rebalance.encodePairs(pairs);
    }

    function test_StopLossAboveTheCapSellsWhatTheCapAllows() public {
        // The stop-loss would sell 9 ETH but the module may spend 5 ETH a day: it sells 5, and the keeper's
        // other task still runs in the same trigger.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _task(0, 1, 0, _condition(false, _ethPrice() + 1e18));
        tasks[0].steps[0] = _sellAllEth();
        tasks[1] = _task(1 days, 3, 0, _noCondition());
        tasks[1].steps[0] = _fixed(Action(address(transfer), abi.encode(USDG, cold, uint256(100e6))));
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 5 ether);
        _allow(address(automation), address(transfer), transfer.marketOf(USDG, cold), USDG, 100e6);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(vault.balance, 5 ether, "sold what the cap allows");
        assertEq(IToken(USDG).balanceOf(cold), 100e6, "the other task ran");
    }

    function test_TasksShareTheBalance() public {
        // 60% of 10,000 USDG goes to Morpho, then half of what is left is paid out: 2,000, not half of 10,000.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _task(1 days, 5, 0, _noCondition());
        tasks[0].steps[0] = _fromBalance(
            Action(address(erc4626), abi.encode(Erc4626Adapter.Op.Deposit, STEAKHOUSE_USDG, uint256(0))), 6000
        );
        tasks[1] = _task(1 days, 5, 0, _noCondition());
        tasks[1].steps[0] = _fromBalance(Action(address(transfer), abi.encode(USDG, cold, uint256(0))), 5000);
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(
            address(automation), address(erc4626), bytes32(uint256(uint160(STEAKHOUSE_USDG))), USDG, type(uint128).max
        );
        _allow(address(automation), address(transfer), transfer.marketOf(USDG, cold), USDG, type(uint128).max);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(IToken(USDG).balanceOf(cold), 2000e6, "half of what the deposit left");
        assertEq(IToken(USDG).balanceOf(vault), 2000e6, "the rest stays");
    }

    function test_StepsOfOneTaskShareTheCap() public {
        // A 1,500 USDG daily cap: the first step pays 10% (1,000), the second would pay half of the 9,000 left but
        // gets the 500 the cap still allows.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(0, 1, 0, _noCondition());
        tasks[0].steps = new AutomationModule.Step[](2);
        tasks[0].steps[0] = _fromBalance(Action(address(transfer), abi.encode(USDG, cold, uint256(0))), 1000);
        tasks[0].steps[1] = _fromBalance(Action(address(transfer), abi.encode(USDG, cold, uint256(0))), 5000);
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(transfer), transfer.marketOf(USDG, cold), USDG, 1500e6);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(IToken(USDG).balanceOf(cold), 1500e6, "1,000 then the 500 left");

        // With the cap spent, a new task waits instead of reverting.
        tasks[0] = _task(0, 1, 0, _noCondition());
        tasks[0].steps[0] = _fromBalance(Action(address(transfer), abi.encode(USDG, cold, uint256(0))), 1000);
        _install(address(automation), automation.encodeTasks(tasks));
        vm.prank(keeper);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        gate.trigger(vault, address(automation));
    }

    function test_FixedStepsCountAgainstTheBudget() public {
        // A fixed 100 USDG payment, then 100% of the USDG left, under a 1,000 USDG daily cap: the second gets the
        // 900 the first leaves of the cap instead of failing the trigger.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _task(0, 1, 0, _noCondition());
        tasks[0].steps[0] = _fixed(Action(address(transfer), abi.encode(USDG, cold, uint256(100e6))));
        tasks[0].steps[0].token = USDG;
        tasks[0].steps[0].amount = 100e6;
        tasks[1] = _task(0, 1, 0, _noCondition());
        tasks[1].steps[0] = _fromBalance(Action(address(transfer), abi.encode(USDG, cold, uint256(0))), 10_000);
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(transfer), transfer.marketOf(USDG, cold), USDG, 1000e6);
        vm.prank(keeper);
        gate.trigger(vault, address(automation));
        assertEq(IToken(USDG).balanceOf(cold), 1000e6, "100 fixed, then the 900 the cap allows");

        // A fixed step that no longer fits the cap waits.
        tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(0, 1, 0, _noCondition());
        tasks[0].steps[0] = _fixed(Action(address(transfer), abi.encode(USDG, cold, uint256(100e6))));
        tasks[0].steps[0].token = USDG;
        tasks[0].steps[0].amount = 100e6;
        _install(address(automation), automation.encodeTasks(tasks));
        vm.prank(keeper);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        gate.trigger(vault, address(automation));

        // So does one larger than the balance, whatever the cap.
        _set(abi.encodeCall(MortiseGate.setCap, (address(automation), USDG, type(uint128).max, 1 days)));
        tasks[0].steps[0].action = Action(address(transfer), abi.encode(USDG, cold, uint256(9001e6)));
        tasks[0].steps[0].amount = 9001e6;
        _install(address(automation), automation.encodeTasks(tasks));
        vm.prank(keeper);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        gate.trigger(vault, address(automation));
    }

    function test_BrokenFeedWaitsInsteadOfReverting() public {
        // A feed that reverts reads as no price: the task waits and the trigger fails only with NothingToRun.
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](1);
        tasks[0] = _task(0, 1, 0, _condition(false, type(uint256).max));
        tasks[0].condition.feed.feed = USDG;
        tasks[0].steps[0] = _sellAllEth();
        _install(address(automation), automation.encodeTasks(tasks));
        _allow(address(automation), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 100 ether);
        vm.prank(keeper);
        vm.expectRevert(AutomationModule.NothingToRun.selector);
        gate.trigger(vault, address(automation));

        // A price condition needs a maximum age.
        tasks[0].condition = _condition(false, type(uint256).max);
        tasks[0].condition.feed.maxAge = 0;
        vm.expectRevert(AutomationModule.InvalidTasks.selector);
        automation.encodeTasks(tasks);
    }

    /*//////////////////////////////////////////////////////////////
                               REBALANCE
    //////////////////////////////////////////////////////////////*/

    function test_RebalanceSellsTheExcessBackToTarget() public {
        // 10 ETH and 10,000 USDG; target 50% ETH with a 5% band: ETH is overweight, the excess is sold.
        RebalanceModule.Pair[] memory pairs = new RebalanceModule.Pair[](1);
        pairs[0] = _pair(5000, 500);
        _install(address(rebalance), rebalance.encodePairs(pairs));
        _allow(address(rebalance), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 100 ether);
        _set(abi.encodeCall(MortiseGate.setCap, (address(rebalance), USDG, type(uint128).max, 1 days)));

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(RebalanceModule.NothingToRun.selector);
        gate.trigger(vault, address(rebalance));

        vm.prank(keeper);
        gate.trigger(vault, address(rebalance));
        uint256 price = _ethPrice();
        uint256 ethValue = vault.balance * price / 1e18;
        uint256 usdgValue = IToken(USDG).balanceOf(vault) * 1e12;
        uint256 share = ethValue * 10_000 / (ethValue + usdgValue);
        assertApproxEqAbs(share, 5000, 100, "back near the target");

        // Inside the band now, and waiting for its interval anyway.
        vm.prank(keeper);
        vm.expectRevert(RebalanceModule.NothingToRun.selector);
        gate.trigger(vault, address(rebalance));
    }

    function test_RebalanceSaleIsCutToTheCap() public {
        RebalanceModule.Pair[] memory pairs = new RebalanceModule.Pair[](1);
        pairs[0] = _pair(5000, 500);
        _install(address(rebalance), rebalance.encodePairs(pairs));
        _allow(address(rebalance), address(v3), bytes32(uint256(uint160(WETH_USDG_POOL))), ETH, 1 ether);
        _set(abi.encodeCall(MortiseGate.setCap, (address(rebalance), USDG, type(uint128).max, 1 days)));
        vm.prank(keeper);
        gate.trigger(vault, address(rebalance));
        assertEq(vault.balance, 9 ether, "one ETH, the cap");
    }

    function test_RebalanceSetsTheOracleMinimum() public {
        RebalanceModule.Pair[] memory pairs = new RebalanceModule.Pair[](1);
        pairs[0] = _pair(5000, 500);
        _install(address(rebalance), rebalance.encodePairs(pairs));
        _set(abi.encodeCall(MortiseGate.setCap, (address(rebalance), ETH, type(uint128).max, 1 days)));
        (Action[] memory actions,) = rebalance.propose(vault, keeper, gate.moduleState(vault, address(rebalance)));
        Swap memory sale = abi.decode(actions[0].data, (Swap));
        uint256 usd = uint256(sale.amountIn) * _price(ETH_USD_FEED) / 1e18;
        uint256 expected = usd * 9900 / 10_000 * 1e6 / _price(USDG_USD_FEED);
        assertEq(sale.amountOutMinimum, expected, "oracle value less 1%");
        assertGt(sale.amountOutMinimum, 0, "a real minimum");
    }

    function test_RevertWhen_PairIsUnsafe() public {
        RebalanceModule.Pair[] memory pairs = new RebalanceModule.Pair[](1);
        pairs[0] = _pair(5000, 500);
        pairs[0].slippageBps = 0;
        vm.expectRevert(RebalanceModule.InvalidPairs.selector);
        rebalance.encodePairs(pairs);
        pairs[0] = _pair(5000, 500);
        pairs[0].interval = 0;
        vm.expectRevert(RebalanceModule.InvalidPairs.selector);
        rebalance.encodePairs(pairs);
        pairs[0] = _pair(5000, 500);
        pairs[0].feedA.maxAge = 0;
        vm.expectRevert(RebalanceModule.InvalidPairs.selector);
        rebalance.encodePairs(pairs);
        pairs[0] = _pair(5000, 500);
        pairs[0].feedA.stockToken = USDG;
        vm.expectRevert(RebalanceModule.InvalidPairs.selector);
        rebalance.encodePairs(pairs);
        pairs[0] = _pair(5000, 500);
        pairs[0].minOutWordA = pairs[0].wordA;
        vm.expectRevert(abi.encodeWithSelector(RebalanceModule.BadTemplate.selector, 0));
        rebalance.encodePairs(pairs);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev `bps` of the vault's USDG, written into word 2 of `a`.
    function _fromBalance(Action memory a, uint16 bps) internal pure returns (AutomationModule.Step memory s) {
        s.action = a;
        s.token = USDG;
        s.bps = bps;
        s.word = 2;
    }

    /// @dev A feed's price with 18 decimals.
    function _price(address feed) internal view returns (uint256) {
        (, int256 answer,,,) = IFeed(feed).latestRoundData();
        return uint256(answer) * 10 ** (18 - IFeed(feed).decimals());
    }

    function _task(uint64 interval, uint32 runs, uint32 group, AutomationModule.Condition memory c)
        internal
        view
        returns (AutomationModule.Task memory t)
    {
        t.keeper = keeper;
        t.nextAt = uint64(vm.getBlockTimestamp());
        t.interval = interval;
        t.runsLeft = runs;
        t.group = group;
        t.condition = c;
        t.steps = new AutomationModule.Step[](1);
    }

    function _fixed(Action memory a) internal pure returns (AutomationModule.Step memory s) {
        s.action = a;
    }

    /// @dev Sell every ETH above a 1 ETH reserve through the 0.01% WETH/USDG pool; the amount is word 3.
    function _sellAllEth() internal view returns (AutomationModule.Step memory) {
        return AutomationModule.Step({
            action: Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0, 0))),
            token: ETH,
            keep: 1 ether,
            bps: 10_000,
            word: 3,
            amount: 0.01 ether
        });
    }

    function _noCondition() internal pure returns (AutomationModule.Condition memory c) {}

    function _condition(bool above, uint256 price) internal pure returns (AutomationModule.Condition memory c) {
        c.feed = Feed(ETH_USD_FEED, 1 days, address(0));
        c.above = above;
        c.price = price;
    }

    function _pair(uint16 target, uint16 band) internal view returns (RebalanceModule.Pair memory p) {
        p.keeper = keeper;
        p.tokenA = ETH;
        p.tokenB = USDG;
        p.feedA = Feed(ETH_USD_FEED, 1 days, address(0));
        p.feedB = Feed(USDG_USD_FEED, 1 days, address(0));
        p.targetBpsA = target;
        p.bandBps = band;
        p.slippageBps = 100;
        p.interval = 1 hours;
        p.nextAt = uint64(vm.getBlockTimestamp());
        p.minTradeUsd = 10e18;
        p.sellA = Action(address(v3), abi.encode(Swap(ETH, USDG, 100, 0, 0)));
        p.wordA = 3;
        p.minOutWordA = 4;
        p.sellB = Action(address(v3), abi.encode(Swap(USDG, ETH, 100, 0, 0)));
        p.wordB = 3;
        p.minOutWordB = 4;
    }

    function _bridge(bytes32 to, uint256 minRate, uint256 amountIn, uint256 amountOut)
        internal
        view
        returns (AcrossAdapter.Bridge memory)
    {
        return AcrossAdapter.Bridge({
            destinationChainId: 1,
            recipient: to,
            inputToken: USDG,
            outputToken: USDC_MAINNET,
            minRate: minRate,
            inputAmount: amountIn,
            outputAmount: amountOut,
            quoteTimestamp: uint32(vm.getBlockTimestamp()),
            fillDeadline: uint32(vm.getBlockTimestamp() + 1 hours)
        });
    }

    function _ethPrice() internal view returns (uint256) {
        (, int256 answer,,,) = IFeed(ETH_USD_FEED).latestRoundData();
        return uint256(answer) * 1e10;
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

    /// @dev Lets `actor` use `adapter` on `market`, with a cap on `token`.
    function _allow(address actor, address adapter, bytes32 market, address token, uint256 cap) internal {
        _set(abi.encodeCall(MortiseGate.setAdapterAccess, (actor, adapter, true)));
        _set(abi.encodeCall(MortiseGate.setMarket, (adapter, market, true)));
        _set(abi.encodeCall(MortiseGate.setCap, (actor, token, uint128(cap), 1 days)));
    }

    function _install(address module, bytes memory state) internal {
        _set(abi.encodeCall(MortiseGate.setModule, (module, true, state)));
    }

    /// @dev A setting changed by the vault itself, which is what a root userOp does.
    function _set(bytes memory gateCall) internal {
        vm.prank(vault);
        (bool ok, bytes memory ret) = address(gate).call(gateCall);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function _act(address actor, address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(actor);
        gate.execute(vault, actions);
    }
}
