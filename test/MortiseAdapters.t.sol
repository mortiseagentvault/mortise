// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IMorpho, MarketParams, Id} from "morpho-blue/interfaces/IMorpho.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate, IPermit2Allowance} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MorphoBlueAdapter} from "../src/adapters/MorphoBlueAdapter.sol";
import {UniswapV4Adapter, PoolKey} from "../src/adapters/UniswapV4Adapter.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

/// @notice The Gate with both adapters against real Uniswap v4 pools and a real Morpho Blue market on a
/// Robinhood Chain fork. The pools and the market were picked from chain data at FORK_BLOCK.
contract MortiseAdaptersForkTest is Test {
    uint256 internal constant FORK_BLOCK = 125574635;
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant USDE = 0x5d3a1Ff2b6BAb83b63cd9AD0787074081a52ef34;

    // Hookless ETH/USDG pool (fee 0.05%) and USDe/USDG pool (fee 0.01%).
    bytes32 internal constant ETH_POOL_ID = 0x387bf619da4d3fb62bb276482693dba1b9b3520f573cabdfe033384a24125982;
    bytes32 internal constant USDE_POOL_ID = 0xa5f23cae4e5c3388c5a8a6b08a83f53e56df8f1a63757e606b362994b68a2361;
    // ETH/USDG pool with a hook, never allowed by the vault in these tests.
    bytes32 internal constant HOOKED_POOL_ID = 0xa791e5169faf703c0b63fd9552c33ec1128a773a00f5dc33a640da62a022cd35;
    // Morpho Blue market lending USDG against USDe (LLTV 91.5%), the largest USDG market at FORK_BLOCK.
    bytes32 internal constant MARKET_ID = 0xc845da65a020ddca5f132efa8fea79676d8edfdea504226a4c01e7a9e34cddd6;

    // Floors: at least 1500 USDG per ETH, and at least 0.99 USDe per USDG (rates per 1e18 raw units in).
    uint256 internal constant ETH_USDG_RATE = 1500e6;
    uint256 internal constant USDG_USDE_RATE = 0.99e30;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    MorphoBlueAdapter internal morpho;
    UniswapV4Adapter internal uniswap;
    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), FORK_BLOCK);
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }
        assertGt(SAFE7579.code.length, 0, "Safe7579 not at its canonical address");

        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        morpho = new MorphoBlueAdapter();
        uniswap = new UniswapV4Adapter(address(gate));
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");
        vault = factory.createVault(abi.encode(MortiseRootValidator.KeyType.Ecdsa, root, bytes32(0), bytes32(0)), 1);
        vm.deal(vault, 2 ether);

        assertEq(keccak256(abi.encode(_ethPool())), ETH_POOL_ID, "ETH pool key");
        assertEq(keccak256(abi.encode(_usdePool())), USDE_POOL_ID, "USDe pool key");
        assertEq(keccak256(abi.encode(_market())), MARKET_ID, "market params");

        Execution[] memory settings = new Execution[](10);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, true)));
        settings[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(uniswap), true)));
        settings[2] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(morpho), true)));
        settings[3] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(uniswap), ETH_POOL_ID, true)));
        settings[4] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(uniswap), USDE_POOL_ID, true)));
        settings[5] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(morpho), MARKET_ID, true)));
        settings[6] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 1 ether, 1 days)));
        settings[7] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1000e6, 1 days)));
        settings[8] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, ETH_USDG_RATE)));
        settings[9] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, USDG_USDE_RATE)));
        _rootBatch(settings);

        // EntryPoint does not revert when the batch fails, so check that the settings landed.
        assertTrue(gate.isAgent(vault, agent), "agent");
        assertTrue(gate.isMarket(vault, address(morpho), MARKET_ID), "market");
        assertEq(gate.minRate(vault, USDG, USDE), USDG_USDE_RATE, "min rate");
        assertEq(gate.cap(vault, agent, USDG).limit, 1000e6, "cap");
    }

    function test_SwapEthToUsdgThenUsdgToUsde() public {
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        uint256 ethBefore = vault.balance;
        uint256 routerEthBefore = UNIVERSAL_ROUTER.balance;
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        uint256 usdgOut = IERC20(USDG).balanceOf(vault) - usdgBefore;
        assertEq(ethBefore - vault.balance, 0.1 ether, "ETH spent");
        assertGe(usdgOut, 150e6, "at least the ETH floor");
        assertEq(gate.cap(vault, agent, ETH).used, 0.1 ether, "ETH cap charged");
        assertEq(UNIVERSAL_ROUTER.balance, routerEthBefore, "no ETH left in the router");

        uint256 usdeBefore = IERC20(USDE).balanceOf(vault);
        _run(address(uniswap), abi.encode(_usdePool(), false, uint128(100e6), uint128(0)));
        assertGe(IERC20(USDE).balanceOf(vault) - usdeBefore, 99e18, "at least the USDe floor");
        assertEq(gate.cap(vault, agent, USDG).used, 100e6, "USDG cap charged");
        assertEq(IERC20(USDG).allowance(vault, PERMIT2), 0, "token allowance to Permit2");
        assertEq(IPermit2Allowance(PERMIT2).allowance(vault, USDG, UNIVERSAL_ROUTER).amount, 0, "Permit2 allowance");
    }

    function test_MorphoSupplyAndWithdraw() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);

        _run(address(morpho), abi.encode(MorphoBlueAdapter.Op.Supply, _market(), uint256(40e6), uint256(0)));
        assertEq(usdgBefore - IERC20(USDG).balanceOf(vault), 40e6, "supplied");
        assertEq(gate.cap(vault, agent, USDG).used, 40e6, "supply charged to the cap");
        assertEq(IERC20(USDG).allowance(vault, MORPHO), 0, "allowance to Morpho");
        uint256 shares = IMorpho(MORPHO).position(Id.wrap(MARKET_ID), vault).supplyShares;
        assertGt(shares, 0, "the vault owns the supply position");

        _run(address(morpho), abi.encode(MorphoBlueAdapter.Op.Withdraw, _market(), uint256(0), shares));
        assertEq(IMorpho(MORPHO).position(Id.wrap(MARKET_ID), vault).supplyShares, 0, "position closed");
        assertGe(IERC20(USDG).balanceOf(vault), usdgBefore - 2, "the vault received the assets back");
    }

    function test_RevertWhen_CapExceeded() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 50e6, 1 days)));
        _rootBatch(settings);

        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 100e6, 50e6));
        _runExpectingRevert(address(uniswap), abi.encode(_usdePool(), false, uint128(100e6), uint128(0)));
    }

    function test_RevertWhen_PoolBelowFloor() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, USDE, 1.1e30)));
        _rootBatch(settings);

        // The adapter raises amountOutMinimum to the floor, so the router itself refuses the swap.
        vm.expectRevert();
        _runExpectingRevert(address(uniswap), abi.encode(_usdePool(), false, uint128(100e6), uint128(0)));
    }

    function test_RevertWhen_NoFloorForPair() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        // USDG back to ETH: the vault never set a floor for this direction.
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NoMinRate.selector, USDG, ETH));
        _runExpectingRevert(address(uniswap), abi.encode(_ethPool(), false, uint128(1e6), uint128(0)));
    }

    function test_RevertWhen_PoolNotAllowed() public {
        PoolKey memory hooked = PoolKey({
            currency0: ETH,
            currency1: USDG,
            fee: 8388608,
            tickSpacing: 1,
            hooks: 0x987E330F00B79864a07FE81dFaC344D0078ABCC0
        });
        assertEq(keccak256(abi.encode(hooked)), HOOKED_POOL_ID, "hooked pool key");
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MarketNotAllowed.selector, address(uniswap), HOOKED_POOL_ID));
        _runExpectingRevert(address(uniswap), abi.encode(hooked, true, uint128(0.01 ether), uint128(0)));
    }

    function test_RevertWhen_AgentRevokedOrUnknown() public {
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, false)));
        _rootBatch(settings);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, agent));
        _runExpectingRevert(address(uniswap), abi.encode(_ethPool(), true, uint128(0.01 ether), uint128(0)));

        address stranger = makeAddr("stranger");
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(uniswap), abi.encode(_ethPool(), true, uint128(0.01 ether), uint128(0)));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, stranger));
        vm.prank(stranger);
        gate.execute(vault, actions);
    }

    function test_RevertWhen_AdapterNotAllowed() public {
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(morpho), false)));
        _rootBatch(settings);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AdapterNotAllowed.selector, address(morpho)));
        _runExpectingRevert(
            address(morpho), abi.encode(MorphoBlueAdapter.Op.Supply, _market(), uint256(1e6), uint256(0))
        );
    }

    function test_RootWithdrawsWithoutTheGate() public {
        _run(address(uniswap), abi.encode(_ethPool(), true, uint128(0.1 ether), uint128(0)));
        uint256 balance = IERC20(USDG).balanceOf(vault);
        Execution[] memory exits = new Execution[](1);
        exits[0] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (root, balance)));
        _rootBatch(exits);
        assertEq(IERC20(USDG).balanceOf(root), balance, "root took the funds out");
        assertEq(IERC20(USDG).balanceOf(vault), 0, "vault emptied");
    }

    function _ethPool() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: ETH, currency1: USDG, fee: 500, tickSpacing: 10, hooks: address(0)});
    }

    function _usdePool() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: USDE, currency1: USDG, fee: 100, tickSpacing: 1, hooks: address(0)});
    }

    function _market() internal pure returns (MarketParams memory) {
        return MarketParams({
            loanToken: USDG,
            collateralToken: USDE,
            oracle: 0xE64849bd4AD03DfaBbe02bb521de19997a19055f,
            irm: 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1,
            lltv: 0.915e18
        });
    }

    function _gateCall(bytes memory data) internal view returns (Execution memory) {
        return Execution(address(gate), 0, data);
    }

    function _run(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        bytes[][] memory results = gate.execute(vault, actions);
        assertEq(results.length, 1, "one action ran");
    }

    function _runExpectingRevert(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        gate.execute(vault, actions);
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
