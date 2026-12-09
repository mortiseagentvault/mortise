// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {MortiseFeeSplitter} from "../src/MortiseFeeSplitter.sol";
import {MortiseBuybackBurner} from "../src/MortiseBuybackBurner.sol";
import {PoolKeyV4} from "../src/interfaces/IPoolManagerV4.sol";
import {MortiseDeploy} from "../script/MortiseDeploy.s.sol";

interface IToken {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IWethDeposit {
    function deposit() external payable;
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IPonsHook {
    function pendingFees(bytes32 poolId, address currency) external view returns (uint256);
    function pendingCreatorTax(bytes32 poolId, address currency) external view returns (uint256);
}

interface IQuantumCheck {
    function isLocked(address vault) external view returns (bool);
}

interface ILiveRouter {
    function owner() external view returns (address);
    function setFeeRecipient(address newRecipient) external;
    function depositETH(address vault) external payable;
    function valueOf(address token, uint256 amount) external view returns (uint256);
}

/// @notice The fee splitter and the buyback burner on a Robinhood Chain fork, against the live deposit router,
/// the Uniswap v4 PoolManager, the MORTISE pool with its Pons hook, and the ETH/USDG pool.
contract MortiseFeeBurnForkTest is Test {
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant ROUTER = 0x34f6Da2b9EE2e97d77b0320B05A1584804f4D89d;
    address internal constant MORTISE = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address internal constant PONS_HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
    bytes32 internal constant POOL_ID = 0xcd7db9ab5e638efaf78f5987772742c959f7f7ee78cd8244f6fe55cd68a4889d;
    address internal constant LAUNCH_WALLET = 0xf8C1Db674C8E436Ab9A496010E3B602f2eB5565b;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    // G3TEST: a Pons Gen3 token with no Chainlink feed, in a v4 pool with the same hook as MORTISE.
    address internal constant G3TEST = 0x5e99e2b96477812aC6c39fB988DE2478C623071e;
    bytes32 internal constant G3TEST_POOL_ID = 0xb2b9ab1c3fc57916d391062711167097e58ca7c4102fa85d7b54c06e68023dd6;
    // A live vault created by the quantum factory, so the Gate counts it as installed.
    address internal constant LIVE_VAULT = 0x63dE6BE34BffaE67d1b7CabAE5817Da3F9E74066;
    // The deployment's owner and research vault, as approved: the operator wallet and a born-locked vault.
    address internal constant FEE_OWNER = 0x3479aD05eA7f405859F0835ACba7016DeEEbBb64;
    // The owner now: the operator wallet handed both contracts over, in two steps, to a vault born on the first
    // lock, which handed them, in two steps, to this vault, born on Lock v2 with HSS and SLH-DSA.
    address internal constant ADMIN_VAULT = 0xf2c7a012FC08f1643B238D3B26FbE3EA7F5dA50C;
    address internal constant RESEARCH_VAULT = 0x3f24f8f94e051f329fCaaA8435C28232003a73bB;
    address internal constant QUANTUM_CHECK = 0x92d006B925556335FfF36A5169B254E8E8692941;
    address internal constant LOCK_V2_CHECK = 0x6bB2d82480dE43d9F84BD4a90a9bd7343e6f1Ae0;

    MortiseFeeSplitter internal splitter;
    MortiseBuybackBurner internal burner;
    address internal owner;
    address internal research;
    address internal stranger;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        owner = makeAddr("owner");
        research = makeAddr("research");
        stranger = makeAddr("stranger");
        burner = new MortiseBuybackBurner(POOL_MANAGER, MORTISE, PONS_HOOK, 0, 200, owner);
        splitter = new MortiseFeeSplitter(POOL_MANAGER, ROUTER, address(burner), research, MORTISE, PONS_HOOK, owner);
    }

    /*//////////////////////////////////////////////////////////////
                                 BURNER
    //////////////////////////////////////////////////////////////*/

    function test_PoolKeyIsTheLiveMortisePool() public view {
        PoolKeyV4 memory key = burner.poolKey();
        assertEq(keccak256(abi.encode(key)), POOL_ID, "the burner's key hashes to the live pool id");
    }

    function test_BuyAndBurnLowersTheSupplyByWhatItBought() public {
        vm.deal(address(burner), 0.01 ether);
        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        uint256 feesBefore = IPonsHook(PONS_HOOK).pendingFees(POOL_ID, address(0));
        uint256 taxBefore = IPonsHook(PONS_HOOK).pendingCreatorTax(POOL_ID, address(0));

        vm.recordLogs();
        vm.prank(owner);
        burner.buyAndBurn(0.01 ether, 1);
        (uint256 ethIn, uint256 bought, uint256 burned) = _burnedEvent();

        assertEq(ethIn, 0.01 ether, "spent what was asked");
        assertGt(bought, 0, "bought MORTISE");
        assertEq(burned, bought, "burned exactly what it bought");
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), bought, "total supply fell by the amount bought");
        assertEq(IToken(MORTISE).balanceOf(address(burner)), 0, "keeps no MORTISE");
        assertEq(address(burner).balance, 0, "spent all the ETH asked for");

        uint256 hookFee = IPonsHook(PONS_HOOK).pendingFees(POOL_ID, address(0)) - feesBefore;
        uint256 creatorTax = IPonsHook(PONS_HOOK).pendingCreatorTax(POOL_ID, address(0)) - taxBefore;
        emit log_named_uint("hook fee on a 0.01 ETH buy, bps", hookFee * 10_000 / 0.01 ether);
        emit log_named_uint("creator tax on a 0.01 ETH buy, bps", creatorTax * 10_000 / 0.01 ether);
    }

    function test_BuyAndBurnRevertsBelowMinOut() public {
        vm.deal(address(burner), 0.01 ether);
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        vm.prank(owner);
        burner.buyAndBurn(0.01 ether, 1);
        (, uint256 bought,) = _burnedEvent();
        vm.revertToState(snap);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(MortiseBuybackBurner.TooLittleOut.selector, bought, bought + 1));
        burner.buyAndBurn(0.01 ether, bought + 1);
    }

    function test_OnlyTheOwnerBuys() public {
        vm.deal(address(burner), 0.01 ether);
        vm.prank(stranger);
        vm.expectRevert(MortiseBuybackBurner.NotOwner.selector);
        burner.buyAndBurn(0.01 ether, 1);
    }

    function test_BuyAndBurnCannotSpendMoreThanItHolds() public {
        vm.deal(address(burner), 0.01 ether);
        vm.prank(owner);
        vm.expectRevert();
        burner.buyAndBurn(0.02 ether, 1);
        assertEq(address(burner).balance, 0.01 ether, "nothing left the burner");
    }

    function test_BuyAndBurnAlsoBurnsMortiseAlreadyHeld() public {
        vm.prank(LAUNCH_WALLET);
        IToken(MORTISE).transfer(address(burner), 1000e18);
        vm.deal(address(burner), 0.01 ether);
        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        vm.recordLogs();
        vm.prank(owner);
        burner.buyAndBurn(0.01 ether, 1);
        (, uint256 bought, uint256 burned) = _burnedEvent();
        assertEq(burned, bought + 1000e18, "the held MORTISE burns too");
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), burned, "supply fell by everything burned");
        assertEq(IToken(MORTISE).balanceOf(address(burner)), 0, "keeps no MORTISE");
    }

    function test_BurnBalanceBurnsMortiseSentDirectly() public {
        vm.prank(LAUNCH_WALLET);
        IToken(MORTISE).transfer(address(burner), 1000e18);
        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        vm.prank(stranger);
        burner.burnBalance();
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), 1000e18, "anyone can burn what was sent");
        assertEq(IToken(MORTISE).balanceOf(address(burner)), 0, "keeps no MORTISE");
    }

    function test_OnlyThePoolManagerCallsBack() public {
        vm.prank(stranger);
        vm.expectRevert(MortiseBuybackBurner.NotPoolManager.selector);
        burner.unlockCallback(abi.encode(uint256(1)));
        vm.prank(stranger);
        vm.expectRevert(MortiseFeeSplitter.NotPoolManager.selector);
        splitter.unlockCallback("");
    }

    /*//////////////////////////////////////////////////////////////
                                SPLITTER
    //////////////////////////////////////////////////////////////*/

    function test_DistributeSplitsSeventyThirtyToTheWei() public {
        vm.deal(address(splitter), 1_000_003);
        vm.prank(stranger);
        splitter.distribute();
        assertEq(address(burner).balance, 700_002, "70% rounded down to the burner");
        assertEq(research.balance, 300_001, "the rest to research");
        assertEq(address(splitter).balance, 0, "keeps nothing");
    }

    function testFuzz_DistributeKeepsNothing(uint96 amount) public {
        vm.deal(address(splitter), amount);
        splitter.distribute();
        assertEq(address(burner).balance + research.balance, amount, "everything is sent");
        assertEq(address(burner).balance, uint256(amount) * 7_000 / 10_000, "the burner gets 70%");
    }

    function test_DistributeWithNothingDoesNothing() public {
        vm.recordLogs();
        splitter.distribute();
        assertEq(vm.getRecordedLogs().length, 0, "no event, no transfer");
    }

    function test_UnwrapTurnsWethIntoEth() public {
        vm.deal(stranger, 1 ether);
        vm.startPrank(stranger);
        IWethDeposit(WETH).deposit{value: 1 ether}();
        IWethDeposit(WETH).transfer(address(splitter), 1 ether);
        splitter.unwrap();
        vm.stopPrank();
        assertEq(address(splitter).balance, 1 ether, "WETH became ETH");
        assertEq(IToken(WETH).balanceOf(address(splitter)), 0, "no WETH left");
    }

    function test_UnwrappedWethIsDistributed() public {
        vm.deal(stranger, 1 ether);
        vm.startPrank(stranger);
        IWethDeposit(WETH).deposit{value: 1 ether}();
        IWethDeposit(WETH).transfer(address(splitter), 1 ether);
        splitter.unwrap();
        splitter.distribute();
        vm.stopPrank();
        assertEq(address(burner).balance, 0.7 ether, "70% of the unwrapped WETH to the burner");
        assertEq(research.balance, 0.3 ether, "30% to research");
    }

    function test_ConvertSwapsUsdgAtAFairPrice() public {
        deal(USDG, address(splitter), 100e6);
        uint256 usdIn = ILiveRouter(ROUTER).valueOf(USDG, 100e6);
        vm.prank(owner);
        splitter.convert(USDG, 100e6, _usdgKey(), 0);
        uint256 usdOut = ILiveRouter(ROUTER).valueOf(address(0), address(splitter).balance);
        assertEq(IToken(USDG).balanceOf(address(splitter)), 0, "all USDG swapped");
        assertGe(usdOut * 10_000, usdIn * 9_700, "ETH out worth at least 97%");
        emit log_named_uint("USDG 100 -> ETH, value kept in bps", usdOut * 10_000 / usdIn);
    }

    function test_ConvertRevertsBelowMinEthOut() public {
        deal(USDG, address(splitter), 100e6);
        vm.prank(owner);
        vm.expectPartialRevert(MortiseFeeSplitter.TooLittleOut.selector);
        splitter.convert(USDG, 100e6, _usdgKey(), 1000 ether);
    }

    function test_ConvertRevertsWhenTheSwapLosesValue() public {
        // A million USDG pushes the ETH/USDG pool far from the feed price, so the value floor must stop the swap
        // unless the pool is deep enough to keep it within 3%.
        deal(USDG, address(splitter), 1_000_000e6);
        PoolKeyV4 memory key = _usdgKey();
        vm.prank(owner);
        vm.expectPartialRevert(MortiseFeeSplitter.BelowValue.selector);
        splitter.convert(USDG, 1_000_000e6, key, 0);
        assertEq(IToken(USDG).balanceOf(address(splitter)), 1_000_000e6, "nothing was swapped");
    }

    function test_ConvertRejectsAPoolForAnotherToken() public {
        _fundG3(1_000_000e18);
        PoolKeyV4 memory key = _usdgKey();
        vm.prank(owner);
        vm.expectRevert(MortiseFeeSplitter.BadPool.selector);
        splitter.convert(G3TEST, 1_000_000e18, key, 1);
    }

    function test_ConvertSwapsATokenWithoutAFeedAboveTheOwnersMinimum() public {
        PoolKeyV4 memory key = _g3Key();
        assertEq(keccak256(abi.encode(key)), G3TEST_POOL_ID, "the key is the live G3TEST pool");
        assertEq(ILiveRouter(ROUTER).valueOf(G3TEST, 1e18), 0, "no feed in the router");
        _fundG3(1_000_000e18);
        uint256 feesBefore = IPonsHook(PONS_HOOK).pendingFees(G3TEST_POOL_ID, address(0));
        uint256 taxBefore = IPonsHook(PONS_HOOK).pendingCreatorTax(G3TEST_POOL_ID, address(0));
        vm.prank(owner);
        splitter.convert(G3TEST, 1_000_000e18, key, 1);
        assertGt(address(splitter).balance, 0, "ETH out stays in the splitter");
        assertEq(IToken(G3TEST).balanceOf(address(splitter)), 0, "all of it swapped");
        uint256 fee = IPonsHook(PONS_HOOK).pendingFees(G3TEST_POOL_ID, address(0)) - feesBefore;
        uint256 tax = IPonsHook(PONS_HOOK).pendingCreatorTax(G3TEST_POOL_ID, address(0)) - taxBefore;
        assertGt(fee + tax, 0, "the Pons hook took its fee from the ETH out, so the sell went through it");
        emit log_named_uint(
            "G3TEST sell, hook fee and tax as bps of ETH out", (fee + tax) * 10_000 / address(splitter).balance
        );
    }

    function test_ConvertWithoutAFeedOnlyInItsPonsPool() public {
        _fundG3(1_000_000e18);
        PoolKeyV4 memory key =
            PoolKeyV4({currency0: address(0), currency1: G3TEST, fee: 3000, tickSpacing: 60, hooks: address(0)});
        vm.prank(owner);
        vm.expectRevert(MortiseFeeSplitter.BadPool.selector);
        splitter.convert(G3TEST, 1_000_000e18, key, 1);
    }

    function test_ConvertWithoutAFeedNeedsAMinimum() public {
        _fundG3(1_000_000e18);
        PoolKeyV4 memory key = _g3Key();
        vm.prank(owner);
        vm.expectRevert(MortiseFeeSplitter.MinOutRequired.selector);
        splitter.convert(G3TEST, 1_000_000e18, key, 0);
    }

    function test_ConvertWithoutAFeedRevertsBelowTheMinimum() public {
        _fundG3(1_000_000e18);
        PoolKeyV4 memory key = _g3Key();
        vm.prank(owner);
        vm.expectPartialRevert(MortiseFeeSplitter.TooLittleOut.selector);
        splitter.convert(G3TEST, 1_000_000e18, key, 1000 ether);
        assertEq(IToken(G3TEST).balanceOf(address(splitter)), 1_000_000e18, "nothing was swapped");
    }

    function test_ConvertNeverSellsMortise() public {
        vm.prank(LAUNCH_WALLET);
        IToken(MORTISE).transfer(address(splitter), 1000e18);
        PoolKeyV4 memory key = burner.poolKey();
        vm.prank(owner);
        vm.expectRevert(MortiseFeeSplitter.BadPool.selector);
        splitter.convert(MORTISE, 1000e18, key, 1);
    }

    function test_MortiseFeesAreBurned() public {
        vm.prank(LAUNCH_WALLET);
        IToken(MORTISE).transfer(address(splitter), 1000e18);
        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        vm.prank(stranger);
        splitter.burnMortise();
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), 1000e18, "anyone can burn MORTISE fees");
        assertEq(IToken(MORTISE).balanceOf(address(splitter)), 0, "none left in the splitter");
        assertEq(IToken(MORTISE).balanceOf(address(burner)), 0, "none left in the burner");
    }

    function test_OnlyTheOwnerConverts() public {
        deal(USDG, address(splitter), 100e6);
        vm.prank(stranger);
        vm.expectRevert(MortiseFeeSplitter.NotOwner.selector);
        splitter.convert(USDG, 100e6, _usdgKey(), 0);
    }

    function test_OwnershipMovesInTwoSteps() public {
        vm.prank(owner);
        splitter.transferOwnership(stranger);
        assertEq(splitter.owner(), owner, "unchanged until accepted");
        vm.prank(stranger);
        splitter.acceptOwnership();
        assertEq(splitter.owner(), stranger, "accepted");
        vm.prank(owner);
        burner.transferOwnership(stranger);
        vm.prank(stranger);
        burner.acceptOwnership();
        assertEq(burner.owner(), stranger, "burner too");
    }

    /*//////////////////////////////////////////////////////////////
                               FULL PATH
    //////////////////////////////////////////////////////////////*/

    function test_DepositFeeEndsAsBurnedMortiseAndResearchEth() public {
        address routerOwner = ILiveRouter(ROUTER).owner();
        vm.prank(routerOwner);
        ILiveRouter(ROUTER).setFeeRecipient(address(splitter));

        address alice = makeAddr("alice");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        ILiveRouter(ROUTER).depositETH{value: 1 ether}(LIVE_VAULT);
        assertEq(address(splitter).balance, 0.001 ether, "the 10 bps fee reached the splitter");

        splitter.distribute();
        assertEq(address(burner).balance, 0.0007 ether, "70% to the burner");
        assertEq(research.balance, 0.0003 ether, "30% to research");

        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        vm.recordLogs();
        vm.prank(owner);
        burner.buyAndBurn(0.0007 ether, 1);
        (, uint256 bought,) = _burnedEvent();
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), bought, "the fee became burned MORTISE");
        assertEq(address(burner).balance, 0, "nothing left in the burner");
    }

    /// @notice The two contracts exactly as the deployment script builds them, against the live router and the
    /// live research vault: a deposit fee ends as MORTISE burned by their owner, the admin vault, and as ETH in the
    /// research vault.
    function test_DeployedContractsPayTheLiveResearchVault() public {
        string memory json = vm.readFile("deployments/4663.json");
        MortiseDeploy script = new MortiseDeploy();
        assertEq(script.FEE_OWNER(), FEE_OWNER, "owner as approved");
        assertEq(script.RESEARCH_VAULT(), RESEARCH_VAULT, "research vault as approved");
        MortiseDeploy.Deployment memory d =
            script.deploy(vm.parseJsonAddress(json, ".routerOwner"), vm.parseJsonAddress(json, ".feeRecipient"));
        assertEq(d.router, ROUTER, "the script resolves to the live router");
        MortiseFeeSplitter liveSplitter = MortiseFeeSplitter(payable(d.feeSplitter));
        MortiseBuybackBurner liveBurner = MortiseBuybackBurner(payable(d.burner));
        assertEq(keccak256(abi.encode(liveBurner.poolKey())), POOL_ID, "the burner trades in the live pool");
        assertTrue(IQuantumCheck(QUANTUM_CHECK).isLocked(RESEARCH_VAULT), "the research vault is locked");

        vm.prank(ILiveRouter(ROUTER).owner());
        ILiveRouter(ROUTER).setFeeRecipient(d.feeSplitter);
        address alice = makeAddr("alice");
        vm.deal(alice, 1 ether);
        // Differences, so the test still holds once the live contracts have received fees of their own.
        uint256 splitterBefore = address(liveSplitter).balance;
        vm.prank(alice);
        ILiveRouter(ROUTER).depositETH{value: 1 ether}(LIVE_VAULT);
        uint256 held = address(liveSplitter).balance;
        assertEq(held - splitterBefore, 0.001 ether, "the 10 bps fee reached the splitter");

        uint256 burnerBefore = address(liveBurner).balance;
        uint256 researchBefore = RESEARCH_VAULT.balance;
        vm.prank(stranger);
        liveSplitter.distribute();
        uint256 toBurner = held * 7_000 / 10_000;
        assertEq(address(liveBurner).balance - burnerBefore, toBurner, "70% to the burner");
        assertEq(RESEARCH_VAULT.balance - researchBefore, held - toBurner, "30% reached the research vault");
        assertEq(address(liveSplitter).balance, 0, "nothing left in the splitter");

        uint256 supplyBefore = IToken(MORTISE).totalSupply();
        uint256 ethHeld = address(liveBurner).balance;
        vm.recordLogs();
        assertEq(liveBurner.owner(), ADMIN_VAULT, "the burner belongs to the admin vault");
        assertTrue(IQuantumCheck(LOCK_V2_CHECK).isLocked(ADMIN_VAULT), "the admin vault is locked");
        vm.prank(FEE_OWNER);
        vm.expectRevert(MortiseBuybackBurner.NotOwner.selector);
        liveBurner.buyAndBurn(ethHeld, 1);
        vm.prank(ADMIN_VAULT);
        liveBurner.buyAndBurn(ethHeld, 1);
        (,, uint256 burned) = _burnedEventOf(address(liveBurner));
        assertGt(burned, 0, "bought MORTISE");
        assertEq(supplyBefore - IToken(MORTISE).totalSupply(), burned, "the admin vault burned what it held");
        assertEq(address(liveBurner).balance, 0, "nothing left in the burner");
        assertTrue(IQuantumCheck(QUANTUM_CHECK).isLocked(RESEARCH_VAULT), "still locked after receiving ETH");
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _g3Key() internal pure returns (PoolKeyV4 memory) {
        return PoolKeyV4({currency0: address(0), currency1: G3TEST, fee: 0, tickSpacing: 200, hooks: PONS_HOOK});
    }

    /// @dev The PoolManager holds nearly all G3TEST as pool liquidity; moving a slice out only funds the test.
    function _fundG3(uint256 amount) internal {
        vm.prank(POOL_MANAGER);
        IToken(G3TEST).transfer(address(splitter), amount);
    }

    function _usdgKey() internal pure returns (PoolKeyV4 memory) {
        return PoolKeyV4({currency0: address(0), currency1: USDG, fee: 500, tickSpacing: 10, hooks: address(0)});
    }

    function _burnedEvent() internal view returns (uint256 ethIn, uint256 bought, uint256 burned) {
        return _burnedEventOf(address(burner));
    }

    function _burnedEventOf(address emitter) internal view returns (uint256 ethIn, uint256 bought, uint256 burned) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = MortiseBuybackBurner.Burned.selector;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) {
                return abi.decode(logs[i].data, (uint256, uint256, uint256));
            }
        }
        revert("no Burned event");
    }
}
