// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {BellwetherCurves} from "../src/BellwetherCurves.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @notice Stands in for the ArbSys precompile at 0x64. Forks do not run ArbSys, and forge answers arbBlockNumber()
/// itself on Arbitrum chain ids, so a test using it must switch the chain id (see setUp). It follows what was measured on
/// Robinhood Chain mainnet on 7 Dec 2026: the L2 block number, and block hashes for the last 256
/// L2 blocks only, reverting for older, current and future blocks.
contract ArbSysStandIn {
    uint256 public number;

    function arbBlockNumber() external view returns (uint256) {
        return number;
    }

    function arbBlockHash(uint256 b) external view returns (bytes32) {
        require(b < number && number - b <= 256, "invalid block number");
        return keccak256(abi.encode("robinhood l2 block", b));
    }
}

/// @dev A recipient that refuses ETH until opened.
contract Refusing {
    bool public open;

    function setOpen() external {
        open = true;
    }

    receive() external payable {
        require(open);
    }
}

/// @dev A recipient that tries to claim again while being paid.
contract Reclaiming {
    BellwetherLadder public ladder;
    uint256 public other;

    function set(BellwetherLadder l, uint256 index) external {
        ladder = l;
        other = index;
    }

    receive() external payable {
        ladder.claimReward(other);
    }
}

/// @dev Exposes the constructor's curve check.
contract LadderHarness is BellwetherLadder {
    constructor(Feed memory f) BellwetherLadder(f) {}

    function primeOrder(uint256 p, uint256 n, uint256 gx, uint256 gy) external pure returns (bool) {
        return _primeOrder(p, n, gx, gy);
    }
}

/// @notice BellwetherLadder on a Robinhood Chain fork, with the live Chainlink ETH/USD feed.
contract BellwetherLadderTest is Test {
    address internal constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    uint32 internal constant MAX_AGE = 26 hours;
    address internal constant ARB_SYS = address(0x64);

    BellwetherLadder internal ladder;
    string internal fixtures;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        // On Arbitrum chain ids Foundry answers arbBlockNumber() itself with the fork block, which never moves
        // (forge 1.8.3, handle_arbitrum_system_call). Another chain id hands 0x64 to the stand-in, so the L2 clock
        // and the block hashes come from one place. The ladder does not read the chain id.
        vm.chainId(31337);
        vm.etch(ARB_SYS, type(ArbSysStandIn).runtimeCode);
        _l2(1_000_000);
        ladder = new BellwetherLadder(Feed(ETH_USD, MAX_AGE, address(0)));
        fixtures = vm.readFile("test/fixtures/bellwether.json");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _l2(uint256 n) internal {
        vm.store(ARB_SYS, 0, bytes32(n));
    }

    function _l2Now() internal view returns (uint256) {
        return ArbSysStandIn(ARB_SYS).number();
    }

    function _next() internal {
        _l2(_l2Now() + 1);
    }

    function _answer(uint256 i) internal view returns (uint256) {
        return vm.parseJsonUint(fixtures, string.concat(".rungs[", vm.toString(i), "].k"));
    }

    function _commitRung(address who, uint256 index, uint256 k, address recipient, bytes32 salt) internal {
        vm.prank(who);
        ladder.commit(ladder.rungHash(index, k, recipient, salt));
    }

    /// @dev Marks rung `index` fallen to `recipient`, final at `finalAt`. Slots follow `forge inspect` storageLayout:
    /// _rungs is slot 8; a Rung is k | recipient, winnerSeq | fellAt, finalAt, claimed.
    function _fall(uint256 index, address recipient, uint64 finalAt) internal {
        bytes32 base = keccak256(abi.encode(index, uint256(8)));
        vm.store(address(ladder), base, bytes32(uint256(1)));
        vm.store(
            address(ladder), bytes32(uint256(base) + 1), bytes32(uint256(uint160(recipient)) | (uint256(1) << 160))
        );
        vm.store(
            address(ladder), bytes32(uint256(base) + 2), bytes32(uint256(block.timestamp) | (uint256(finalAt) << 64))
        );
        BellwetherLadder.Rung memory r = ladder.rungOf(index);
        assertEq(r.k, 1);
        assertEq(r.recipient, recipient);
        assertEq(r.winnerSeq, 1);
        assertEq(r.finalAt, finalAt);
        assertFalse(r.claimed);
    }

    function _price() internal view returns (uint256 answer) {
        (bool ok, bytes memory ret) = ETH_USD.staticcall(abi.encodeWithSignature("decimals()"));
        assertTrue(ok);
        assertEq(abi.decode(ret, (uint8)), 8, "feed decimals");
        (ok, ret) = ETH_USD.staticcall(abi.encodeWithSignature("latestRoundData()"));
        assertTrue(ok);
        (, int256 a,,,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        answer = uint256(a) * 1e10;
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    function test_ConstructorChecksEveryCurve() public {
        uint256 before = gasleft();
        new BellwetherLadder(Feed(ETH_USD, MAX_AGE, address(0)));
        emit log_named_uint("deploy gas, 20 rungs and 24 speed curves checked", before - gasleft());
    }

    /// @notice The live feed's update gaps over its last 40 rounds fit in MAX_AGE: 26 hours, the age the deposit
    /// router already accepts for this feed (script/Feeds.sol).
    function test_LiveFeedGapsFitTheMaxAge() public {
        (bool ok, bytes memory ret) = ETH_USD.staticcall(abi.encodeWithSignature("latestRoundData()"));
        assertTrue(ok);
        (uint80 id,,, uint256 last,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        emit log_named_uint("age of the latest answer (s)", block.timestamp - last);
        assertLe(block.timestamp - last, MAX_AGE, "latest answer");
        uint256 maxGap;
        uint256 rounds;
        for (uint80 i = 1; i <= 40; ++i) {
            (ok, ret) = ETH_USD.staticcall(abi.encodeWithSignature("getRoundData(uint80)", id - i));
            if (!ok) break;
            (,,, uint256 at,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
            if (at == 0) break;
            if (last - at > maxGap) maxGap = last - at;
            last = at;
            ++rounds;
        }
        emit log_named_uint("rounds read", rounds);
        emit log_named_uint("largest gap between answers (s)", maxGap);
        assertGt(rounds, 10, "enough history");
        assertLe(maxGap, MAX_AGE);
    }

    /// The check the constructor runs on every curve refuses a wrong order, a base point off the curve and y = 0.
    function test_CurveCheckRefusesBadCurves() public {
        LadderHarness h = new LadderHarness(Feed(ETH_USD, MAX_AGE, address(0)));
        for (uint256 b = 144; b <= 176; b += 16) {
            for (uint256 j; j < 8; ++j) {
                (uint256 p, uint256 n, uint256 gx, uint256 gy) = BellwetherCurves.speedCurve(b, j);
                assertTrue(h.primeOrder(p, n, gx, gy), "genuine");
                assertTrue(h.primeOrder(p, n, gx, p - gy), "the negated base has the same order");
                assertFalse(h.primeOrder(p, n + 2, gx, gy), "wrong order");
                assertFalse(h.primeOrder(p, n - 2, gx, gy), "wrong order below");
                assertFalse(h.primeOrder(p, n, gx, gy + 1), "off the curve");
                assertFalse(h.primeOrder(p, n, gx, 0), "y = 0");
            }
        }
        for (uint256 i; i < 20; ++i) {
            (uint256 p, uint256 n, uint256 px, uint256 py,,) = BellwetherCurves.rung(i);
            assertTrue(h.primeOrder(p, n, px, py), vm.toString(i));
            assertFalse(h.primeOrder(p, n + 1, px, py), vm.toString(i));
        }
    }

    function test_RevertWhen_FeedIsMissing() public {
        vm.expectRevert(BellwetherLadder.BadFeed.selector);
        new BellwetherLadder(Feed(address(0), MAX_AGE, address(0)));
        vm.expectRevert(BellwetherLadder.BadFeed.selector);
        new BellwetherLadder(Feed(ETH_USD, 0, address(0)));
        vm.expectRevert(BellwetherLadder.BadFeed.selector);
        new BellwetherLadder(Feed(ETH_USD, MAX_AGE, alice));
    }

    /*//////////////////////////////////////////////////////////////
                                  RUNGS
    //////////////////////////////////////////////////////////////*/

    function test_SmallRungsFallAndAreRecorded() public {
        for (uint256 i; i < 6; ++i) {
            uint256 k = _answer(i);
            _commitRung(alice, i, k, alice, bytes32(i));
            _next();
            ladder.revealRung(i, k, alice, bytes32(i));
            BellwetherLadder.Rung memory r = ladder.rungOf(i);
            assertEq(r.k, k);
            assertEq(r.recipient, alice);
            assertEq(r.finalAt, block.timestamp + 1 days);
        }
        assertEq(ladder.highestFallenBits(), 32);
        assertEq(ladder.signal(), 0, "rungs below 160 bits never raise the signal");
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.NoReward.selector, 5));
        ladder.claimReward(5);
    }

    function test_RevealNeedsACommitmentFromAnEarlierBlock() public {
        uint256 k = _answer(3);
        vm.expectRevert(BellwetherLadder.NoCommitment.selector);
        ladder.revealRung(3, k, alice, "s");
        _commitRung(alice, 3, k, alice, "s");
        vm.expectRevert(BellwetherLadder.SameBlock.selector);
        ladder.revealRung(3, k, alice, "s");
        bytes32 hash = ladder.rungHash(3, k, alice, "s");
        vm.expectRevert(BellwetherLadder.AlreadyCommitted.selector);
        ladder.commit(hash);
        _next();
        // The commitment binds the recipient and salt.
        vm.expectRevert(BellwetherLadder.NoCommitment.selector);
        ladder.revealRung(3, k, bob, "s");
        vm.expectRevert(BellwetherLadder.ZeroAddress.selector);
        ladder.revealRung(3, k, address(0), "s");
        ladder.revealRung(3, k, alice, "s");
    }

    function test_RevertWhen_RungDoesNotExist() public {
        _commitRung(alice, 20, 1, alice, "x");
        _next();
        vm.expectRevert(BellwetherCurves.NoSuchCurve.selector);
        ladder.revealRung(20, 1, alice, "x");
    }

    function test_HighestFallenRungNeverGoesDown() public {
        // highestFallenBits is slot 5: as if a 176 bit rung had fallen.
        vm.store(address(ladder), bytes32(uint256(5)), bytes32(uint256(176)));
        uint256 k = _answer(5);
        _commitRung(alice, 5, k, alice, "s");
        _next();
        ladder.revealRung(5, k, alice, "s");
        assertEq(ladder.highestFallenBits(), 176);
        assertEq(ladder.signal(), 2);
    }

    function test_WrongAnswersAreRefused() public {
        uint256 k = _answer(3);
        (, uint256 n,,,,) = BellwetherCurves.rung(3);
        uint256[4] memory wrong = [k + 1, 0, n, n + k];
        for (uint256 j; j < 4; ++j) {
            _commitRung(alice, 3, wrong[j], alice, "w");
        }
        _next();
        for (uint256 j; j < 4; ++j) {
            vm.expectRevert(BellwetherLadder.WrongAnswer.selector);
            ladder.revealRung(3, wrong[j], alice, "w");
        }
        assertEq(ladder.rungOf(3).k, 0);
    }

    function test_EarliestCommitmentWinsWithinTheWindow() public {
        uint256 k = _answer(4);
        _commitRung(alice, 4, k, alice, "a");
        _commitRung(bob, 4, k, bob, "b");
        _next();
        // Bob reveals first, then Alice, whose commitment is earlier, takes the rung.
        ladder.revealRung(4, k, bob, "b");
        assertEq(ladder.rungOf(4).recipient, bob);
        ladder.revealRung(4, k, alice, "a");
        assertEq(ladder.rungOf(4).recipient, alice);
        // Bob revealing again changes nothing.
        ladder.revealRung(4, k, bob, "b");
        assertEq(ladder.rungOf(4).recipient, alice);
    }

    function test_CopierSeeingTheRevealCannotWin() public {
        uint256 k = _answer(4);
        _commitRung(alice, 4, k, alice, "a");
        _next();
        ladder.revealRung(4, k, alice, "a");
        // Bob copies k from the reveal: his commitment is necessarily later.
        _commitRung(bob, 4, k, bob, "b");
        _next();
        ladder.revealRung(4, k, bob, "b");
        assertEq(ladder.rungOf(4).recipient, alice);
        // A wrong k after the fall is refused, and nothing is taken once the window closes.
        _commitRung(bob, 4, k + 1, bob, "c");
        _next();
        vm.expectRevert(BellwetherLadder.WrongAnswer.selector);
        ladder.revealRung(4, k + 1, bob, "c");
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.RungFinal.selector, 4));
        ladder.revealRung(4, k, alice, "a");
    }

    /*//////////////////////////////////////////////////////////////
                                 REWARDS
    //////////////////////////////////////////////////////////////*/

    /// 240 bits takes the whole remaining pot, like 224: the last warning before secp256k1 itself (256).
    function test_SharesFollowTheRewardTable() public view {
        uint256[20] memory expected = [uint256(0), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 10, 15, 20, 30, 100, 100, 0];
        for (uint256 i; i < 20; ++i) {
            assertEq(ladder.sharePercent(BellwetherCurves.rungBits(i)), expected[i], vm.toString(i));
        }
    }

    function test_RewardIsAShareOfThePotCappedInUsdAt144And160() public {
        uint256 price = _price();
        uint256 cap144 = 904e18 * 1e18 / price;
        uint256 cap160 = 231_000e18 * 1e18 / price;
        // A pot whose 10% share is twice the 160-bit cap at the live price, so both caps bind.
        uint256 pot = 20 * cap160;
        vm.deal(address(this), pot);
        ladder.donate{value: pot}();
        assertLt(cap144, pot * 5 / 100);
        // The caps in USD, read back without the contract's formula: within 1 USD of 904 and 231,000.
        assertApproxEqAbs(cap144 * price / 1e36, 904, 1);
        assertApproxEqAbs(cap160 * price / 1e36, 231_000, 1);
        assertEq(ladder.rewardOf(12), cap144, "144: capped at 904 USD");
        assertEq(ladder.rewardOf(13), cap160, "160: capped at 231,000 USD");
        assertEq(ladder.rewardOf(14), pot * 15 / 100);
        assertEq(ladder.rewardOf(15), pot * 20 / 100);
        assertEq(ladder.rewardOf(16), pot * 30 / 100);
        assertEq(ladder.rewardOf(17), pot);
        assertEq(ladder.rewardOf(18), pot);
        assertEq(ladder.rewardOf(19), 0);
        assertEq(ladder.rewardOf(11), 0);
    }

    function test_SmallPotPaysTheShareBelowTheCap() public {
        vm.deal(address(this), 0.01 ether);
        ladder.donate{value: 0.01 ether}();
        assertEq(ladder.rewardOf(12), 0.0005 ether);
        assertEq(ladder.rewardOf(13), 0.001 ether);
    }

    function test_StaleOrMissingPriceStopsCappedRewards() public {
        vm.deal(address(ladder), 1 ether);
        vm.warp(block.timestamp + MAX_AGE + 1 days);
        vm.expectRevert(BellwetherLadder.NoPrice.selector);
        ladder.rewardOf(12);
        // Uncapped rungs do not read the feed, nor does an empty share.
        assertEq(ladder.rewardOf(14), 0.15 ether);
        vm.deal(address(ladder), 0);
        assertEq(ladder.rewardOf(12), 0);
    }

    function test_ClaimPaysTheWinnerOnceAfterTheWindow() public {
        vm.deal(address(this), 10 ether);
        ladder.donate{value: 10 ether}();
        uint64 finalAt = uint64(block.timestamp + 1 days);
        _fall(14, alice, finalAt);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.NotFinal.selector, finalAt));
        ladder.claimReward(14);
        vm.warp(finalAt);
        vm.prank(bob);
        assertEq(ladder.claimReward(14), 1.5 ether);
        assertEq(alice.balance, 1.5 ether);
        assertEq(address(ladder).balance, 8.5 ether);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.AlreadyClaimed.selector, 14));
        ladder.claimReward(14);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.NotFallen.selector, 15));
        ladder.claimReward(15);
    }

    function test_EmptyPotLeavesTheRewardClaimableLater() public {
        _fall(15, alice, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.NoReward.selector, 15));
        ladder.claimReward(15);
        vm.deal(address(this), 1 ether);
        ladder.donate{value: 1 ether}();
        assertEq(ladder.claimReward(15), 0.2 ether);
    }

    function test_RefusingRecipientIsOwedAndOwedEthIsNotThePot() public {
        Refusing refusing = new Refusing();
        vm.deal(address(this), 10 ether);
        ladder.donate{value: 10 ether}();
        _fall(17, address(refusing), uint64(block.timestamp));
        assertEq(ladder.claimReward(17), 10 ether);
        assertEq(ladder.owed(address(refusing)), 10 ether);
        assertEq(ladder.totalOwed(), 10 ether);
        assertEq(ladder.potBalance(), 0, "owed ETH is not drawn by other rewards");
        assertEq(ladder.rewardOf(16), 0);
        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        ladder.release(address(refusing));
        refusing.setOpen();
        ladder.release(address(refusing));
        assertEq(address(refusing).balance, 10 ether);
        assertEq(ladder.totalOwed(), 0);
        vm.expectRevert(BellwetherLadder.NothingOwed.selector);
        ladder.release(address(refusing));
    }

    function test_ReentrantRecipientIsOwedInstead() public {
        Reclaiming r = new Reclaiming();
        r.set(ladder, 15);
        vm.deal(address(this), 10 ether);
        ladder.donate{value: 10 ether}();
        _fall(14, address(r), uint64(block.timestamp));
        _fall(15, alice, uint64(block.timestamp));
        assertEq(ladder.claimReward(14), 1.5 ether);
        assertEq(ladder.owed(address(r)), 1.5 ether, "the nested claim reverted, so the payment failed");
        assertFalse(ladder.rungOf(15).claimed);
        assertEq(ladder.claimReward(15), 1.7 ether, "20% of what is left after the owed share");
    }

    /// For any pot, owed total and rung, the reward fits in the ETH the pot can draw on.
    function testFuzz_RewardNeverExceedsThePot(uint96 balance, uint96 owedTotal, uint8 index) public {
        index = uint8(bound(index, 0, 19));
        vm.deal(address(ladder), uint256(balance) + owedTotal);
        // totalOwed is slot 4.
        vm.store(address(ladder), bytes32(uint256(4)), bytes32(uint256(owedTotal)));
        assertEq(ladder.potBalance(), balance);
        assertLe(ladder.rewardOf(index), balance);
    }

    function test_AnyoneCanFundThePot() public {
        vm.deal(alice, 2 ether);
        vm.expectEmit(address(ladder));
        emit BellwetherLadder.Received(alice, 1 ether);
        vm.prank(alice);
        ladder.donate{value: 1 ether}();
        vm.prank(alice);
        (bool ok,) = address(ladder).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(ladder.potBalance(), 2 ether);
    }

    /*//////////////////////////////////////////////////////////////
                               SPEED TESTS
    //////////////////////////////////////////////////////////////*/

    function _point(uint256 p, bytes32 seed) internal returns (uint256 x, uint256 y) {
        string[] memory cmd = new string[](5);
        cmd[0] = "python3";
        cmd[1] = "-I";
        cmd[2] = "tools/bellwether/h2c.py";
        cmd[3] = vm.toString(p);
        cmd[4] = vm.toString(uint256(seed));
        (x, y) = abi.decode(vm.ffi(cmd), (uint256, uint256));
    }

    function _seed(uint256 id, uint256 openBlock) internal view returns (bytes32) {
        bytes32 h = keccak256(abi.encode("robinhood l2 block", openBlock + ladder.SEED_DELAY()));
        return keccak256(abi.encode(keccak256("bellwether.speed"), address(ladder), id, h));
    }

    /// @dev Opens and seals a test of `bits`; returns its id, curve and the reference point.
    function _sealed(uint256 bits) internal returns (uint256 id, uint256 curve, uint256 qx, uint256 qy) {
        uint256 openBlock = _l2Now();
        id = ladder.openTest(bits);
        _l2(openBlock + ladder.SEED_DELAY() + 1);
        bytes32 seed = _seed(id, openBlock);
        curve = uint256(seed) % 8;
        (uint256 p,,,) = BellwetherCurves.speedCurve(bits, curve);
        (qx, qy) = _point(p, seed);
        ladder.sealTest(id, qy);
    }

    /// @dev Puts the fixture point k * G of the test's curve in place of the sealed point, so a known answer
    /// exists. _tests is slot 9; a SpeedTest is bits, curve, openBlock, openedAt, sealSeq | sealedAt, took | solver |
    /// qx | qy, so qx and qy are its fourth and fifth slots.
    function _plant(uint256 id, uint256 bits, uint256 curve) internal returns (uint256 k) {
        uint256 row = (bits - 144) / 16 * 8 + curve;
        string memory path = string.concat(".speed[", vm.toString(row), "]");
        assertEq(vm.parseJsonUint(fixtures, string.concat(path, ".bits")), bits);
        assertEq(vm.parseJsonUint(fixtures, string.concat(path, ".index")), curve);
        k = vm.parseJsonUint(fixtures, string.concat(path, ".k"));
        bytes32 base = keccak256(abi.encode(id, uint256(9)));
        vm.store(
            address(ladder), bytes32(uint256(base) + 3), bytes32(vm.parseJsonUint(fixtures, string.concat(path, ".qx")))
        );
        vm.store(
            address(ladder), bytes32(uint256(base) + 4), bytes32(vm.parseJsonUint(fixtures, string.concat(path, ".qy")))
        );
        BellwetherLadder.SpeedTest memory t = ladder.testOf(id);
        assertEq(t.qx, vm.parseJsonUint(fixtures, string.concat(path, ".qx")));
        assertEq(t.qy, vm.parseJsonUint(fixtures, string.concat(path, ".qy")));
        assertEq(t.bits, bits);
        assertEq(t.curve, curve);
        assertEq(t.solver, address(0));
    }

    function test_SealedPointMatchesTheReference() public {
        for (uint256 b = 144; b <= 176; b += 16) {
            for (uint256 j; j < 3; ++j) {
                (uint256 id, uint256 curve, uint256 qx, uint256 qy) = _sealed(b);
                BellwetherLadder.SpeedTest memory t = ladder.testOf(id);
                assertEq(t.curve, curve);
                assertEq(t.qx, qx);
                assertEq(t.qy, qy);
                assertEq(t.sealedAt, block.timestamp);
                _l2(_l2Now() + 10);
            }
        }
    }

    function test_EitherRootSealsTheSamePoint() public {
        uint256 openBlock = _l2Now();
        uint256 id = ladder.openTest(160);
        _l2(openBlock + ladder.SEED_DELAY() + 1);
        bytes32 seed = _seed(id, openBlock);
        (uint256 p,,,) = BellwetherCurves.speedCurve(160, uint256(seed) % 8);
        (uint256 qx, uint256 qy) = _point(p, seed);
        vm.expectRevert(BellwetherLadder.BadPoint.selector);
        ladder.sealTest(id, qy + 1);
        vm.expectRevert(BellwetherLadder.BadPoint.selector);
        ladder.sealTest(id, p + qy);
        ladder.sealTest(id, p - qy);
        assertEq(ladder.testOf(id).qx, qx);
        assertEq(ladder.testOf(id).qy, qy);
        vm.expectRevert(BellwetherLadder.AlreadySealed.selector);
        ladder.sealTest(id, qy);
    }

    function test_SealWindowFollowsTheBlockHashes() public {
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.BadSize.selector, 150));
        ladder.openTest(150);
        vm.expectRevert(abi.encodeWithSelector(BellwetherLadder.NoSuchTest.selector, 1));
        ladder.sealTest(1, 1);
        uint256 openBlock = _l2Now();
        uint256 id = ladder.openTest(144);
        uint256 target = openBlock + ladder.SEED_DELAY();
        _l2(target);
        vm.expectRevert(BellwetherLadder.TooSoon.selector);
        ladder.sealTest(id, 1);
        _l2(target + 257);
        vm.expectRevert(BellwetherLadder.Expired.selector);
        ladder.sealTest(id, 1);
        // The last block that still has the hash.
        _l2(target + 256);
        bytes32 seed = _seed(id, openBlock);
        (uint256 p,,,) = BellwetherCurves.speedCurve(144, uint256(seed) % 8);
        (, uint256 qy) = _point(p, seed);
        ladder.sealTest(id, qy);
    }

    function test_SpeedTestsRaiseTheSignal() public {
        uint8[3] memory levels = [1, 2, 3];
        for (uint256 i; i < 3; ++i) {
            uint256 bits = 144 + 16 * i;
            (uint256 id, uint256 curve,,) = _sealed(bits);
            uint256 k = _plant(id, bits, curve);
            vm.prank(alice);
            ladder.commit(ladder.speedHash(id, k, alice, "s"));
            _next();
            vm.warp(vm.getBlockTimestamp() + 3 hours);
            ladder.answerTest(id, k, alice, "s");
            assertEq(ladder.signal(), levels[i]);
            assertEq(ladder.fastestSeconds(bits), 3 hours);
            assertEq(ladder.fastestSolver(bits), alice);
            assertEq(ladder.testOf(id).solver, alice);
            vm.expectRevert(BellwetherLadder.AlreadyPassed.selector);
            ladder.answerTest(id, k, alice, "s");
        }
    }

    function test_SpeedAnswerRules() public {
        (uint256 id, uint256 curve,,) = _sealed(144);
        // A commitment made before the seal cannot count: the point was not known yet.
        uint256 openBlock = _l2Now();
        uint256 id2 = ladder.openTest(144);
        ladder.commit(ladder.speedHash(id2, 7, alice, "early"));
        _l2(openBlock + ladder.SEED_DELAY() + 1);
        bytes32 seed = _seed(id2, openBlock);
        uint256 curve2 = uint256(seed) % 8;
        (uint256 p,,,) = BellwetherCurves.speedCurve(144, curve2);
        (, uint256 qy) = _point(p, seed);
        ladder.sealTest(id2, qy);
        _plant(id2, 144, curve2);
        _next();
        vm.expectRevert(BellwetherLadder.CommittedBeforeSeal.selector);
        ladder.answerTest(id2, 7, alice, "early");

        uint256 k = _plant(id, 144, curve);
        ladder.commit(ladder.speedHash(id, k + 1, alice, "w"));
        ladder.commit(ladder.speedHash(id, k, alice, "s"));
        vm.expectRevert(BellwetherLadder.SameBlock.selector);
        ladder.answerTest(id, k, alice, "s");
        _next();
        vm.expectRevert(BellwetherLadder.WrongAnswer.selector);
        ladder.answerTest(id, k + 1, alice, "w");
        vm.expectRevert(BellwetherLadder.ZeroAddress.selector);
        ladder.answerTest(id, k, address(0), "s");
        vm.warp(block.timestamp + 1 days + 1);
        vm.expectRevert(BellwetherLadder.Expired.selector);
        ladder.answerTest(id, k, alice, "s");
        assertEq(ladder.signal(), 0);
        uint256 unsealed = ladder.openTest(176);
        vm.expectRevert(BellwetherLadder.NotSealed.selector);
        ladder.answerTest(unsealed, 1, alice, "s");
    }

    function test_SpeedSignalNeverGoesDown() public {
        uint256[2] memory sizes = [uint256(176), 144];
        for (uint256 i; i < 2; ++i) {
            (uint256 id, uint256 curve,,) = _sealed(sizes[i]);
            uint256 k = _plant(id, sizes[i], curve);
            ladder.commit(ladder.speedHash(id, k, alice, "s"));
            _next();
            ladder.answerTest(id, k, alice, "s");
        }
        assertEq(ladder.signal(), 3);
    }

    /// The clock runs from the opening: sealing late, after the point was known, does not shorten the time.
    function test_TimeCountsFromTheOpening() public {
        uint256 openBlock = _l2Now();
        uint256 opened = vm.getBlockTimestamp();
        uint256 id = ladder.openTest(160);
        _l2(openBlock + 200);
        vm.warp(opened + 1 hours);
        bytes32 seed = _seed(id, openBlock);
        uint256 curve = uint256(seed) % 8;
        (uint256 p,,,) = BellwetherCurves.speedCurve(160, curve);
        (, uint256 qy) = _point(p, seed);
        ladder.sealTest(id, qy);
        uint256 k = _plant(id, 160, curve);
        ladder.commit(ladder.speedHash(id, k, alice, "s"));
        _next();
        ladder.answerTest(id, k, alice, "s");
        assertEq(ladder.testOf(id).took, 1 hours);
        assertEq(ladder.fastestSeconds(160), 1 hours);
    }

    function test_AnswerWindowEndsOneDayAfterTheOpening() public {
        uint256 opened = vm.getBlockTimestamp();
        (uint256 id, uint256 curve,,) = _sealed(144);
        uint256 k = _plant(id, 144, curve);
        ladder.commit(ladder.speedHash(id, k, alice, "s"));
        _next();
        vm.warp(opened + 1 days);
        ladder.answerTest(id, k, alice, "s");
        assertEq(ladder.testOf(id).took, 1 days);

        opened = vm.getBlockTimestamp();
        (id, curve,,) = _sealed(144);
        k = _plant(id, 144, curve);
        ladder.commit(ladder.speedHash(id, k, alice, "s"));
        _next();
        vm.warp(opened + 1 days + 1);
        vm.expectRevert(BellwetherLadder.Expired.selector);
        ladder.answerTest(id, k, alice, "s");
    }

    function test_FastestKeepsTheShortestTime() public {
        uint256[2] memory waits = [uint256(5 hours), 2 hours];
        for (uint256 i; i < 2; ++i) {
            (uint256 id, uint256 curve,,) = _sealed(160);
            uint256 k = _plant(id, 160, curve);
            address solver = i == 0 ? alice : bob;
            ladder.commit(ladder.speedHash(id, k, solver, "s"));
            _next();
            vm.warp(vm.getBlockTimestamp() + waits[i]);
            ladder.answerTest(id, k, solver, "s");
        }
        assertEq(ladder.fastestSeconds(160), 2 hours);
        assertEq(ladder.fastestSolver(160), bob);
    }

    /*//////////////////////////////////////////////////////////////
                                 SIGNAL
    //////////////////////////////////////////////////////////////*/

    function test_RungThresholdsOfTheSignal() public {
        uint256[6] memory bits = [uint256(144), 159, 160, 176, 192, 256];
        uint8[6] memory level = [0, 0, 1, 2, 3, 3];
        for (uint256 i; i < 6; ++i) {
            // highestFallenBits is slot 5.
            vm.store(address(ladder), bytes32(uint256(5)), bytes32(bits[i]));
            assertEq(ladder.signal(), level[i], vm.toString(bits[i]));
        }
    }
}
