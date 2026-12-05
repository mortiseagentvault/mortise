// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";
import {Roots} from "./Roots.sol";
import {Feeds} from "../script/Feeds.sol";

interface IUsdFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IStockToken {
    function oraclePaused() external view returns (bool);
}

interface IToken {
    function balanceOf(address account) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @notice The deposit router on a Robinhood Chain fork: the fee, the per-vault cap counted by the real Chainlink
/// feeds, and tokens without a feed.
contract MortiseDepositForkTest is Test {
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    // BANKERS: a Pons V1 token with no Chainlink feed.
    address internal constant BANKERS = 0x97133372cC4391A4F6889b4d52387649B76BC7EC;
    uint256 internal constant CAP = 10_000e18;

    MortiseGate internal gate;
    MortiseDepositRouter internal router;
    address internal vault;
    address internal owner;
    address internal treasury;
    address internal alice;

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
        MortiseFactory factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        vault = factory.createVault(Roots.ecdsa(makeAddr("root")), 1);
        owner = makeAddr("owner");
        treasury = makeAddr("treasury");
        alice = makeAddr("alice");
        (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) = Feeds.list();
        router = new MortiseDepositRouter(address(gate), owner, treasury, 10, CAP, tokens, feeds);
        vm.deal(alice, 100 ether);
    }

    /*//////////////////////////////////////////////////////////////
                              FEE AND CAP
    //////////////////////////////////////////////////////////////*/

    function test_EthDepositPaysTheFeeAndCountsItsValue() public {
        uint256 vaultBefore = vault.balance;
        vm.prank(alice);
        router.depositETH{value: 1 ether}(vault);
        assertEq(vault.balance - vaultBefore, 0.999 ether, "vault gets the deposit less 10 bps");
        assertEq(treasury.balance, 0.001 ether, "fee goes to the recipient");
        assertEq(address(router).balance, 0, "router keeps nothing");
        uint256 usd = router.depositedUsd(vault);
        assertGt(usd, 1000e18, "valued above 1,000 USD");
        assertLt(usd, 5000e18, "valued below 5,000 USD");
    }

    function test_UsdgDepositIsValuedByItsFeed() public {
        _depositToken(USDG, 1000e6);
        assertEq(IToken(USDG).balanceOf(vault), 999e6, "vault gets 999 USDG");
        assertEq(IToken(USDG).balanceOf(treasury), 1e6, "fee is 1 USDG");
        assertApproxEqRel(router.depositedUsd(vault), 999e18, 0.01e18, "about 999 USD");
    }

    function test_StockTokenIsValuedByItsFeed() public {
        _depositToken(AAPL, 1e18);
        uint256 usd = router.depositedUsd(vault);
        assertGt(usd, 100e18, "one AAPL token is worth more than 100 USD");
        assertLt(usd, 1000e18, "and less than 1,000 USD");
    }

    /// @dev The router reads oraclePaused on every token its feed list marks as a stock; all of them answer.
    function test_EveryStockInTheFeedListReportsItsOraclePause() public view {
        (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) = Feeds.list();
        uint256 stocks;
        for (uint256 i = 0; i < tokens.length; ++i) {
            if (!feeds[i].stock) continue;
            (bool ok, bytes memory ret) = tokens[i].staticcall(abi.encodeCall(IStockToken.oraclePaused, ()));
            assertTrue(ok && ret.length == 32, "a stock token without oraclePaused");
            ++stocks;
        }
        assertEq(stocks, 35, "every stock in the list was checked");
    }

    function test_RevertWhen_CapExceeded() public {
        deal(USDG, alice, 20_000e6);
        vm.startPrank(alice);
        IToken(USDG).approve(address(router), 20_000e6);
        router.deposit(vault, USDG, 9000e6);
        vm.expectPartialRevert(MortiseDepositRouter.CapExceeded.selector);
        router.deposit(vault, USDG, 2000e6);
        vm.stopPrank();
    }

    function test_NoCapOnceRemoved() public {
        vm.prank(owner);
        router.setCap(0);
        _depositToken(USDG, 50_000e6);
        assertEq(IToken(USDG).balanceOf(vault), 49_950e6, "the whole deposit went through");
        assertEq(router.depositedUsd(vault), 0, "nothing is counted without a cap");
    }

    function test_RevertWhen_NotAVault() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MortiseDepositRouter.NotVault.selector, alice));
        router.depositETH{value: 1 ether}(alice);
    }

    function test_RevertWhen_FeedTooOld() public {
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MortiseDepositRouter.NoPrice.selector, address(0)));
        router.depositETH{value: 1 ether}(vault);
    }

    /// @dev A 24/5 stock feed stops over weekends; its last answer stays usable for 4 days, and no longer. Times
    /// count from that answer, not from the fork block, which may fall on a weekend.
    function test_StockFeedPricesOverAWeekendButNotPastFourDays() public {
        (,,, uint256 updatedAt,) = IUsdFeed(0x6B22A786bAa607d76728168703a39Ea9C99f2cD0).latestRoundData();
        vm.warp(updatedAt + 3 days);
        _depositToken(AAPL, 1e18);
        assertGt(router.depositedUsd(vault), 100e18, "counted three days after the last answer");
        vm.warp(updatedAt + 4 days + 1);
        deal(AAPL, alice, 1e18);
        vm.startPrank(alice);
        IToken(AAPL).approve(address(router), 1e18);
        vm.expectRevert(abi.encodeWithSelector(MortiseDepositRouter.NoPrice.selector, AAPL));
        router.deposit(vault, AAPL, 1e18);
        vm.stopPrank();
    }

    /// @dev With no cap there is nothing to count, so an old feed does not stop a deposit.
    /// @dev Found in review: USDG/USD has a 24-hour heartbeat and updates up to 30 seconds late, so an answer
    /// exactly a day old must still count; past 26 hours it does not.
    function test_UsdgDepositsJustAfterTheHeartbeat() public {
        (,,, uint256 updatedAt,) = IUsdFeed(0x61B7e5650328764B076A108EFF5fa7282a1B9aD2).latestRoundData();
        deal(USDG, alice, 200e6);
        vm.startPrank(alice);
        IToken(USDG).approve(address(router), 200e6);
        vm.warp(updatedAt + 1 days + 30);
        router.deposit(vault, USDG, 100e6);
        vm.warp(updatedAt + 26 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseDepositRouter.NoPrice.selector, USDG));
        router.deposit(vault, USDG, 100e6);
        vm.stopPrank();
    }

    function test_ConstructorLogsEveryFeed() public {
        (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) = Feeds.list();
        vm.recordLogs();
        new MortiseDepositRouter(address(gate), owner, treasury, 10, CAP, tokens, feeds);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != MortiseDepositRouter.FeedSet.selector) continue;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), tokens[seen], "token");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), feeds[seen].feed, "feed");
            ++seen;
        }
        assertEq(seen, tokens.length, "one log per feed");
    }

    function test_NoCapDepositsWhenTheFeedIsOld() public {
        vm.prank(owner);
        router.setCap(0);
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        router.depositETH{value: 1 ether}(vault);
        assertEq(router.depositedUsd(vault), 0, "nothing counted without a cap");
    }

    /// @dev A feed that stopped working can be removed; its token is then accepted and not counted.
    function test_RemovedFeedTokenIsAcceptedAndNotCounted() public {
        vm.warp(block.timestamp + 2 days);
        vm.prank(owner);
        router.removeFeed(address(0));
        vm.prank(alice);
        router.depositETH{value: 1 ether}(vault);
        assertEq(router.depositedUsd(vault), 0, "not counted");
        assertEq(router.feedOf(address(0)).feed, address(0), "feed gone");
    }

    function test_RevertWhen_StrangerRemovesAFeed() public {
        vm.prank(alice);
        vm.expectRevert(MortiseDepositRouter.NotOwner.selector);
        router.removeFeed(address(0));
    }

    function test_RevertWhen_FeedListHasWeth() public {
        address[] memory tokens = new address[](1);
        tokens[0] = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
        MortiseDepositRouter.Feed[] memory feeds = new MortiseDepositRouter.Feed[](1);
        feeds[0] = MortiseDepositRouter.Feed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 1 days, false);
        vm.expectRevert(MortiseDepositRouter.BadFeedList.selector);
        new MortiseDepositRouter(address(gate), owner, treasury, 10, CAP, tokens, feeds);
    }

    /*//////////////////////////////////////////////////////////////
                         TOKENS WITHOUT A FEED
    //////////////////////////////////////////////////////////////*/

    function test_TokenWithoutAFeedIsAcceptedAndNotCounted() public {
        _depositToken(BANKERS, 1000e18);
        assertEq(IToken(BANKERS).balanceOf(vault), 999e18, "vault gets the deposit less 10 bps");
        assertEq(IToken(BANKERS).balanceOf(treasury), 1e18, "fee goes to the recipient");
        assertEq(router.depositedUsd(vault), 0, "not counted toward the cap");
    }

    /// @dev The griefing the cap design closes: any amount of a token without a feed, whatever pool prices
    /// it, leaves another vault's cap untouched, so its owner can still deposit up to the cap.
    function test_TokenWithoutAFeedCannotFillAnotherVaultsCap() public {
        address attacker = makeAddr("attacker");
        deal(BANKERS, attacker, 1e30);
        vm.startPrank(attacker);
        IToken(BANKERS).approve(address(router), 1e30);
        router.deposit(vault, BANKERS, 1e30);
        vm.stopPrank();
        assertEq(router.depositedUsd(vault), 0, "the cap is untouched");
        _depositToken(USDG, 9000e6);
        assertApproxEqRel(router.depositedUsd(vault), 8991e18, 0.01e18, "the owner still deposits up to the cap");
    }

    /*//////////////////////////////////////////////////////////////
                                 OWNER
    //////////////////////////////////////////////////////////////*/

    function test_FeeRaiseWaitsSevenDaysAndLoweringIsImmediate() public {
        vm.prank(owner);
        router.setFee(30);
        assertEq(router.feeBps(), 10, "raise is only scheduled");
        vm.expectRevert(MortiseDepositRouter.FeeNotReady.selector);
        router.applyFee();
        vm.warp(block.timestamp + 7 days);
        router.applyFee();
        assertEq(router.feeBps(), 30, "raise applies after seven days");
        vm.prank(owner);
        router.setFee(5);
        assertEq(router.feeBps(), 5, "lowering is immediate");
    }

    function test_RevertWhen_FeeRaiseAppliedAfterItLapsed() public {
        vm.prank(owner);
        router.setFee(30);
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(MortiseDepositRouter.FeeRaiseLapsed.selector);
        router.applyFee();
        assertEq(router.feeBps(), 10, "a lapsed raise never applies");
    }

    function test_RevertWhen_FeeAboveTheMaximum() public {
        vm.prank(owner);
        vm.expectRevert(MortiseDepositRouter.FeeTooHigh.selector);
        router.setFee(51);
    }

    function test_RevertWhen_StrangerSetsTheFee() public {
        vm.prank(alice);
        vm.expectRevert(MortiseDepositRouter.NotOwner.selector);
        router.setFee(0);
    }

    function test_LoweringCancelsAPendingRaise() public {
        vm.startPrank(owner);
        router.setFee(50);
        router.setFee(10);
        vm.stopPrank();
        vm.warp(block.timestamp + 8 days);
        vm.expectRevert(MortiseDepositRouter.FeeNotReady.selector);
        router.applyFee();
        assertEq(router.feeBps(), 10, "the raise was cancelled");
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _depositToken(address token, uint256 amount) internal {
        deal(token, alice, amount);
        vm.startPrank(alice);
        IToken(token).approve(address(router), amount);
        router.deposit(vault, token, amount);
        vm.stopPrank();
        assertEq(IToken(token).balanceOf(address(router)), 0, "router keeps nothing");
    }
}
