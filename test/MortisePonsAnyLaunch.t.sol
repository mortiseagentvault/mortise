// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm, console2} from "forge-std/Test.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseAgentLeaseV2, MortiseAgentLeaseFactoryV2} from "../src/MortiseAgentLeaseV2.sol";
import {CallSpec, ArgRule, Check, Step} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterV2, MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";
import {UniswapV4Adapter, PoolKey} from "../src/adapters/UniswapV4Adapter.sol";
import {Launch, IEscrow, IFactory, IHook} from "./CreatorFeeSplitter.t.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

interface IAnyToken {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}

interface IPoolState {
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @notice The creator fee vault on any live Pons v3 launch whose creator fee recipient is an EOA, chosen on chain by
/// the package (PONS_TOKEN), quoted in ETH or in an ERC-20. Live contracts only.
contract MortisePonsAnyLaunchTest is QuantumLockV2Base {
    IEscrow internal constant ESCROW = IEscrow(0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C);
    IFactory internal constant PONS = IFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    // The factory's error when a former recipient tries to move the role, read on the fork at block 139304079.
    bytes4 internal constant NOT_RECIPIENT = 0xb9f93944;
    string internal constant SLH_KEY = "creator-slh";
    uint64 internal constant STEP = 1 days;
    uint64 internal constant AHEAD = 7 days;
    uint256 internal constant LINKS = 8;

    MortiseAgentLeaseFactoryV2 internal leases;
    MortiseCallAdapterFactoryV2 internal adapters;
    UniswapV4Adapter internal v4;
    string internal json;
    address internal keeper;
    address internal trader;
    address internal token;
    address internal pair;
    address internal hook;
    address internal creator;
    PoolKey internal key;
    uint256 internal nextLeaf;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _loadQuantumKeys();
        json = vm.readFile("deployments/4663.json");
        lock = MortiseQuantumLockV2(_live("lockV2"));
        gate = MortiseGate(_live("gate"));
        subVaults = MortiseSubVaults(_live("subVaults"));
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = MortiseFactory(_live("lockV2Factory"));
        slh = SlhDsaVerifier(_live("slhDsa128s"));
        leases = MortiseAgentLeaseFactoryV2(_live("agentLeasesV2"));
        adapters = MortiseCallAdapterFactoryV2(_live("callAdaptersV2"));
        v4 = UniswapV4Adapter(_live("uniswapV4"));

        token = vm.envAddress("PONS_TOKEN");
        Launch memory l = PONS.getLaunchedToken(token);
        assertTrue(l.exists, "a Pons launch");
        pair = l.pairToken;
        hook = PONS.hookOf(token);
        creator = l.creatorFeeRecipient;
        assertTrue(creator != address(0), "a creator fee recipient");
        assertTrue(hook != address(0), "a hooked pool");
        assertLe(l.poolFee, type(uint24).max);
        assertLe(l.tickSpacing, type(int24).max);
        assertGe(l.tickSpacing, type(int24).min);
        (address c0, address c1) = pair < token ? (pair, token) : (token, pair);
        key = PoolKey(c0, c1, uint24(l.poolFee), int24(l.tickSpacing), hook);

        (root, rootPk) = makeAddrAndKey("root");
        keeper = makeAddr("keeper");
        trader = makeAddr("trader");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", SLH_KEY), uint256(keccak256("pons any launch vault")));
        vm.deal(vault, 10 ether);
        assertTrue(MortiseQuantumCheckV2(_live("lockV2Check")).isLocked(vault), "born locked");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    function _rootBoth(bytes memory callData) internal returns (uint256 gasCost) {
        vm.recordLogs();
        _rootRunsWith(vault, callData, "owner", nextLeaf / 1024, nextLeaf % 1024, SLH_KEY, "");
        ++nextLeaf;
        gasCost = _actualGasCost();
    }

    function _rootCall(address target, bytes memory data) internal returns (uint256) {
        return _rootBoth(_single(target, data));
    }

    function _actualGasCost() internal view returns (uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("UserOperationEvent(bytes32,address,address,uint256,bool,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ENTRY_POINT) && logs[i].topics[0] == topic) {
                (, bool success, uint256 cost,) = abi.decode(logs[i].data, (uint256, bool, uint256, uint256));
                assertTrue(success, "root operation succeeded");
                return cost;
            }
        }
        revert("no UserOperationEvent");
    }

    function _poolLiquidity() internal view returns (uint160 sqrtPrice, uint128 liquidity) {
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), uint256(6)));
        sqrtPrice = uint160(uint256(IPoolState(POOL_MANAGER).extsload(slot)));
        liquidity = uint128(uint256(IPoolState(POOL_MANAGER).extsload(bytes32(uint256(slot) + 3))));
    }

    /// @dev True when the runtime code has PUSH4 selector, the way a Solidity dispatcher compares it.
    function _dispatches(address target, bytes4 selector) internal view returns (bool) {
        bytes memory code = target.code;
        for (uint256 i; i + 4 < code.length; ++i) {
            if (
                code[i] == 0x63 && code[i + 1] == selector[0] && code[i + 2] == selector[1]
                    && code[i + 3] == selector[2] && code[i + 4] == selector[3]
            ) return true;
        }
        return false;
    }

    function _balance(address asset) internal view returns (uint256) {
        return asset == address(0) ? vault.balance : IAnyToken(asset).balanceOf(vault);
    }

    function _credit(address asset) internal view returns (uint256) {
        return asset == address(0) ? ESCROW.balanceOf(vault) : ESCROW.balanceOfToken(vault, asset);
    }

    function _becomeRecipient() internal {
        vm.prank(creator);
        PONS.transferCreatorFeeRecipient(token, vault);
        assertEq(PONS.getLaunchedToken(token).creatorFeeRecipient, vault, "the vault is the recipient");
    }

    /// @dev The preset: claim(), claimToken(launch token) and, for an ERC-20 quote, claimToken(quote token).
    function _presetSpecs() internal view returns (CallSpec[] memory specs) {
        specs = new CallSpec[](pair == address(0) ? 2 : 3);
        specs[0].target = address(ESCROW);
        specs[0].selector = ESCROW.claim.selector;
        for (uint256 i = 1; i < specs.length; ++i) {
            specs[i].target = address(ESCROW);
            specs[i].selector = ESCROW.claimToken.selector;
            specs[i].words = 1;
            specs[i].args = new ArgRule[](1);
            specs[i].args[0] = ArgRule(0, Check.Equal, bytes32(uint256(uint160(i == 1 ? token : pair))));
        }
    }

    function _keeperSetUp() internal returns (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) {
        CallSpec[] memory specs = _presetSpecs();
        adapter = MortiseCallAdapterV2(adapters.create(specs, new address[](0), bytes32("pons claim keeper")));
        bytes32 terms = keccak256(abi.encode(address(leases), address(gate), vault, keeper, uint256(1), STEP, AHEAD));
        bytes32 link = keccak256("pons any launch chain");
        bytes32 first;
        for (uint256 i = 1; i <= LINKS; ++i) {
            if (i == LINKS) first = link;
            link = keccak256(abi.encode(keccak256("mortise/lease/renew/v1"), block.chainid, terms, bytes32(0), link));
        }
        lease = MortiseAgentLeaseV2(leases.create(vault, keeper, 1, STEP, AHEAD, link, 0));

        Execution[] memory s = new Execution[](2 + specs.length);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (address(lease), type(uint64).max)));
        s[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(adapter), true))
        );
        for (uint256 i; i < specs.length; ++i) {
            s[2 + i] = Execution(
                address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(i), true))
            );
        }
        _rootBoth(_batch(s));
        bytes32[] memory links = new bytes32[](1);
        links[0] = first;
        lease.renew(links);
    }

    function _traderSetUp() internal {
        Execution[] memory s = new Execution[](7);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (trader, type(uint64).max)));
        s[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (trader, address(v4), true)));
        s[2] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(v4), keccak256(abi.encode(key)), true))
        );
        s[3] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (trader, pair, type(uint128).max, 1 days)));
        s[4] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (trader, token, type(uint128).max, 1 days)));
        s[5] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (pair, token, 1)));
        s[6] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (token, pair, 1)));
        _rootBoth(_batch(s));
    }

    function _step(uint256 spec, bytes memory args) internal pure returns (Step[] memory s) {
        s = new Step[](1);
        s[0] = Step(spec, 0, args);
    }

    function _act(MortiseAgentLeaseV2 lease, address adapter, Step[] memory steps) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, abi.encode(steps));
        vm.prank(keeper);
        lease.execute(actions);
    }

    function _actReverts(MortiseAgentLeaseV2 lease, address adapter, Step[] memory steps, bytes memory reason)
        internal
    {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, abi.encode(steps));
        vm.prank(keeper);
        vm.expectRevert(reason);
        lease.execute(actions);
    }

    /// @dev Spends amountIn of `input` (the quote asset or the launch token) in the launch's pool.
    function _swap(address input, uint128 amountIn) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v4), abi.encode(key, input == key.currency0, amountIn, uint128(0)));
        vm.prank(trader);
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                                  TESTS
    //////////////////////////////////////////////////////////////*/

    function test_AnyLaunch_IsLiveWithAnEoaRecipient() public view {
        Launch memory l = PONS.getLaunchedToken(token);
        assertEq(creator.code.length, 0, "the creator fee recipient is an EOA");
        assertGt(hook.code.length, 0, "the launch has a hook");
        (uint160 sqrtPrice, uint128 liquidity) = _poolLiquidity();
        assertGt(sqrtPrice, 0, "the pool is initialized");
        assertGt(liquidity, 0, "the pool has liquidity in range");
        console2.log("launch", token);
        console2.log("quote token (0 = ETH)", pair);
        console2.log("creator fee recipient", creator);
        console2.log("hook", hook);
        console2.log("pool fee", l.poolFee);
        console2.log("buyback enabled", l.buybackEnabled);
        // Recorded for the buyback-and-burn option, not asserted.
        console2.log("burn(uint256) in the launch token", _dispatches(token, bytes4(0x42966c68)));
    }

    function test_AnyLaunch_EoaCreatorMakesTheVaultTheRecipient() public {
        uint256 ethCredit = ESCROW.balanceOf(creator);
        _becomeRecipient();
        assertEq(ESCROW.balanceOf(creator), ethCredit, "earlier credits stay with the creator");
        assertEq(ESCROW.balanceOf(vault), 0, "nothing credited to the vault yet");
    }

    /// @notice Real trades through the live v4 adapter, a real sweep by the Pons operator, and the keeper's claims.
    /// The sweep also carries fees other traders left pending before the fork block. Which assets the sweep credits
    /// depends on the launch, so every credited asset is claimed and measured.
    function test_AnyLaunch_TradesSweepAndKeeperClaims() public {
        _becomeRecipient();
        _traderSetUp();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();

        uint128 amountIn = pair == address(0) ? 0.05 ether : uint128(10 ** IAnyToken(pair).decimals() / 20);
        if (pair != address(0)) deal(pair, vault, amountIn);
        uint256 routerEth = UNIVERSAL_ROUTER.balance;
        uint256 quoteBefore = _balance(pair);
        _swap(pair, amountIn);
        uint256 bought = _balance(token);
        assertGt(bought, 0, "bought the launch token through its hooked pool");
        assertLe(quoteBefore - _balance(pair), amountIn, "spent at most the input");
        _swap(token, uint128(bought));
        assertEq(_balance(token), 0, "sold everything");
        assertEq(UNIVERSAL_ROUTER.balance, routerEth, "no ETH left in the router");

        uint256 eth0 = _credit(address(0));
        uint256 tok0 = _credit(token);
        uint256 pair0 = pair == address(0) ? 0 : _credit(pair);
        vm.prank(IHook(hook).feeSweepOperator());
        IHook(hook).sweepPoolFees(keccak256(abi.encode(key)), 0);
        uint256 ethCredit = _credit(address(0)) - eth0;
        uint256 tokCredit = _credit(token) - tok0;
        uint256 pairCredit = pair == address(0) ? 0 : _credit(pair) - pair0;
        emit log_named_uint("ETH credited to the vault by the sweep (wei)", ethCredit);
        emit log_named_uint("launch token credited (raw)", tokCredit);
        emit log_named_uint("quote token credited (raw)", pairCredit);
        assertGt(ethCredit + tokCredit + pairCredit, 0, "the sweep credited the vault");

        if (ethCredit != 0) {
            uint256 v = vault.balance;
            _act(lease, address(adapter), _step(0, ""));
            assertEq(vault.balance - v, ethCredit, "claim() paid the whole ETH credit");
        }
        if (tokCredit != 0) {
            uint256 t = _balance(token);
            _act(lease, address(adapter), _step(1, abi.encode(token)));
            assertEq(_balance(token) - t, tokCredit, "claimToken paid the whole launch token credit");
        }
        if (pairCredit != 0) {
            uint256 q = _balance(pair);
            _act(lease, address(adapter), _step(2, abi.encode(pair)));
            assertEq(_balance(pair) - q, pairCredit, "claimToken paid the whole quote token credit");
        }
        assertEq(_credit(address(0)) + _credit(token) + (pair == address(0) ? 0 : _credit(pair)), 0, "all claimed");
    }

    /// @notice Known credits in every asset the preset lists (ETH through the hook's own call, tokens through
    /// creditToken), so every listed claim runs whatever the sweep credits.
    function test_AnyLaunch_KeeperClaimsEveryListedAsset() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        vm.deal(hook, hook.balance + 1 ether);
        vm.prank(hook);
        ESCROW.credit{value: 1 ether}(vault);
        address giver = makeAddr("giver");
        uint256 nTokens = pair == address(0) ? 1 : 2;
        for (uint256 i; i < nTokens; ++i) {
            address asset = i == 0 ? token : pair;
            uint256 amount = 10 ** IAnyToken(asset).decimals();
            deal(asset, giver, amount);
            vm.startPrank(giver);
            (bool ok,) = asset.call(abi.encodeWithSignature("approve(address,uint256)", address(ESCROW), amount));
            assertTrue(ok, "approve");
            ESCROW.creditToken(vault, asset, amount);
            vm.stopPrank();
        }

        uint256 v = vault.balance;
        _act(lease, address(adapter), _step(0, ""));
        assertEq(vault.balance - v, 1 ether, "claim() paid the ETH credit");
        for (uint256 i; i < nTokens; ++i) {
            address asset = i == 0 ? token : pair;
            uint256 b = _balance(asset);
            _act(lease, address(adapter), _step(1 + i, abi.encode(asset)));
            assertEq(_balance(asset) - b, 10 ** IAnyToken(asset).decimals(), "claimToken paid the credit");
            assertEq(_credit(asset), 0);
        }
        assertEq(_credit(address(0)), 0);
    }

    /// @notice The keeper can only claim the listed assets; the recipient handover is refused.
    function test_AnyLaunch_KeeperOnlyClaims() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        uint256 n = adapter.specCount();
        assertEq(n, pair == address(0) ? 2 : 3, "claim and the claimToken calls only");
        _actReverts(
            lease,
            address(adapter),
            _step(1, abi.encode(makeAddr("junk"))),
            abi.encodeWithSelector(MortiseCallAdapterV2.ArgNotAllowed.selector, 1, 0)
        );
        _actReverts(
            lease, address(adapter), _step(n, ""), abi.encodeWithSelector(MortiseCallAdapterV2.UnknownSpec.selector, n)
        );
        CallSpec[] memory handover = new CallSpec[](1);
        handover[0].target = address(PONS);
        handover[0].selector = PONS.transferCreatorFeeRecipient.selector;
        handover[0].words = 2;
        address made = adapters.create(handover, new address[](0), bytes32("not a preset"));
        _actReverts(
            lease,
            made,
            _step(0, abi.encode(token, keeper)),
            abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, made)
        );
        assertEq(PONS.getLaunchedToken(token).creatorFeeRecipient, vault, "still the vault");
    }

    /// @notice The former recipient is refused with the factory's error; the root holds the Pons controls.
    function test_AnyLaunch_RootKeepsThePonsControls() public {
        _becomeRecipient();
        address next = makeAddr("next");
        vm.prank(creator);
        vm.expectRevert(abi.encodePacked(NOT_RECIPIENT));
        PONS.transferCreatorFeeRecipient(token, next);

        bool buyback = PONS.getLaunchedToken(token).buybackEnabled;
        _rootCall(address(PONS), abi.encodeCall(IFactory.setBuybackEnabled, (token, !buyback)));
        assertEq(PONS.getLaunchedToken(token).buybackEnabled, !buyback, "the root switched Pons buyback");
        _rootCall(address(PONS), abi.encodeCall(IFactory.setBuybackEnabled, (token, buyback)));
        assertEq(PONS.getLaunchedToken(token).buybackEnabled, buyback, "the root switched it back");
        _rootCall(address(PONS), abi.encodeCall(PONS.transferCreatorFeeRecipient, (token, next)));
        assertEq(PONS.getLaunchedToken(token).creatorFeeRecipient, next, "the root moved the recipient");
    }
}
