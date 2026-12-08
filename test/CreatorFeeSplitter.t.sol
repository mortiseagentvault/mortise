// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {CreatorFeeSplitter, IPonsFeeEscrow, IPonsLaunchFactory} from "../src/CreatorFeeSplitter.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {ArbSysStandIn} from "./BellwetherLadder.t.sol";

interface IEscrow is IPonsFeeEscrow {
    function credit(address recipient) external payable;
    function creditToken(address recipient, address token, uint256 amount) external;
}

// getLaunchedToken returns a struct of static fields; each takes one ABI word, so wider types decode the same.
struct Launch {
    address token;
    address curve;
    address deployer;
    address creatorFeeRecipient;
    address pairToken;
    uint256 graduationThreshold;
    uint256 poolFee;
    int256 tickSpacing;
    uint256 creatorTaxBps;
    bool buybackEnabled;
    uint256 phase;
    uint256 sweptQuote;
    uint256 sweptTokens;
    uint256 sweptAt;
    bool exists;
}

interface IFactory is IPonsLaunchFactory {
    function getLaunchedToken(address token) external view returns (Launch memory);
    function hookOf(address token) external view returns (address);
    function owner() external view returns (address);
    function creatorFeeRedirectDelay() external view returns (uint256);
    function setCreatorFeeRecipient(address token, address newRecipient) external;
    function setBuybackEnabled(address token, bool enabled) external;
}

interface IHook {
    function feeSweepOperator() external view returns (address);
    function sweepPoolFees(bytes32 poolId, uint256 minBuybackTokensOut) external;
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// @dev A payee that refuses ETH.
contract Refuser {
    receive() external payable {
        revert();
    }
}

/// @dev A payee that refuses ETH until it is opened.
contract Gated {
    bool public open;

    function setOpen() external {
        open = true;
    }

    receive() external payable {
        require(open);
    }
}

/// @dev A payee that tries to run the split again while being paid.
contract Reenterer {
    CreatorFeeSplitter public splitter;

    function set(CreatorFeeSplitter s) external {
        splitter = s;
    }

    receive() external payable {
        splitter.distribute();
    }
}

/// @notice Fork tests against the live Pons escrow, factory and meme hook on Robinhood Chain.
contract CreatorFeeSplitterTest is Test {
    IEscrow constant ESCROW = IEscrow(0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C);
    IFactory constant FACTORY = IFactory(0x134216dE473810945cD63d6c874e7a5c42E64ced);
    address constant MORTISE = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address constant LAUNCH = 0xf8C1Db674C8E436Ab9A496010E3B602f2eB5565b;
    address constant HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;

    CreatorFeeSplitter splitter;
    address pot = makeAddr("pot");

    function setUp() public {
        vm.createSelectFork("robinhood", vm.envUint("FORK_BLOCK"));
        splitter = new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, pot);
    }

    function _switch(CreatorFeeSplitter s) internal {
        vm.prank(LAUNCH);
        FACTORY.transferCreatorFeeRecipient(MORTISE, address(s));
    }

    /// @dev What the meme hook does in _payOut for a native launch.
    function _creditFromHook(address recipient, uint256 amount) internal {
        vm.deal(HOOK, HOOK.balance + amount);
        vm.prank(HOOK);
        ESCROW.credit{value: amount}(recipient);
    }

    function _poolId() internal pure returns (bytes32) {
        // PoolKey(currency0 = native ETH, currency1 = MORTISE, fee 0, tick spacing 200, hooks), as the factory
        // builds it in _poolIdFor from the launch read in test_LiveLaunchIsWhatTheDesignAssumes.
        return keccak256(abi.encode(address(0), MORTISE, uint24(0), int24(200), HOOK));
    }

    function test_LiveLaunchIsWhatTheDesignAssumes() public view {
        Launch memory l = FACTORY.getLaunchedToken(MORTISE);
        assertTrue(l.exists);
        assertEq(l.creatorFeeRecipient, LAUNCH);
        assertEq(l.pairToken, address(0), "native ETH quote");
        assertEq(l.poolFee, 0);
        assertEq(l.tickSpacing, 200);
        assertFalse(l.buybackEnabled);
        assertEq(FACTORY.hookOf(MORTISE), HOOK);
        console2.log("launch wallet escrow ETH credit", ESCROW.balanceOf(LAUNCH));
        console2.log("redirect delay", FACTORY.creatorFeeRedirectDelay());
        // A launch wallet with code (an EIP-7702 delegation, for example) could refuse ETH; it would then be owed.
        console2.log("launch wallet code size", LAUNCH.code.length);
    }

    function test_SwitchMakesTheSplitterTheRecipient() public {
        uint256 launchCredit = ESCROW.balanceOf(LAUNCH);
        _switch(splitter);
        assertEq(FACTORY.getLaunchedToken(MORTISE).creatorFeeRecipient, address(splitter));
        assertEq(ESCROW.balanceOf(LAUNCH), launchCredit, "fees credited before the switch stay with the launch wallet");
    }

    /// @notice The live sweep path: the Pons operator sweeps the MORTISE pool and the hook credits the splitter.
    function test_RealSweepCreditsTheSplitterAndSplits() public {
        _switch(splitter);
        address operator = IHook(HOOK).feeSweepOperator();
        uint256 before = ESCROW.balanceOf(address(splitter));
        vm.prank(operator);
        IHook(HOOK).sweepPoolFees(_poolId(), 0);
        uint256 swept = ESCROW.balanceOf(address(splitter)) - before;
        // Zero means the pool had no pending fees at the fork block, and only the hook credit below is split.
        console2.log("creator share swept from the live pool to the splitter (wei)", swept);
        // Add a known credit through the hook's own call, so the split is checked even if the pool had no
        // pending fees at the fork block.
        _creditFromHook(address(splitter), 1 ether);
        uint256 credit = swept + 1 ether;

        uint256 potBefore = pot.balance;
        uint256 launchBefore = LAUNCH.balance;
        uint256 claimed = splitter.distribute();
        assertEq(claimed, credit);
        assertEq(pot.balance - potBefore, credit / 10);
        assertEq(LAUNCH.balance - launchBefore, credit - credit / 10);
        assertEq(ESCROW.balanceOf(address(splitter)), 0);
        assertEq(address(splitter).balance, 0);
    }

    /// @notice End to end with the real pot: the ladder takes the splitter's 10% within the gas stipend.
    function test_TenPercentReachesTheLadder() public {
        vm.etch(address(0x64), type(ArbSysStandIn).runtimeCode);
        BellwetherLadder ladder =
            new BellwetherLadder(Feed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 26 hours, address(0)));
        CreatorFeeSplitter s = new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, address(ladder));
        _switch(s);
        _creditFromHook(address(s), 3 ether);
        uint256 launchBefore = LAUNCH.balance;
        vm.expectEmit(address(ladder));
        emit BellwetherLadder.Received(address(s), 0.3 ether);
        assertEq(s.distribute(), 3 ether);
        assertEq(ladder.potBalance(), 0.3 ether);
        assertEq(LAUNCH.balance - launchBefore, 2.7 ether);
        assertEq(s.owed(address(ladder)), 0);
    }

    function test_SplitsOnlyWhatEachClaimBrings() public {
        _switch(splitter);
        // ETH forced in without receive (as a selfdestruct would) is never split.
        vm.deal(address(splitter), 5 ether);
        _creditFromHook(address(splitter), 3 ether);
        uint256 potBefore = pot.balance;
        assertEq(splitter.distribute(), 3 ether);
        assertEq(pot.balance - potBefore, 0.3 ether);
        assertEq(address(splitter).balance, 5 ether);
        // Nothing credited: nothing claimed, nothing paid.
        assertEq(splitter.distribute(), 0);
        assertEq(pot.balance - potBefore, 0.3 ether);
    }

    function test_RoundingGoesToTheLaunchWallet() public {
        _switch(splitter);
        _creditFromHook(address(splitter), 19);
        uint256 potBefore = pot.balance;
        uint256 launchBefore = LAUNCH.balance;
        splitter.distribute();
        assertEq(pot.balance - potBefore, 1);
        assertEq(LAUNCH.balance - launchBefore, 18);
    }

    function test_ReceiveOnlyFromTheEscrow() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(splitter).call{value: 1}("");
        assertFalse(ok);
        vm.deal(HOOK, 1 ether);
        vm.prank(HOOK);
        (ok,) = address(splitter).call{value: 1}("");
        assertFalse(ok);
    }

    function test_RefusingPayeeIsOwedAndDoesNotBlockTheOther() public {
        Refuser refuser = new Refuser();
        CreatorFeeSplitter s = new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, address(refuser));
        _switch(s);
        _creditFromHook(address(s), 1 ether);
        uint256 launchBefore = LAUNCH.balance;
        s.distribute();
        assertEq(LAUNCH.balance - launchBefore, 0.9 ether);
        assertEq(s.owed(address(refuser)), 0.1 ether);
        assertEq(address(s).balance, 0.1 ether);
        vm.expectRevert();
        s.release(address(refuser));
        vm.expectRevert(CreatorFeeSplitter.NothingOwed.selector);
        s.release(LAUNCH);
    }

    function test_OwedShareIsReleasedOnceThePayeeAccepts() public {
        Gated gated = new Gated();
        CreatorFeeSplitter s = new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, address(gated));
        _switch(s);
        _creditFromHook(address(s), 1 ether);
        uint256 launchBefore = LAUNCH.balance;
        s.distribute();
        assertEq(s.owed(address(gated)) + (LAUNCH.balance - launchBefore), 1 ether, "paid plus owed is the claim");
        assertEq(s.owed(address(gated)), 0.1 ether);
        gated.setOpen();
        s.release(address(gated));
        assertEq(address(gated).balance, 0.1 ether);
        assertEq(s.owed(address(gated)), 0);
        assertEq(address(s).balance, 0);
        vm.expectRevert(CreatorFeeSplitter.NothingOwed.selector);
        s.release(address(gated));
    }

    function test_ReentrantPayeeCannotSplitTwice() public {
        Reenterer r = new Reenterer();
        CreatorFeeSplitter s = new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, address(r));
        r.set(s);
        _switch(s);
        _creditFromHook(address(s), 1 ether);
        uint256 launchBefore = LAUNCH.balance;
        s.distribute();
        // The nested distribute reverts, so the pot's transfer fails and its share is owed.
        assertEq(s.owed(address(r)), 0.1 ether);
        assertEq(LAUNCH.balance - launchBefore, 0.9 ether);
        assertEq(ESCROW.balanceOf(address(s)), 0);
    }

    function test_ForwardsTokensWholeToTheLaunchWallet() public {
        _switch(splitter);
        address giver = makeAddr("giver");
        deal(MORTISE, giver, 1000 ether);
        vm.startPrank(giver);
        IERC20(MORTISE).approve(address(ESCROW), 600 ether);
        ESCROW.creditToken(address(splitter), MORTISE, 600 ether);
        // Tokens sent straight to the splitter are forwarded too.
        (bool ok,) = MORTISE.call(abi.encodeWithSignature("transfer(address,uint256)", address(splitter), 400 ether));
        assertTrue(ok);
        vm.stopPrank();
        uint256 launchBefore = IERC20(MORTISE).balanceOf(LAUNCH);
        assertEq(splitter.forwardToken(MORTISE), 1000 ether);
        assertEq(IERC20(MORTISE).balanceOf(LAUNCH) - launchBefore, 1000 ether);
        assertEq(ESCROW.balanceOfToken(address(splitter), MORTISE), 0);
    }

    function test_MoveWaitsThirtyDaysAndOnlyTheLaunchWalletMovesIt() public {
        _switch(splitter);
        address next = makeAddr("next");
        vm.expectRevert(CreatorFeeSplitter.NotLaunch.selector);
        splitter.announceMove(next);
        vm.prank(LAUNCH);
        vm.expectRevert(CreatorFeeSplitter.NoMove.selector);
        splitter.executeMove();

        vm.prank(LAUNCH);
        splitter.announceMove(next);
        uint64 at = splitter.moveAt();
        assertEq(at, block.timestamp + 30 days);
        vm.warp(at - 1);
        vm.prank(LAUNCH);
        vm.expectRevert(abi.encodeWithSelector(CreatorFeeSplitter.TooEarly.selector, at));
        splitter.executeMove();
        vm.expectRevert(CreatorFeeSplitter.NotLaunch.selector);
        splitter.executeMove();

        // A credit that arrived before the move is still split afterwards.
        _creditFromHook(address(splitter), 1 ether);
        vm.warp(at);
        vm.prank(LAUNCH);
        splitter.executeMove();
        assertEq(FACTORY.getLaunchedToken(MORTISE).creatorFeeRecipient, next);
        uint256 potBefore = pot.balance;
        splitter.distribute();
        assertEq(pot.balance - potBefore, 0.1 ether);
    }

    function test_CancelStopsTheMove() public {
        _switch(splitter);
        vm.startPrank(LAUNCH);
        splitter.announceMove(makeAddr("next"));
        splitter.cancelMove();
        vm.warp(block.timestamp + 31 days);
        vm.expectRevert(CreatorFeeSplitter.NoMove.selector);
        splitter.executeMove();
        vm.stopPrank();
        assertEq(FACTORY.getLaunchedToken(MORTISE).creatorFeeRecipient, address(splitter));
    }

    /// @notice Recorded as a trust assumption: the Pons owner can redirect the recipient at any time.
    function test_PonsOwnerCanRedirectTheRecipient() public {
        _switch(splitter);
        _creditFromHook(address(splitter), 1 ether);
        address other = makeAddr("other");
        vm.prank(FACTORY.owner());
        FACTORY.setCreatorFeeRecipient(MORTISE, other);
        assertEq(FACTORY.getLaunchedToken(MORTISE).creatorFeeRecipient, other);
        // What the escrow already credited the splitter is still split.
        uint256 potBefore = pot.balance;
        splitter.distribute();
        assertEq(pot.balance - potBefore, 0.1 ether);
    }

    /// @notice Once the splitter is the recipient, the launch wallet cannot turn Pons buyback on, and the
    /// splitter has no function that does.
    function test_BuybackStaysOffAfterTheSwitch() public {
        // Control: before the switch the launch wallet can turn it on, so the revert below is the switch's effect.
        uint256 snap = vm.snapshotState();
        vm.prank(LAUNCH);
        FACTORY.setBuybackEnabled(MORTISE, true);
        assertTrue(FACTORY.getLaunchedToken(MORTISE).buybackEnabled);
        vm.revertToState(snap);

        _switch(splitter);
        vm.prank(LAUNCH);
        vm.expectRevert();
        FACTORY.setBuybackEnabled(MORTISE, true);
        assertFalse(FACTORY.getLaunchedToken(MORTISE).buybackEnabled);
    }

    function test_ConstructorRejectsZeroAndSamePayee() public {
        vm.expectRevert(CreatorFeeSplitter.ZeroAddress.selector);
        new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, address(0));
        vm.expectRevert(CreatorFeeSplitter.SamePayee.selector);
        new CreatorFeeSplitter(ESCROW, FACTORY, MORTISE, LAUNCH, LAUNCH);
    }
}
