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

interface IToken {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
}

/// @notice A Mortise vault as the creator fee recipient of a Pons v3 launch, on a Robinhood Chain fork, with only
/// live contracts: the Pons factory, meme hook and fee escrow, and Mortise's Gate, Lock v2 vault factory, Uniswap v4
/// adapter, call adapter factory and lease factory. The launch is MORTISE, the Pons v3 launch whose pool key is known.
contract MortisePonsCreatorVaultTest is QuantumLockV2Base {
    IEscrow internal constant ESCROW = IEscrow(0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C);
    IFactory internal constant PONS = IFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    address internal constant HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
    address internal constant SWEEP_RELAY = 0x6a01D2e83C153e098AeF56814240393bb689Ca13;
    address internal constant TOKEN = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address internal constant ETH = address(0);
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    // Safe7579 ExecutionFailed(): how a call inside the vault's batch reverts back to the Gate.
    bytes4 internal constant EXECUTION_FAILED = 0xacfdb444;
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
    address internal creator;
    uint256 internal nextLeaf;
    bytes32[] internal leaseValues;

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
        assertEq(v4.GATE(), address(gate), "the live v4 adapter answers to the live Gate");
        assertFalse(adapters.isReserved(address(ESCROW)), "the escrow is not reserved");
        assertFalse(adapters.isReserved(address(PONS)), "the Pons factory is not reserved");

        (root, rootPk) = makeAddrAndKey("root");
        keeper = makeAddr("keeper");
        trader = makeAddr("trader");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", SLH_KEY), uint256(keccak256("pons creator vault")));
        vm.deal(vault, 10 ether);
        assertTrue(MortiseQuantumCheckV2(_live("lockV2Check")).isLocked(vault), "born locked");
        creator = PONS.getLaunchedToken(TOKEN).creatorFeeRecipient;
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    /// @dev handleOps does not revert when the operation's call fails, so success is read from UserOperationEvent.
    function _rootBoth(bytes memory callData) internal returns (uint256 gasCost) {
        vm.recordLogs();
        _rootRunsWith(vault, callData, "owner", nextLeaf / 1024, nextLeaf % 1024, SLH_KEY, "");
        ++nextLeaf;
        gasCost = _actualGasCost();
    }

    function _rootCall(address target, bytes memory data) internal returns (uint256) {
        return _rootBoth(_single(target, data));
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey(ETH, TOKEN, 0, 200, HOOK);
    }

    function _poolId() internal pure returns (bytes32) {
        return keccak256(abi.encode(_key()));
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

    function _becomeRecipient() internal {
        vm.prank(creator);
        PONS.transferCreatorFeeRecipient(TOKEN, vault);
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, vault, "the vault is the recipient");
    }

    /// @dev The preset: claim() and claimToken(TOKEN), nothing else.
    function _presetSpecs() internal pure returns (CallSpec[] memory specs) {
        specs = new CallSpec[](2);
        specs[0].target = address(ESCROW);
        specs[0].selector = ESCROW.claim.selector;
        specs[1].target = address(ESCROW);
        specs[1].selector = ESCROW.claimToken.selector;
        specs[1].words = 1;
        specs[1].args = new ArgRule[](1);
        specs[1].args[0] = ArgRule(0, Check.Equal, bytes32(uint256(uint160(TOKEN))));
    }

    function _chain(uint256 number, bytes32 seed) internal view returns (bytes32 anchor, bytes32[] memory values) {
        bytes32 terms = keccak256(abi.encode(address(leases), address(gate), vault, keeper, number, STEP, AHEAD));
        bytes32[] memory forward = new bytes32[](LINKS + 1);
        forward[0] = seed;
        for (uint256 i = 1; i <= LINKS; ++i) {
            forward[i] = keccak256(
                abi.encode(keccak256("mortise/lease/renew/v1"), block.chainid, terms, bytes32(0), forward[i - 1])
            );
        }
        anchor = forward[LINKS];
        values = new bytes32[](LINKS);
        for (uint256 i; i < LINKS; ++i) {
            values[i] = forward[LINKS - 1 - i];
        }
    }

    /// @dev The claim keeper: a lease for the keeper on the preset adapter, both functions turned on, no caps.
    function _keeperSetUp() internal returns (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) {
        adapter = MortiseCallAdapterV2(adapters.create(_presetSpecs(), new address[](0), bytes32("pons claim keeper")));
        assertTrue(adapters.isAdapter(address(adapter)));
        (bytes32 anchor, bytes32[] memory values) = _chain(1, keccak256("pons claim keeper chain"));
        lease = MortiseAgentLeaseV2(leases.create(vault, keeper, 1, STEP, AHEAD, anchor, 0));
        leaseValues = values;

        Execution[] memory s = new Execution[](4);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (address(lease), type(uint64).max)));
        s[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (address(lease), address(adapter), true))
        );
        s[2] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(0), true))
        );
        s[3] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), adapter.marketOf(1), true))
        );
        _rootBoth(_batch(s));
        lease.renew(_oneLink(values[0]));
    }

    /// @dev A trading agent of the vault on the live v4 adapter, for the MORTISE pool only.
    function _traderSetUp() internal {
        Execution[] memory s = new Execution[](7);
        s[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (trader, type(uint64).max)));
        s[1] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (trader, address(v4), true)));
        s[2] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(v4), keccak256(abi.encode(_key())), true))
        );
        s[3] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (trader, ETH, uint128(1 ether), 1 days)));
        s[4] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setCap, (trader, TOKEN, type(uint128).max, 1 days)));
        s[5] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (ETH, TOKEN, 1)));
        s[6] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMinRate, (TOKEN, ETH, 1)));
        _rootBoth(_batch(s));
    }

    function _oneLink(bytes32 a) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](1);
        l[0] = a;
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

    function _swap(bool buy, uint128 amountIn) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(v4), abi.encode(_key(), buy, amountIn, uint128(0)));
        vm.prank(trader);
        gate.execute(vault, actions);
    }

    /*//////////////////////////////////////////////////////////////
                         THE LIVE CONTRACTS USED
    //////////////////////////////////////////////////////////////*/

    function test_LivePonsContractsAreWhatTheModuleUses() public view {
        Launch memory l = PONS.getLaunchedToken(TOKEN);
        assertTrue(l.exists);
        assertEq(l.pairToken, ETH, "native ETH quote");
        assertEq(l.poolFee, 0);
        assertEq(l.tickSpacing, 200);
        assertEq(PONS.hookOf(TOKEN), HOOK);
        assertEq(IHook(HOOK).feeSweepOperator(), SWEEP_RELAY);
        (bool ok, bytes memory ret) = address(PONS).staticcall(abi.encodeWithSignature("feeEscrow()"));
        assertTrue(ok);
        assertEq(abi.decode(ret, (address)), address(ESCROW), "the factory's escrow");
        // The escrow and the hook are not proxies: the code read here is the code that runs.
        assertEq(vm.load(address(ESCROW), 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc), 0);
        assertEq(vm.load(HOOK, 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc), 0);
        assertTrue(_dispatches(address(ESCROW), ESCROW.claim.selector), "claim()");
        assertTrue(_dispatches(address(ESCROW), ESCROW.claimToken.selector), "claimToken(address)");
        assertTrue(_dispatches(address(ESCROW), ESCROW.balanceOf.selector), "balanceOf(address)");
        assertTrue(_dispatches(address(ESCROW), ESCROW.balanceOfToken.selector), "balanceOfToken(address,address)");
        console2.log("current creator fee recipient", creator);
        console2.log("factory owner", PONS.owner());
    }

    /*//////////////////////////////////////////////////////////////
                          THE VAULT AS RECIPIENT
    //////////////////////////////////////////////////////////////*/

    function test_CreatorMakesTheVaultTheRecipient() public {
        uint256 oldCredit = ESCROW.balanceOf(creator);
        _becomeRecipient();
        assertEq(ESCROW.balanceOf(creator), oldCredit, "fees credited before the switch stay with the old recipient");
        assertEq(ESCROW.balanceOf(vault), 0, "nothing credited to the vault yet");
    }

    /// @notice The whole loop with real trades: the vault's agent buys and sells MORTISE in its Pons v3 pool through
    /// the live v4 adapter, the Pons operator sweeps the pool, the escrow credits the vault, and the keeper claims.
    /// The sweep also carries fees other traders left pending before the fork block.
    function test_RealTradesSweepAndKeeperClaim() public {
        _becomeRecipient();
        _traderSetUp();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();

        uint256 ethBefore = vault.balance;
        uint256 routerBefore = UNIVERSAL_ROUTER.balance;
        _swap(true, 0.2 ether);
        uint256 bought = IToken(TOKEN).balanceOf(vault);
        assertGt(bought, 0, "bought MORTISE through the hooked pool");
        assertLe(ethBefore - vault.balance, 0.2 ether, "spent at most the input");
        _swap(false, uint128(bought));
        assertEq(IToken(TOKEN).balanceOf(vault), 0, "sold everything");
        assertEq(IToken(TOKEN).allowance(vault, PERMIT2), 0, "no allowance left to Permit2");
        assertEq(UNIVERSAL_ROUTER.balance, routerBefore, "nothing left in the router");

        uint256 eth0 = ESCROW.balanceOf(vault);
        uint256 tok0 = ESCROW.balanceOfToken(vault, TOKEN);
        vm.prank(SWEEP_RELAY);
        IHook(HOOK).sweepPoolFees(_poolId(), 0);
        uint256 ethCredit = ESCROW.balanceOf(vault) - eth0;
        uint256 tokCredit = ESCROW.balanceOfToken(vault, TOKEN) - tok0;
        emit log_named_uint("ETH credited to the vault by the sweep (wei)", ethCredit);
        emit log_named_uint("MORTISE credited to the vault by the sweep (raw)", tokCredit);
        assertGt(ethCredit, 0, "the sweep credited the vault ETH");

        uint256 v = vault.balance;
        _act(lease, address(adapter), _step(0, ""));
        assertEq(vault.balance - v, ethCredit, "claim() paid the vault its whole ETH credit");
        assertEq(ESCROW.balanceOf(vault), 0);
        // A MORTISE credit from the sweep, if any; the token claim is proven in the next test.
        if (tokCredit != 0) {
            uint256 t = IToken(TOKEN).balanceOf(vault);
            _act(lease, address(adapter), _step(1, abi.encode(TOKEN)));
            assertEq(IToken(TOKEN).balanceOf(vault) - t, tokCredit, "claimToken paid the vault its MORTISE credit");
            assertEq(ESCROW.balanceOfToken(vault, TOKEN), 0);
        }
    }

    /// @notice A known ETH credit through the hook's own call, and a token credit through creditToken, so both
    /// claims are exercised whatever the sweep above credits.
    function test_KeeperClaimsEthAndTheLaunchTokenOnly() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        vm.deal(HOOK, HOOK.balance + 1 ether);
        vm.prank(HOOK);
        ESCROW.credit{value: 1 ether}(vault);
        address giver = makeAddr("giver");
        deal(TOKEN, giver, 500 ether);
        vm.startPrank(giver);
        IToken(TOKEN).approve(address(ESCROW), 500 ether);
        ESCROW.creditToken(vault, TOKEN, 500 ether);
        vm.stopPrank();

        uint256 v = vault.balance;
        uint256 t = IToken(TOKEN).balanceOf(vault);
        _act(lease, address(adapter), _step(0, ""));
        assertEq(vault.balance - v, 1 ether, "ETH claimed to the vault");
        _act(lease, address(adapter), _step(1, abi.encode(TOKEN)));
        assertEq(IToken(TOKEN).balanceOf(vault) - t, 500 ether, "MORTISE claimed to the vault");

        // Another token, and a function the preset does not list, are refused.
        _actReverts(
            lease,
            address(adapter),
            _step(1, abi.encode(makeAddr("junk"))),
            abi.encodeWithSelector(MortiseCallAdapterV2.ArgNotAllowed.selector, 1, 0)
        );
        _actReverts(
            lease, address(adapter), _step(2, ""), abi.encodeWithSelector(MortiseCallAdapterV2.UnknownSpec.selector, 2)
        );
        // The escrow refuses a claim of zero, so the keeper reads balanceOf first.
        assertEq(ESCROW.balanceOf(vault), 0, "nothing left to claim");
        _actReverts(lease, address(adapter), _step(0, ""), abi.encodeWithSelector(EXECUTION_FAILED));
    }

    /// @notice The keeper can only claim: it cannot hand the recipient role over or reach any other adapter.
    /// The handover is not on the adapter's refused list, so the preset is what keeps it off the keeper's path.
    function test_KeeperCannotMoveTheRecipient() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        assertEq(adapter.specCount(), 2, "claim and claimToken only");
        assertFalse(gate.canUse(vault, address(lease), address(v4)), "no trading adapter");

        Action[] memory direct = new Action[](1);
        direct[0] = Action(address(v4), abi.encode(_key(), true, uint128(0.01 ether), uint128(0)));
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, address(v4)));
        lease.execute(direct);

        CallSpec[] memory handover = new CallSpec[](1);
        handover[0].target = address(PONS);
        handover[0].selector = PONS.transferCreatorFeeRecipient.selector;
        handover[0].words = 2;
        address made = adapters.create(handover, new address[](0), bytes32("not a preset"));
        assertTrue(adapters.isAdapter(made), "an instance listing the handover can be made");
        // The root never gave the lease that adapter, so the handover through it is refused.
        _actReverts(
            lease,
            made,
            _step(0, abi.encode(TOKEN, keeper)),
            abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, made)
        );
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, vault, "still the vault");
    }

    /// @notice The Pons controls of the recipient sit behind the vault's post-quantum root.
    function test_RootKeepsThePonsControls() public {
        _becomeRecipient();
        address next = makeAddr("next");
        // The old recipient is refused with the factory's error 0xb9f93944, read on this fork.
        vm.prank(creator);
        vm.expectRevert(abi.encodePacked(bytes4(0xb9f93944)));
        PONS.transferCreatorFeeRecipient(TOKEN, next);
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, vault, "still the vault");

        assertFalse(PONS.getLaunchedToken(TOKEN).buybackEnabled, "buyback off before");
        _rootCall(address(PONS), abi.encodeCall(IFactory.setBuybackEnabled, (TOKEN, true)));
        assertTrue(PONS.getLaunchedToken(TOKEN).buybackEnabled, "the root turned Pons buyback on");
        _rootCall(address(PONS), abi.encodeCall(IFactory.setBuybackEnabled, (TOKEN, false)));
        assertFalse(PONS.getLaunchedToken(TOKEN).buybackEnabled, "the root turned it off again");
        _rootCall(address(PONS), abi.encodeCall(PONS.transferCreatorFeeRecipient, (TOKEN, next)));
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, next, "the root moved the recipient");
    }

    /// @notice Recorded as a trust assumption: the Pons owner can redirect the recipient; credits already in the
    /// escrow stay the vault's.
    function test_PonsOwnerCanRedirectTheRecipient() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        vm.deal(HOOK, HOOK.balance + 1 ether);
        vm.prank(HOOK);
        ESCROW.credit{value: 1 ether}(vault);
        emit log_named_uint("creatorFeeRedirectDelay", PONS.creatorFeeRedirectDelay());
        vm.prank(PONS.owner());
        PONS.setCreatorFeeRecipient(TOKEN, makeAddr("other"));
        assertEq(PONS.getLaunchedToken(TOKEN).creatorFeeRecipient, makeAddr("other"));
        uint256 v = vault.balance;
        _act(lease, address(adapter), _step(0, ""));
        assertEq(vault.balance - v, 1 ether, "the credit stays claimable by the vault");
    }

    /// @notice The keeper stops when its lease runs out or the root removes it; the root can always claim itself.
    function test_KeeperStopsAndTheRootStillClaims() public {
        _becomeRecipient();
        (MortiseCallAdapterV2 adapter, MortiseAgentLeaseV2 lease) = _keeperSetUp();
        vm.deal(HOOK, HOOK.balance + 2 ether);
        vm.startPrank(HOOK);
        ESCROW.credit{value: 1 ether}(vault);
        vm.stopPrank();
        uint64 until = lease.leaseUntil();
        vm.warp(until);
        _actReverts(
            lease,
            address(adapter),
            _step(0, ""),
            abi.encodeWithSelector(MortiseAgentLeaseV2.LeaseExpired.selector, until)
        );
        _rootCall(address(gate), abi.encodeCall(MortiseGate.setAgent, (address(lease), uint64(0))));
        lease.renew(_oneLink(leaseValues[1]));
        _actReverts(
            lease, address(adapter), _step(0, ""), abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(lease))
        );
        // The vault pays its root operation's gas through the EntryPoint, so its ETH plus its EntryPoint
        // deposit rises by the claim less the operation's actual gas cost.
        uint256 before = vault.balance + ENTRY_POINT.balanceOf(vault);
        uint256 gasCost = _rootCall(address(ESCROW), abi.encodeWithSelector(ESCROW.claim.selector));
        assertEq(ESCROW.balanceOf(vault), 0, "the root claimed the whole credit");
        assertEq(vault.balance + ENTRY_POINT.balanceOf(vault) + gasCost - before, 1 ether, "the root claimed 1 ETH");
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
}
