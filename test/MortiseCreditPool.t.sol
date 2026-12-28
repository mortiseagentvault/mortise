// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Blake2s} from "../src/Blake2s.sol";
import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";
import {CreditPoolLocal} from "./CreditNotes.sol";

contract MortiseCreditPoolTest is CreditPoolLocal {
    function setUp() public override {
        super.setUp();
        _deposit(alice, 0);
        _deposit(bob, 1);
    }

    function _escape(uint256 index, uint256 k) internal {
        Signed memory s = _fixture(index).states[k];
        vm.prank(owners[index]);
        pool.escape(index, _state(s), s.signature);
    }

    function _secret(uint256 index, uint256 k) internal view returns (bytes32) {
        return _fixture(index).states[k].secret;
    }

    /// @dev The live USDG's own freeze: its mapping of frozen addresses is at slot 6.
    function _freeze(address who, bool frozen) internal {
        vm.store(TOKEN, keccak256(abi.encode(who, uint256(6))), bytes32(uint256(frozen ? 1 : 0)));
        (bool sent, bytes memory why) = TOKEN.call(abi.encodeCall(IERC20.transfer, (who, 0)));
        assertEq(sent, !frozen, "the token's own check");
        if (frozen) assertEq(bytes4(why), bytes4(keccak256("AddressFrozen()")));
    }

    /// @dev Everything left the pool or is earned, and the open notes are covered.
    function _assertBooks(uint256 open) internal view {
        assertEq(_balance(address(pool)), open + pool.earned(), "books");
    }

    /*//////////////////////////////////////////////////////////////
                         THE PROOF PROGRAM'S HASHES
    //////////////////////////////////////////////////////////////*/

    function test_Blake2sVectors() public view {
        string memory vectors = vm.readFile("test/fixtures/blake2s.json");
        for (uint256 i; i < 17; ++i) {
            string memory at = string.concat("[", vm.toString(i), "]");
            bytes memory data = vm.parseJsonBytes(vectors, string.concat(at, ".data"));
            assertEq(Blake2s.hash(data), vm.parseJsonBytes32(vectors, string.concat(at, ".digest")));
        }
    }

    function test_HashesAreTheProofPrograms() public view {
        for (uint256 index; index < 2; ++index) {
            Fixture memory f = _fixture(index);
            Signed memory first = f.states[0];
            assertEq(pool.startOf(first.current, first.next, first.blind), f.start, "start");
            assertEq(pool.leafOf(index), f.leaf, "leaf");
            for (uint256 k; k <= LAST; ++k) {
                Signed memory s = f.states[k];
                assertEq(pool.nullifierOf(s.secret), s.current, "nullifier");
                assertEq(pool.signedOf(f.leaf, _state(s)), s.signed, "signed state");
            }
        }
    }

    /// @dev The tree is built from the events alone: a leaf is the event's fields and the pool's domain.
    function test_TheEventGivesTheLeaf() public {
        bytes32 start = _fixture(2).start;
        deal(TOKEN, owners[2], AMOUNT);
        vm.startPrank(owners[2]);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        vm.recordLogs();
        pool.deposit(AMOUNT, start);
        vm.stopPrank();
        Vm.Log memory log = vm.getRecordedLogs()[0];
        assertEq(log.topics[0], MortiseCreditPool.Deposited.selector);
        (bytes32 s, uint64 amount, uint48 expiry) = abi.decode(log.data, (bytes32, uint64, uint48));
        bytes memory leaf = abi.encodePacked("cr.leaf.", pool.DOMAIN(), log.topics[2], s, _le(amount), _le(expiry));
        assertEq(Blake2s.hash(abi.encodePacked(leaf, _le(uint256(log.topics[1])))), pool.leafOf(2));
    }

    /// @dev Integers past 32 bits, and an index past a byte, reach the leaf whole.
    function test_LeafOfLargeNumbers() public {
        MortiseCreditPool big = new MortiseCreditPool(
            TOKEN, SLH_DSA, server, pool.SIGNING_KEY(), pool.PROOF_KEY(), 1, type(uint64).max, TERM, WINDOW
        );
        uint64 amount = 0x0102030405060708;
        vm.warp(0x0102030405);
        // The slot of count.
        vm.store(address(big), bytes32(uint256(4)), bytes32(uint256(0x0f0e0)));
        assertEq(big.count(), 0x0f0e0, "count's slot");
        deal(TOKEN, alice, amount);
        vm.startPrank(alice);
        IERC20(TOKEN).approve(address(big), amount);
        uint256 index = big.deposit(amount, keccak256("start"));
        vm.stopPrank();
        bytes32 owner = bytes32(uint256(uint160(alice)));
        bytes memory leaf = abi.encodePacked("cr.leaf.", big.DOMAIN(), owner, keccak256("start"));
        assertEq(
            big.leafOf(index),
            Blake2s.hash(abi.encodePacked(leaf, _le(amount), _le(block.timestamp + TERM), _le(index))),
            "leaf"
        );
    }

    /// @dev A state's amount and cost past 32 bits.
    function test_SignedStateOfLargeNumbers() public view {
        MortiseCreditPool.State memory s = MortiseCreditPool.State(
            0x0102030405060708, 0x1112131415161718, keccak256("blind"), keccak256("current"), keccak256("next")
        );
        bytes32 leaf = keccak256("leaf");
        bytes32 state = Blake2s.hash(abi.encodePacked("cr.state", _le(s.amount), leaf, s.blind, s.current, s.next));
        assertEq(
            pool.signedOf(leaf, s),
            Blake2s.hash(abi.encodePacked("cr.sign.", _le(s.cost), pool.DOMAIN(), state)),
            "signed state"
        );
    }

    function _le(uint256 value) internal pure returns (bytes memory out) {
        out = new bytes(8);
        for (uint256 i; i < 8; ++i) {
            out[i] = bytes1(uint8(value >> (8 * i)));
        }
    }

    /*//////////////////////////////////////////////////////////////
                                CLOSING
    //////////////////////////////////////////////////////////////*/

    function test_CloseAtWhatIsLeft() public {
        Signed memory s = _fixture(0).states[LAST];
        uint64 left = _left(s);
        assertEq(left, AMOUNT - 700_000 - CAP - 1_350_000);
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Settled(0, alice, left, AMOUNT - left);
        vm.prank(alice);
        pool.close(0, left, s.closeSignature);
        assertEq(_balance(alice), left, "the owner is paid");
        assertEq(pool.earned(), AMOUNT - left, "the server earned the rest");
        _assertBooks(AMOUNT);

        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Collected(AMOUNT - left);
        pool.collect();
        assertEq(_balance(server), AMOUNT - left, "collected");
        _assertBooks(AMOUNT);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NoNote.selector, 0));
        pool.close(0, left, s.closeSignature);
    }

    function test_CloseNeedsTheOwnerAndTheServersWord() public {
        Signed memory s = _fixture(0).states[LAST];
        uint64 left = _left(s);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NotOwner.selector, 0));
        pool.close(0, left, s.closeSignature);

        vm.startPrank(alice);
        vm.expectRevert(MortiseCreditPool.BadSignature.selector);
        pool.close(0, left + 1, s.closeSignature);
        vm.expectRevert(MortiseCreditPool.BadAmount.selector);
        pool.close(0, AMOUNT + 1, s.closeSignature);
        // A state's signature is not a closing's, whatever it signs.
        vm.expectRevert(MortiseCreditPool.BadSignature.selector);
        pool.close(0, left, s.signature);
        vm.stopPrank();

        // Nor is one note's closing another's, at the same payout.
        vm.prank(bob);
        vm.expectRevert(MortiseCreditPool.BadSignature.selector);
        pool.close(1, left, s.closeSignature);
    }

    /// @dev A closing agreed on stays good while an escape is open, and after one was cancelled.
    function test_CloseBeatsAnEscape() public {
        _escape(0, 2);
        pool.answer(0, _secret(0, 3));
        _escape(0, LAST);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        pool.close(0, _left(s), s.closeSignature);
        assertEq(_balance(alice), _left(s));
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NoEscape.selector, 0));
        pool.finish(0);
        _assertBooks(AMOUNT);
    }

    /// @dev A closing agreed on before does not give back what a cancelled escape cost.
    function test_CloseAboveTheMost() public {
        Signed memory s = _fixture(0).states[1];
        _escape(0, 2);
        pool.answer(0, _secret(0, 3));
        assertGt(_left(s), pool.noteOf(0).most, "above");
        vm.prank(alice);
        vm.expectRevert(MortiseCreditPool.BadAmount.selector);
        pool.close(0, _left(s), s.closeSignature);
    }

    /*//////////////////////////////////////////////////////////////
                                ESCAPING
    //////////////////////////////////////////////////////////////*/

    function test_EscapeFromTheLatestState() public {
        Signed memory s = _fixture(0).states[LAST];
        uint48 due = uint48(block.timestamp) + WINDOW;
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Escaped(0, s.current, s.next, _left(s), due);
        _escape(0, LAST);

        // Every secret an honest session showed proves nothing here.
        for (uint256 k; k < LAST; ++k) {
            bytes32 secret = _secret(0, k);
            vm.expectRevert(MortiseCreditPool.WrongSecret.selector);
            pool.answer(0, secret);
        }
        vm.warp(due - 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.TooEarly.selector, due));
        pool.finish(0);
        vm.warp(due);
        bytes32 late = _secret(0, LAST);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.TooLate.selector, due));
        pool.answer(0, late);
        pool.finish(0);
        assertEq(_balance(alice), _left(s));
        _assertBooks(AMOUNT);
    }

    function test_EscapeBeforeAnySession() public {
        _escape(0, 0);
        vm.warp(block.timestamp + WINDOW);
        pool.finish(0);
        assertEq(_balance(alice), AMOUNT);
        assertEq(pool.earned(), 0);
        _assertBooks(AMOUNT);
    }

    /// @dev State k is stale once state k + 1 was spent: its secret cancels the escape and costs a cap.
    function test_StaleEscapeIsCancelled() public {
        for (uint256 k; k + 1 < LAST; ++k) {
            _escape(0, k);
            bytes32 secret = _secret(0, k + 1);
            vm.expectEmit(address(pool));
            emit MortiseCreditPool.Cancelled(0, secret, uint64(AMOUNT - CAP * (k + 1)));
            pool.answer(0, secret);
            assertEq(pool.escapeOf(0).due, 0, "cancelled");
            assertEq(pool.noteOf(0).most, AMOUNT - CAP * (k + 1), "a cap less");
        }
        // The true state still pays, up to that most.
        _escape(0, LAST);
        uint64 most = AMOUNT - 3 * CAP;
        assertLt(most, _left(_fixture(0).states[LAST]));
        vm.warp(block.timestamp + WINDOW);
        pool.finish(0);
        assertEq(_balance(alice), most);
        _assertBooks(AMOUNT);
    }

    /// @dev A state spent on a session the server never signed for: one cap less, once.
    function test_SpentStateIsCutOnce() public {
        _escape(0, LAST);
        bytes32 secret = _secret(0, LAST);
        uint64 payout = _left(_fixture(0).states[LAST]) - CAP;
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Cut(0, secret, payout);
        pool.answer(0, secret);
        vm.expectRevert(MortiseCreditPool.WrongSecret.selector);
        pool.answer(0, secret);
        vm.warp(block.timestamp + WINDOW);
        pool.finish(0);
        assertEq(_balance(alice), payout);
        _assertBooks(AMOUNT);
    }

    /// @dev Both secrets, the older first: the cut goes with the escape, and only the cancelling costs a cap.
    function test_CutThenCancelled() public {
        _escape(0, 1);
        pool.answer(0, _secret(0, 1));
        assertEq(pool.escapeOf(0).payout, _left(_fixture(0).states[1]) - CAP, "cut");
        pool.answer(0, _secret(0, 2));
        assertEq(pool.escapeOf(0).due, 0, "cancelled");
        assertEq(pool.noteOf(0).most, AMOUNT - CAP, "one cap");
    }

    function test_OneEscapeAtATime() public {
        _escape(0, 1);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.EscapeOpen.selector, 0));
        pool.escape(0, _state(s), s.signature);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NotOwner.selector, 0));
        pool.escape(0, _state(s), s.signature);
    }

    /// @dev Any field but the true one, a missing signature, or another note's state.
    function testFuzz_OpeningIsExact(uint256 k, uint256 field, uint256 change) public {
        k = bound(k, 0, LAST);
        Signed memory s = _fixture(0).states[k];
        MortiseCreditPool.State memory open = _state(s);
        field = bound(field, 0, 5);
        change = bound(change, 1, type(uint64).max);
        if (field == 0) open.amount ^= uint64(change);
        else if (field == 1) open.cost ^= uint64(change);
        else if (field == 2) open.blind ^= bytes32(change);
        else if (field == 3) open.current ^= bytes32(change);
        else if (field == 4) open.next ^= bytes32(change);
        else if (k != 0) s.signature = "";
        else s.signature = hex"00";
        vm.prank(alice);
        vm.expectRevert(
            field == 5 && k == 0 || k != 0 && field != 5
                ? MortiseCreditPool.BadSignature.selector
                : MortiseCreditPool.BadOpening.selector
        );
        pool.escape(0, open, s.signature);

        Signed memory other = _fixture(1).states[k];
        vm.prank(alice);
        vm.expectRevert(k == 0 ? MortiseCreditPool.BadOpening.selector : MortiseCreditPool.BadSignature.selector);
        pool.escape(0, _state(other), other.signature);
    }

    /*//////////////////////////////////////////////////////////////
                            EXPIRY AND SERVER
    //////////////////////////////////////////////////////////////*/

    function test_ExpiredNoteGoesToTheServer() public {
        uint256 expiry = pool.noteOf(0).expiry;
        assertEq(expiry, START_TIME + TERM);
        vm.warp(expiry);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NotExpired.selector, 0));
        pool.expire(0);
        // The last second to escape: the escape then outlives the expiry.
        _escape(1, LAST);
        vm.warp(expiry + 1);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.Expired.selector, 0));
        pool.escape(0, _state(s), s.signature);
        pool.expire(0);
        assertEq(pool.earned(), AMOUNT);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.EscapeOpen.selector, 1));
        pool.expire(1);
        vm.warp(expiry + WINDOW);
        pool.finish(1);
        assertEq(_balance(bob), _left(_fixture(1).states[LAST]));
        _assertBooks(0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCreditPool.NoNote.selector, 0));
        pool.expire(0);
    }

    /// @dev A closing agreed on holds past the expiry, until someone expires the note.
    function test_CloseAfterExpiry() public {
        vm.warp(START_TIME + TERM + 1);
        test_CloseAtWhatIsLeft();
    }

    /*//////////////////////////////////////////////////////////////
                           A TOKEN THAT REFUSES
    //////////////////////////////////////////////////////////////*/

    /// @dev A frozen owner holds up neither the server's money nor its own.
    function test_FrozenOwnerIsOwed() public {
        _escape(0, LAST);
        _freeze(alice, true);
        vm.warp(block.timestamp + WINDOW);
        uint64 left = _left(_fixture(0).states[LAST]);
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Held(alice, left);
        pool.finish(0);
        assertEq(pool.owed(alice), left, "owed");
        assertEq(pool.earned(), AMOUNT - left, "earned");
        pool.collect();
        assertEq(_balance(server), AMOUNT - left, "collected");
        assertEq(_balance(address(pool)), AMOUNT + left, "kept for alice");
        vm.expectRevert();
        pool.claim(alice);

        _freeze(alice, false);
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Claimed(alice, left);
        pool.claim(alice);
        assertEq(_balance(alice), left, "claimed");
        pool.claim(alice);
        assertEq(_balance(alice), left, "once");
        _assertBooks(AMOUNT);
    }

    /// @dev Whoever finishes an escape cannot starve the transfer to make the payout owed instead of paid.
    function testFuzz_LittleGasPaysOrReverts(uint256 gas) public {
        _escape(0, 0);
        vm.warp(block.timestamp + WINDOW);
        (bool done,) = address(pool).call{gas: bound(gas, 20_000, 400_000)}(abi.encodeCall(pool.finish, (0)));
        assertEq(pool.owed(alice), 0, "never owed");
        assertEq(_balance(alice), done ? AMOUNT : 0, "paid, or nothing happened");
    }

    function test_FrozenOwnerCloses() public {
        _freeze(alice, true);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        pool.close(0, _left(s), s.closeSignature);
        assertEq(pool.owed(alice), _left(s));
    }

    /// @dev USDG paused: an agreed closing is still taken, so the note cannot expire meanwhile.
    function test_CloseWhilePaused() public {
        // Its pause flag sits above an address at slot 4.
        bytes32 before = vm.load(TOKEN, bytes32(uint256(4)));
        vm.store(TOKEN, bytes32(uint256(4)), before | bytes32(uint256(1 << 160)));
        vm.expectRevert(bytes4(keccak256("ContractPaused()")));
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        IERC20(TOKEN).transfer(alice, 0);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        pool.close(0, _left(s), s.closeSignature);
        assertEq(pool.owed(alice), _left(s), "owed");
        vm.store(TOKEN, bytes32(uint256(4)), before);
        pool.claim(alice);
        assertEq(_balance(alice), _left(s), "claimed");
        _assertBooks(AMOUNT);
    }

    /// @dev Two notes of one owner, both refused by the token: it is owed both.
    function test_OwedForTwoNotes() public {
        deal(TOKEN, alice, AMOUNT);
        vm.startPrank(alice);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        Signed memory first = _fixture(2).states[0];
        uint256 index = pool.deposit(AMOUNT, _fixture(2).start);
        pool.escape(index, _state(first), "");
        vm.stopPrank();
        _escape(0, LAST);
        _freeze(alice, true);
        vm.warp(block.timestamp + WINDOW);
        pool.finish(0);
        pool.finish(index);
        uint256 both = AMOUNT + _left(_fixture(0).states[LAST]);
        assertEq(pool.owed(alice), both, "both");
        _freeze(alice, false);
        pool.claim(alice);
        assertEq(_balance(alice), both, "paid both");
        _assertBooks(AMOUNT);
    }

    function test_FrozenServerHoldsUpItselfAlone() public {
        _freeze(server, true);
        Signed memory s = _fixture(0).states[LAST];
        vm.prank(alice);
        pool.close(0, _left(s), s.closeSignature);
        assertEq(_balance(alice), _left(s));
        vm.expectRevert();
        pool.collect();
        assertEq(pool.earned(), AMOUNT - _left(s));
    }

    /*//////////////////////////////////////////////////////////////
                                DEPOSITS
    //////////////////////////////////////////////////////////////*/

    function test_StopRefusesDepositsOnly() public {
        vm.expectRevert(MortiseCreditPool.NotServer.selector);
        pool.stop();
        vm.prank(server);
        vm.expectEmit(address(pool));
        emit MortiseCreditPool.Stopped();
        pool.stop();
        vm.prank(alice);
        vm.expectRevert(MortiseCreditPool.DepositsStopped.selector);
        pool.deposit(AMOUNT, bytes32(uint256(1)));
        test_CloseAtWhatIsLeft();
    }

    function test_DepositBounds() public {
        vm.startPrank(alice);
        vm.expectRevert(MortiseCreditPool.BadAmount.selector);
        pool.deposit(CAP - 1, bytes32(uint256(1)));
        vm.expectRevert(MortiseCreditPool.BadAmount.selector);
        pool.deposit(LIMIT + 1, bytes32(uint256(1)));
        // No allowance is left: nothing is taken and no note is made.
        vm.expectRevert();
        pool.deposit(AMOUNT, bytes32(uint256(1)));
        assertEq(pool.count(), 2);
    }

    /// @dev The same start would share its secrets. Another owner's copy of it is its own business.
    function test_StartIsUsedOnce() public {
        bytes32 start = _fixture(0).start;
        deal(TOKEN, alice, AMOUNT);
        vm.startPrank(alice);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        vm.expectRevert(MortiseCreditPool.UsedStart.selector);
        pool.deposit(AMOUNT, start);
        vm.stopPrank();
        deal(TOKEN, bob, AMOUNT);
        vm.startPrank(bob);
        IERC20(TOKEN).approve(address(pool), AMOUNT);
        assertEq(pool.deposit(AMOUNT, start), 2);
        vm.stopPrank();
        assertNotEq(pool.leafOf(2), pool.leafOf(0));
    }

    function test_FullPool() public {
        vm.store(address(pool), bytes32(uint256(4)), bytes32(uint256((1 << 20) - 1)));
        deal(TOKEN, alice, 2 * AMOUNT);
        vm.startPrank(alice);
        IERC20(TOKEN).approve(address(pool), 2 * AMOUNT);
        assertEq(pool.deposit(AMOUNT, keccak256("the last")), (1 << 20) - 1);
        vm.expectRevert(MortiseCreditPool.PoolFull.selector);
        pool.deposit(AMOUNT, keccak256("one more"));
    }

    function test_BadConfig() public {
        bytes32 k = bytes32(uint256(1));
        address no = address(0);
        _refused(no, SLH_DSA, server, k, k, CAP, LIMIT, TERM, WINDOW);
        _refused(TOKEN, no, server, k, k, CAP, LIMIT, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, no, k, k, CAP, LIMIT, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, server, 0, k, CAP, LIMIT, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, 0, CAP, LIMIT, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, k, 0, LIMIT, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, k, CAP, CAP - 1, TERM, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, k, CAP, LIMIT, WINDOW, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, k, CAP, LIMIT, 365 days + 1, WINDOW);
        _refused(TOKEN, SLH_DSA, server, k, k, CAP, LIMIT, TERM, 5 days - 1);
        new MortiseCreditPool(TOKEN, SLH_DSA, server, k, k, CAP, CAP, 365 days, 5 days);
    }

    function _refused(
        address token,
        address verifier,
        address to,
        bytes32 signingKey,
        bytes32 proofKey,
        uint64 cap,
        uint64 limit,
        uint48 term,
        uint48 window
    ) internal {
        vm.expectRevert(MortiseCreditPool.BadConfig.selector);
        new MortiseCreditPool(token, verifier, to, signingKey, proofKey, cap, limit, term, window);
    }
}
