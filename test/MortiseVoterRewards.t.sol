// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {MerkleProofLib} from "solady/utils/MerkleProofLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {MortiseVoterRewards, ICreatorFeeSplitter} from "../src/MortiseVoterRewards.sol";
import {CreatorFeeSplitter} from "../src/CreatorFeeSplitter.sol";
import {IEscrow, IHook} from "./CreatorFeeSplitter.t.sol";

/// @dev A voter that refuses ETH.
contract RefusingVoter {
    receive() external payable {
        revert();
    }
}

/// @dev A voter whose receive tries to be paid twice and to run a claim, while it is being paid.
contract Reenterer {
    MortiseVoterRewards internal immutable REWARDS;
    bytes32 internal proposal;
    uint256 internal weight;
    bytes32[] internal proof;

    constructor(MortiseVoterRewards rewards) {
        REWARDS = rewards;
    }

    function arm(bytes32 p, uint256 w, bytes32[] memory pr) external {
        proposal = p;
        weight = w;
        proof = pr;
    }

    bytes4 public payError;
    bytes4 public runError;

    /// @dev Both calls must fail with Reentrancy(), not with AlreadyPaid or anything else; the ETH is then kept.
    receive() external payable {
        try REWARDS.pay(proposal, address(this), weight, proof) {
            revert("pay re-entered");
        } catch (bytes memory e) {
            payError = bytes4(e);
        }
        try REWARDS.run() {
            revert("run re-entered");
        } catch (bytes memory e) {
            runError = bytes4(e);
        }
    }
}

/// @dev A voter whose receive needs more than the 100,000 gas stipend.
contract HungryVoter {
    uint256 internal n;

    receive() external payable {
        for (uint256 i; i < 10; ++i) {
            n += i + 1;
            n = uint256(keccak256(abi.encode(n)));
        }
        // Cold SSTOREs past the stipend.
        for (uint256 i; i < 6; ++i) {
            assembly {
                sstore(add(0x1000, i), 1)
            }
        }
    }
}

/// @dev Builds a voter tree with tools/voters/merkle.mjs, the code the payout bot uses.
abstract contract VoterTree is Test {
    struct Tree {
        bytes32 root;
        uint256 total;
        address[] voters;
        uint256[] weights;
        bytes32[][] proofs;
    }

    function _toolTree(bytes32 proposal, address[] memory voters, uint256[] memory weights)
        internal
        returns (Tree memory t)
    {
        string[] memory cmd = new string[](3 + voters.length);
        cmd[0] = "node";
        cmd[1] = "tools/voters/ffi.mjs";
        cmd[2] = vm.toString(proposal);
        for (uint256 i; i < voters.length; ++i) {
            cmd[3 + i] = string.concat(vm.toString(voters[i]), ":", vm.toString(weights[i]));
        }
        (t.root, t.total, t.voters, t.weights, t.proofs) =
            abi.decode(vm.ffi(cmd), (bytes32, uint256, address[], uint256[], bytes32[][]));
    }

    function _leafOf(bytes32 proposal, address voter, uint256 weight) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(proposal, voter, weight))));
    }
}

/// @notice The bot's tree against solady's verifier, for 1 to 40 voters. No chain needed.
contract MortiseVoterTreeTest is VoterTree {
    function test_ToolProofsVerifyWithSolady() public {
        bytes32 proposal = keccak256("tree");
        for (uint256 n = 1; n <= 40; n += (n < 10 ? 1 : 7)) {
            address[] memory v = new address[](n);
            uint256[] memory w = new uint256[](n);
            uint256 sum;
            for (uint256 i; i < n; ++i) {
                v[i] = address(uint160(uint256(keccak256(abi.encode(n, i)))));
                w[i] = (uint256(keccak256(abi.encode(i, n))) % 1e27) + 1;
                sum += w[i];
            }
            Tree memory t = _toolTree(proposal, v, w);
            assertEq(t.total, sum, "total");
            assertEq(t.voters.length, n);
            for (uint256 i; i < n; ++i) {
                bytes32 l = _leafOf(proposal, t.voters[i], t.weights[i]);
                assertTrue(MerkleProofLib.verify(t.proofs[i], t.root, l), "proof verifies");
                assertFalse(
                    MerkleProofLib.verify(t.proofs[i], t.root, _leafOf(proposal, t.voters[i], t.weights[i] + 1))
                );
                assertFalse(
                    MerkleProofLib.verify(t.proofs[i], t.root, _leafOf(keccak256("other"), t.voters[i], t.weights[i]))
                );
            }
        }
    }
}

/// @notice The voter rewards on a Robinhood Chain fork, against the live CreatorFeeSplitter, Pons fee escrow, meme hook
/// and Bellwether pot. The launch wallet is the real 0xf8C1 with its real balance.
contract MortiseVoterRewardsTest is VoterTree {
    IEscrow internal constant ESCROW = IEscrow(0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C);
    address internal constant HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
    address internal constant TOKEN = 0x616a037Cc0fC9B32DC039112D9c8876045abbCd0;
    address internal constant LAUNCH = 0xf8C1Db674C8E436Ab9A496010E3B602f2eB5565b;
    bytes32 internal constant POOL_ID = keccak256(abi.encode(address(0), TOKEN, uint24(0), int24(200), HOOK));
    bytes32 internal constant PROPOSAL = keccak256("bench #1");

    CreatorFeeSplitter internal splitter;
    MortiseVoterRewards internal rewards;
    address internal pot;
    address internal operator;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        splitter = CreatorFeeSplitter(
            payable(vm.parseJsonAddress(vm.readFile("deployments/4663.json"), ".contracts.creatorFeeSplitter"))
        );
        pot = splitter.POT();
        operator = makeAddr("operator");
        rewards = new MortiseVoterRewards(ICreatorFeeSplitter(address(splitter)), operator);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Credits the splitter in the escrow the way the meme hook does at a sweep.
    function _credit(uint256 amount) internal {
        vm.deal(HOOK, HOOK.balance + amount);
        vm.prank(HOOK);
        ESCROW.credit{value: amount}(address(splitter));
    }

    /// @dev The launch wallet's real balance plus `amount`, so the tests do not depend on what it holds at the block.
    function _fund(uint256 amount) internal {
        vm.deal(LAUNCH, LAUNCH.balance + amount);
        vm.prank(LAUNCH);
        rewards.fund{value: amount}();
    }

    function _leaf(bytes32 proposal, address voter, uint256 weight) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(proposal, voter, weight))));
    }

    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    /// @dev Three voters: root over (l0, l1) then l2.
    function _tree(address[3] memory v, uint256[3] memory w)
        internal
        pure
        returns (bytes32 root, bytes32[][] memory proofs)
    {
        bytes32 l0 = _leaf(PROPOSAL, v[0], w[0]);
        bytes32 l1 = _leaf(PROPOSAL, v[1], w[1]);
        bytes32 l2 = _leaf(PROPOSAL, v[2], w[2]);
        bytes32 h01 = _pair(l0, l1);
        root = _pair(h01, l2);
        proofs = new bytes32[][](3);
        proofs[0] = new bytes32[](2);
        proofs[0][0] = l1;
        proofs[0][1] = l2;
        proofs[1] = new bytes32[](2);
        proofs[1][0] = l0;
        proofs[1][1] = l2;
        proofs[2] = new bytes32[](1);
        proofs[2][0] = h01;
    }

    /// @dev Fills the pot with `share` through a real run.
    function _potOf(uint256 claim) internal returns (uint256 share) {
        uint256 before = ESCROW.balanceOf(address(splitter));
        _credit(claim);
        _fund(1 ether);
        (uint256 claimed, uint256 s) = rewards.run();
        assertEq(claimed, before + claim, "run claimed the whole credit");
        share = s;
    }

    // ---------------------------------------------------------------- set up

    function test_ReadsTheLiveSplitter() public view {
        assertEq(rewards.LAUNCH(), LAUNCH, "launch wallet from the splitter");
        assertEq(address(rewards.SPLITTER()), address(splitter));
        assertEq(rewards.SHARE_DIVISOR(), splitter.POT_DIVISOR(), "same divisor as the Bellwether pot");
        assertEq(rewards.operator(), operator);
    }

    // ---------------------------------------------------------------- run

    /// @notice The real path: a sweep by the Pons operator, then run claims, splits 10/90 in the live splitter, and
    /// moves the same 10% from the reserve to the voter pot.
    function test_Run_VotersGetExactlyThePotShare() public {
        vm.prank(IHook(HOOK).feeSweepOperator());
        try IHook(HOOK).sweepPoolFees(POOL_ID, 0) {} catch {}
        _credit(0.3 ether);
        uint256 credit = ESCROW.balanceOf(address(splitter));
        _fund(1 ether);

        uint256 potBefore = pot.balance;
        uint256 launchBefore = LAUNCH.balance;
        (uint256 claimed, uint256 share) = rewards.run();

        assertEq(claimed, credit, "the whole credit claimed");
        uint256 toPot = pot.balance - potBefore;
        assertEq(toPot, claimed / 10, "Bellwether got 10%");
        assertEq(share, toPot, "voters got exactly what Bellwether got");
        assertEq(LAUNCH.balance - launchBefore, claimed - toPot, "launch wallet got the 90% from the splitter");
        assertEq(rewards.pot(), share, "voter pot");
        assertEq(rewards.reserve(), 1 ether - share, "taken from the reserve");
        assertEq(rewards.shortfall(), 0);
        assertEq(address(rewards).balance, 1 ether, "all ETH still here");
        assertEq(ESCROW.balanceOf(address(splitter)), 0, "escrow emptied");
        console2.log("claimed", claimed, "voter share", share);
    }

    function test_Run_EmptyCreditDoesNothing() public {
        if (ESCROW.balanceOf(address(splitter)) != 0) splitter.distribute();
        (uint256 claimed, uint256 share) = rewards.run();
        assertEq(claimed, 0);
        assertEq(share, 0);
        assertEq(rewards.pot(), 0);
    }

    function test_Run_WithoutReserveRecordsTheShortfall_FundCoversIt() public {
        uint256 before = ESCROW.balanceOf(address(splitter));
        _credit(0.2 ether);
        (uint256 claimed, uint256 share) = rewards.run();
        assertEq(share, (before + 0.2 ether) / 10);
        assertEq(rewards.shortfall(), share, "owed to voters");
        assertEq(rewards.pot(), 0);

        _fund(share / 2);
        assertEq(rewards.pot(), share / 2, "partly covered");
        assertEq(rewards.shortfall(), share - share / 2);
        assertEq(rewards.reserve(), 0);

        // A plain transfer from the launch wallet funds too.
        vm.deal(LAUNCH, LAUNCH.balance + 1 ether);
        vm.prank(LAUNCH);
        (bool ok,) = address(rewards).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(rewards.pot(), share, "fully covered");
        assertEq(rewards.shortfall(), 0);
        assertEq(rewards.reserve(), 1 ether - (share - share / 2));
        assertEq(address(rewards).balance, rewards.pot() + rewards.reserve());
        assertGt(claimed, 0);
    }

    /// @notice A claim someone makes on the splitter directly gives voters nothing by itself; the launch wallet adds
    /// its share once, a second add of the same claim is refused, and a wrong amount can be corrected.
    function test_AddShare_CoversADirectSplitterClaimOnce() public {
        _fund(1 ether);
        _credit(0.5 ether);
        uint256 claimed = splitter.distribute(); // not through run
        assertEq(rewards.pot(), 0, "a direct claim leaves voters out");
        (uint256 again,) = rewards.run();
        assertEq(again, 0, "nothing left for run");

        bytes32 claim = keccak256("tx hash and log index");
        vm.prank(LAUNCH);
        rewards.addShare(claim, claimed);
        assertTrue(rewards.shareAdded(claim));
        assertEq(rewards.shortfall(), claimed / 10, "recorded, not covered yet");
        assertEq(rewards.pot(), 0);
        rewards.run(); // nothing to claim, but it covers the recorded share
        assertEq(rewards.shortfall(), 0);
        assertEq(rewards.pot(), claimed / 10);
        assertEq(rewards.reserve(), 1 ether - claimed / 10);
        assertEq(address(rewards).balance, rewards.reserve() + rewards.pot());
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.ClaimAlreadyAdded.selector);
        rewards.addShare(claim, claimed);

        // A typo with no reserve left to cover it: the shortfall can be corrected.
        uint256 left = rewards.reserve();
        vm.prank(LAUNCH);
        rewards.withdrawReserve(left);
        vm.prank(LAUNCH);
        rewards.addShare(keccak256("typo"), 30 ether);
        assertEq(rewards.shortfall(), 3 ether);
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.ShortfallTooLow.selector);
        rewards.reduceShortfall(3 ether + 1);
        vm.prank(LAUNCH);
        rewards.reduceShortfall(3 ether);
        assertEq(rewards.shortfall(), 0);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.reduceShortfall(0);
    }

    function test_OnlyTheLaunchWalletFundsAndManages() public {
        address stranger = makeAddr("stranger");
        vm.deal(stranger, 1 ether);
        vm.startPrank(stranger);
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.fund{value: 1}();
        (bool ok,) = address(rewards).call{value: 1}("");
        assertFalse(ok, "no ETH from others");
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.addShare(bytes32(0), 1 ether);
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.withdrawReserve(0);
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.setOperator(stranger);
        vm.expectRevert(MortiseVoterRewards.NotLaunch.selector);
        rewards.veto(PROPOSAL);
        vm.stopPrank();
    }

    function test_WithdrawReserve_OnlyTheReserveAndOnlyToTheLaunchWallet() public {
        uint256 share = _potOf(0.4 ether);
        uint256 reserve = rewards.reserve();
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.ReserveTooLow.selector);
        rewards.withdrawReserve(reserve + 1);
        uint256 before = LAUNCH.balance;
        vm.prank(LAUNCH);
        rewards.withdrawReserve(reserve);
        assertEq(LAUNCH.balance - before, reserve);
        assertEq(rewards.pot(), share, "the voter pot stays");
        assertEq(address(rewards).balance, share);
    }

    // ---------------------------------------------------------------- payouts

    function _voters() internal returns (address[3] memory v, uint256[3] memory w) {
        v = [makeAddr("alice"), makeAddr("bob"), address(new HungryVoter())];
        w = [uint256(5_000_000e18), uint256(3_000_000e18), uint256(2_000_000e18)];
    }

    function test_Payout_FullFlow() public {
        uint256 share = _potOf(0.6 ether);
        (address[3] memory v, uint256[3] memory w) = _voters();
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        uint256 total = w[0] + w[1] + w[2];

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(MortiseVoterRewards.NotOperator.selector);
        rewards.propose(PROPOSAL, root, total);

        vm.prank(operator);
        rewards.propose(PROPOSAL, root, total);
        assertEq(rewards.pot(), 0, "the whole pot assigned");
        assertEq(rewards.roundOf(PROPOSAL).amount, share);

        vm.prank(operator);
        vm.expectRevert(MortiseVoterRewards.RoundExists.selector);
        rewards.propose(PROPOSAL, root, total);

        vm.expectRevert(abi.encodeWithSelector(MortiseVoterRewards.TooEarly.selector, uint64(block.timestamp + 1 days)));
        rewards.pay(PROPOSAL, v[0], w[0], proofs[0]);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.TooLate.selector);
        rewards.veto(PROPOSAL);

        // Anyone pays; a wrong weight or proof is refused.
        vm.expectRevert(MortiseVoterRewards.BadProof.selector);
        rewards.pay(PROPOSAL, v[0], w[0] + 1, proofs[0]);
        vm.expectRevert(MortiseVoterRewards.BadProof.selector);
        rewards.pay(PROPOSAL, v[0], w[0], proofs[1]);

        uint256 paidSum;
        for (uint256 i; i < 3; ++i) {
            uint256 expected = share * w[i] / total;
            uint256 before = v[i].balance;
            rewards.pay(PROPOSAL, v[i], w[i], proofs[i]);
            assertTrue(rewards.isPaid(PROPOSAL, v[i]));
            paidSum += expected;
            if (i < 2) assertEq(v[i].balance - before, expected, "paid by weight");
        }
        // The hungry voter's receive needs more than the stipend: recorded, then released with full gas.
        uint256 owedHungry = rewards.owed(v[2]);
        assertEq(owedHungry, share * w[2] / total, "owed, not lost");
        rewards.release(v[2]);
        assertEq(v[2].balance, owedHungry);
        assertEq(rewards.owed(v[2]), 0);

        vm.expectRevert(MortiseVoterRewards.AlreadyPaid.selector);
        rewards.pay(PROPOSAL, v[0], w[0], proofs[0]);
        assertEq(rewards.roundOf(PROPOSAL).paid, paidSum);
        assertLe(paidSum, share);
    }

    function test_Payout_VetoReturnsThePot_ThenAFixedRootPays() public {
        uint256 share = _potOf(0.6 ether);
        (address[3] memory v, uint256[3] memory w) = _voters();
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        uint256 total = w[0] + w[1] + w[2];

        vm.prank(operator);
        rewards.propose(PROPOSAL, keccak256("a wrong root"), total);
        vm.prank(LAUNCH);
        rewards.veto(PROPOSAL);
        assertEq(rewards.pot(), share, "back in the pot");
        assertEq(rewards.roundOf(PROPOSAL).root, bytes32(0));

        vm.prank(operator);
        rewards.propose(PROPOSAL, root, total);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 before = v[0].balance;
        rewards.pay(PROPOSAL, v[0], w[0], proofs[0]);
        assertEq(v[0].balance - before, share * w[0] / total);
    }

    function test_Payout_AWrongTotalCannotPayMoreThanTheRound() public {
        uint256 share = _potOf(0.6 ether);
        (address[3] memory v, uint256[3] memory w) = _voters();
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        // Total understated: the first voter alone would take more than the round.
        vm.prank(operator);
        rewards.propose(PROPOSAL, root, w[0] / 2);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(MortiseVoterRewards.OverPaid.selector);
        rewards.pay(PROPOSAL, v[0], w[0], proofs[0]);
        assertEq(address(rewards).balance, rewards.reserve() + share);
    }

    function test_Payout_RefusingVoterIsOwedAndOthersStillGetPaid() public {
        uint256 share = _potOf(0.6 ether);
        address[3] memory v = [address(new RefusingVoter()), makeAddr("bob"), makeAddr("carol")];
        uint256[3] memory w = [uint256(1e18), uint256(1e18), uint256(2e18)];
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        vm.prank(operator);
        rewards.propose(PROPOSAL, root, 4e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256[3] memory before = [v[0].balance, v[1].balance, v[2].balance];
        for (uint256 i; i < 3; ++i) {
            rewards.pay(PROPOSAL, v[i], w[i], proofs[i]);
        }
        assertEq(rewards.owed(v[0]), share / 4);
        assertEq(v[0].balance, before[0]);
        assertEq(v[1].balance - before[1], share / 4);
        assertEq(v[2].balance - before[2], share / 2);
        vm.expectRevert();
        rewards.release(v[0]);
        assertEq(rewards.owed(v[0]), share / 4, "still owed after a failed release");
    }

    function test_Expire_UnpaidGoesBackToThePotForTheNextVote() public {
        uint256 share = _potOf(0.6 ether);
        (address[3] memory v, uint256[3] memory w) = _voters();
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        uint256 total = w[0] + w[1] + w[2];
        vm.prank(operator);
        rewards.propose(PROPOSAL, root, total);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        rewards.pay(PROPOSAL, v[0], w[0], proofs[0]);

        uint64 end = rewards.roundOf(PROPOSAL).payableAt + 30 days;
        vm.warp(end - 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseVoterRewards.TooEarly.selector, end));
        rewards.expire(PROPOSAL);
        vm.warp(end);
        rewards.expire(PROPOSAL);
        uint256 paid = share * w[0] / total;
        assertEq(rewards.pot(), share - paid, "unpaid back to the pot");
        vm.expectRevert(MortiseVoterRewards.RoundExpired.selector);
        rewards.pay(PROPOSAL, v[1], w[1], proofs[1]);
        vm.expectRevert(MortiseVoterRewards.RoundExpired.selector);
        rewards.expire(PROPOSAL);
        vm.prank(operator);
        vm.expectRevert(MortiseVoterRewards.RoundExists.selector);
        rewards.propose(PROPOSAL, root, total);
    }

    /// @notice 25 voters from the bot's tree, paid by a stranger: everyone gets amount * weight / total, and what is
    /// left is rounding dust below one wei per voter, which expire returns to the pot.
    function test_Payout_BotTreeForManyVoters() public {
        uint256 share = _potOf(0.9 ether);
        uint256 n = 25;
        address[] memory v = new address[](n);
        uint256[] memory w = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            v[i] = makeAddr(string.concat("voter", vm.toString(i)));
            w[i] = (i + 1) * 123_456_789e12 + i;
        }
        Tree memory t = _toolTree(PROPOSAL, v, w);
        vm.prank(operator);
        rewards.propose(PROPOSAL, t.root, t.total);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 paid;
        vm.startPrank(makeAddr("stranger"));
        for (uint256 i; i < n; ++i) {
            uint256 before = t.voters[i].balance;
            rewards.pay(PROPOSAL, t.voters[i], t.weights[i], t.proofs[i]);
            uint256 got = t.voters[i].balance - before;
            assertEq(got, share * t.weights[i] / t.total, "pro rata");
            paid += got;
        }
        vm.stopPrank();
        assertEq(rewards.roundOf(PROPOSAL).paid, paid);
        assertLt(share - paid, n, "only rounding dust left");
        vm.warp(vm.getBlockTimestamp() + 30 days);
        rewards.expire(PROPOSAL);
        assertEq(rewards.pot(), share - paid);
        assertEq(address(rewards).balance, rewards.reserve() + rewards.pot());
    }

    function test_ProposeNeedsAPot() public {
        vm.prank(operator);
        vm.expectRevert(MortiseVoterRewards.NothingToPay.selector);
        rewards.propose(PROPOSAL, keccak256("root"), 1);
    }

    function test_SetOperator() public {
        address next = makeAddr("next");
        vm.prank(LAUNCH);
        rewards.setOperator(next);
        assertEq(rewards.operator(), next);
        _potOf(0.1 ether);
        vm.prank(operator);
        vm.expectRevert(MortiseVoterRewards.NotOperator.selector);
        rewards.propose(PROPOSAL, keccak256("root"), 1);
        vm.prank(next);
        rewards.propose(PROPOSAL, keccak256("root"), 1);
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.ZeroAddress.selector);
        rewards.setOperator(address(0));
    }

    function test_RoundGuards() public {
        _potOf(0.3 ether);
        bytes32[] memory none = new bytes32[](0);
        vm.expectRevert(MortiseVoterRewards.NoRound.selector);
        rewards.pay(PROPOSAL, address(1), 1, none);
        vm.prank(LAUNCH);
        vm.expectRevert(MortiseVoterRewards.NoRound.selector);
        rewards.veto(PROPOSAL);
        vm.expectRevert(MortiseVoterRewards.NoRound.selector);
        rewards.expire(PROPOSAL);
        vm.startPrank(operator);
        vm.expectRevert(MortiseVoterRewards.NothingToPay.selector);
        rewards.propose(PROPOSAL, bytes32(0), 1);
        vm.expectRevert(MortiseVoterRewards.NothingToPay.selector);
        rewards.propose(PROPOSAL, keccak256("root"), 0);
        vm.stopPrank();
    }

    /// @notice The launch wallet can still veto one second before the round becomes payable.
    function test_VetoAtTheLastSecond() public {
        uint256 share = _potOf(0.3 ether);
        vm.prank(operator);
        rewards.propose(PROPOSAL, keccak256("root"), 1);
        vm.warp(rewards.roundOf(PROPOSAL).payableAt - 1);
        vm.prank(LAUNCH);
        rewards.veto(PROPOSAL);
        assertEq(rewards.pot(), share);
    }

    /// @notice One voter: the root is the leaf and the proof is empty.
    function test_Payout_SingleVoter() public {
        uint256 share = _potOf(0.3 ether);
        address alice = makeAddr("alice");
        bytes32 root = _leaf(PROPOSAL, alice, 7e18);
        vm.prank(operator);
        rewards.propose(PROPOSAL, root, 7e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 before = alice.balance;
        rewards.pay(PROPOSAL, alice, 7e18, new bytes32[](0));
        assertEq(alice.balance - before, share, "the whole round");
        assertEq(rewards.roundOf(PROPOSAL).paid, share);
    }

    /// @notice A voter whose receive calls back into pay and run is stopped by the reentrancy guard and still gets
    /// paid; a voter that can never take ETH takes what it is owed at another address. Owed ETH survives expire.
    function test_Payout_ReentryIsGuarded_ReleaseToAnotherAddress() public {
        uint256 share = _potOf(0.6 ether);
        Reenterer bad = new Reenterer(rewards);
        RefusingVoter refuser = new RefusingVoter();
        address[3] memory v = [address(bad), address(refuser), makeAddr("carol")];
        uint256[3] memory w = [uint256(1e18), uint256(1e18), uint256(2e18)];
        (bytes32 root, bytes32[][] memory proofs) = _tree(v, w);
        bad.arm(PROPOSAL, w[0], proofs[0]);
        vm.prank(operator);
        rewards.propose(PROPOSAL, root, 4e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 3; ++i) {
            rewards.pay(PROPOSAL, v[i], w[i], proofs[i]);
        }
        assertEq(bad.payError(), ReentrancyGuardTransient.Reentrancy.selector, "pay re-entry stopped by the guard");
        assertEq(bad.runError(), ReentrancyGuardTransient.Reentrancy.selector, "run re-entry stopped by the guard");
        assertEq(address(bad).balance, share / 4, "paid within the stipend");
        assertEq(rewards.owed(address(bad)), 0);
        assertEq(rewards.owed(address(refuser)), share / 4);

        vm.warp(vm.getBlockTimestamp() + 30 days);
        rewards.expire(PROPOSAL);
        assertEq(rewards.owed(address(refuser)), share / 4, "owed survives expire");

        address to = makeAddr("refuser's other address");
        vm.expectRevert(MortiseVoterRewards.NothingOwed.selector);
        rewards.releaseTo(to); // the test contract is owed nothing
        vm.prank(address(refuser));
        rewards.releaseTo(to);
        assertEq(to.balance, share / 4);
        assertEq(rewards.owed(address(refuser)), 0);
        assertEq(address(rewards).balance, rewards.reserve() + rewards.pot(), "every wei accounted");
    }
}
