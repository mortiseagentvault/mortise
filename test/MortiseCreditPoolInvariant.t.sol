// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MortiseCreditPool} from "../src/MortiseCreditPool.sol";
import {CreditNotes, CreditPoolLocal} from "./CreditNotes.sol";

/// @notice Anyone doing anything the fixture has a signature or a secret for, in any order.
contract CreditHandler is CreditNotes {
    mapping(uint256 index => Signed[]) private _states;
    /// @notice How many times each action went through, over all runs that share this contract.
    mapping(bytes32 action => uint256) public done;
    uint256 public collected;
    mapping(address owner => bool) private _frozen;

    constructor(MortiseCreditPool pool_, address[] memory owners_) {
        pool = pool_;
        owners = owners_;
        json = vm.readFile("test/fixtures/credit.json");
        for (uint256 i; i < owners_.length; ++i) {
            Fixture memory f = _fixture(i);
            for (uint256 k; k <= LAST; ++k) {
                _states[i].push(f.states[k]);
            }
        }
    }

    function deposit() external {
        uint256 index = pool.count();
        if (index == owners.length || _frozen[owners[index]]) return;
        _deposit(owners[index], index);
        ++done["deposit"];
    }

    /// @dev One call in four, since a closing ends the note's play.
    function close(uint256 index, uint256 k, uint256 rare) external {
        if (rare % 4 != 0) return;
        (index, k) = (index % owners.length, k % (LAST + 1));
        Signed storage s = _states[index][k];
        vm.prank(owners[index]);
        try pool.close(index, uint64(s.amount - s.cost), s.closeSignature) {
            ++done["close"];
        } catch {}
    }

    function escape(uint256 index, uint256 k) external {
        (index, k) = (index % owners.length, k % (LAST + 1));
        Signed memory s = _states[index][k];
        vm.prank(owners[index]);
        try pool.escape(index, _state(s), s.signature) {
            ++done["escape"];
        } catch {}
    }

    /// @dev Half of the answers are one the open escape has a place for.
    function answer(uint256 index, uint256 k, bool aim) external {
        (index, k) = (index % owners.length, k % (LAST + 1));
        MortiseCreditPool.Escape memory e = pool.escapeOf(index);
        if (aim) {
            bytes32 place = k % 2 == 0 ? e.next : e.current;
            for (uint256 i; i <= LAST; ++i) {
                if (_states[index][i].current == place) k = i;
            }
        }
        try pool.answer(index, _states[index][k].secret) {
            ++done["answer"];
        } catch {}
    }

    function finish(uint256 index) external {
        try pool.finish(index % owners.length) {
            ++done["finish"];
        } catch {}
    }

    function expire(uint256 index) external {
        try pool.expire(index % owners.length) {
            ++done["expire"];
        } catch {}
    }

    function collect() external {
        collected += pool.earned();
        pool.collect();
    }

    function wait_(uint256 time) external {
        vm.warp(block.timestamp + bound(time, 1 hours, 10 days));
    }

    /// @dev The token refuses an owner, or takes it back.
    function freeze(uint256 index, bool frozen) external {
        address owner = owners[index % owners.length];
        vm.store(TOKEN, keccak256(abi.encode(owner, uint256(6))), bytes32(uint256(frozen ? 1 : 0)));
        _frozen[owner] = frozen;
        ++done["freeze"];
    }

    function claim(uint256 index) external {
        address owner = owners[index % owners.length];
        if (pool.owed(owner) == 0) return;
        try pool.claim(owner) {
            ++done["claim"];
        } catch {}
    }
}

/// forge-config: default.invariant.runs = 200
/// forge-config: default.invariant.depth = 120
contract MortiseCreditPoolInvariantTest is CreditPoolLocal {
    CreditHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new CreditHandler(pool, owners);
        targetContract(address(handler));
    }

    /// @dev The pool holds exactly its open notes, what owners are owed and what the server has yet to collect.
    function invariant_NotesAreCovered() public view {
        uint256 open;
        uint256 owed;
        for (uint256 i; i < owners.length; ++i) {
            MortiseCreditPool.Note memory n = pool.noteOf(i);
            MortiseCreditPool.Escape memory e = pool.escapeOf(i);
            open += n.amount;
            owed += pool.owed(owners[i]);
            assertLe(n.most, n.amount, "most");
            assertLe(e.payout, n.most, "payout");
            if (n.owner == address(0)) assertEq(e.due, 0, "an escape without a note");
        }
        assertEq(_balance(address(pool)), open + owed + pool.earned(), "covered");
    }

    /// @dev Money goes to the server or back to the owner who put it in, and nobody gets more than that.
    function invariant_NobodyGetsMore() public view {
        uint256 paid = _balance(server);
        assertEq(paid, handler.collected(), "the server gets what it earned");
        for (uint256 i; i < owners.length; ++i) {
            assertLe(_balance(owners[i]), AMOUNT, "an owner");
            paid += _balance(owners[i]);
        }
        assertEq(paid + _balance(address(pool)), pool.count() * AMOUNT, "nothing is lost");
    }
}

/// @notice One note played to the end by a side that cheats, against one that keeps to its rules.
contract MortiseCreditPoolGameTest is CreditPoolLocal {
    Signed[] internal states;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 0);
        Signed[] memory s = _fixture(0).states;
        for (uint256 k; k <= LAST; ++k) {
            states.push(s[k]);
        }
    }

    function _escape(uint256 k) internal {
        Signed memory s = states[k];
        vm.prank(alice);
        pool.escape(0, _state(s), s.signature);
    }

    /// @dev The owner holds `n` signed sessions, and with `extra` one more that was served but never signed for. It
    /// escapes from any states, in any order. A server that answers with what it was shown is never short.
    function testFuzz_CheatingOwnerGainsNothing(uint256 n, bool extra, uint256 plays) public {
        n = bound(n, 0, extra ? LAST - 1 : LAST);
        uint256 shown = extra ? n + 1 : n;
        uint256 owed = AMOUNT - _left(states[n]) + (extra ? states[n + 1].cost : 0);
        for (uint256 i; i < 32; ++i) {
            uint256 k = (plays >> (8 * i)) % 256 % (n + 1);
            _escape(k);
            if (k + 1 < shown) {
                pool.answer(0, states[k + 1].secret);
                continue;
            }
            if (k < shown) pool.answer(0, states[k].secret);
            break;
        }
        if (pool.escapeOf(0).due == 0) {
            vm.warp(pool.noteOf(0).expiry + 1);
            pool.expire(0);
        } else {
            vm.warp(block.timestamp + WINDOW);
            pool.finish(0);
        }
        assertGe(pool.earned(), owed, "the server got what it served");
    }

    /// @dev An owner that escapes from its latest state gets all of it, whatever secrets the server has been shown.
    /// If it had just shown one more, for a session it says was never served, it loses a cap at most.
    function testFuzz_CheatingServerTakesACapAtMost(uint256 n, bool extra, uint256 tries) public {
        n = bound(n, 0, LAST);
        _escape(n);
        uint256 shown = extra ? n + 1 : n;
        for (uint256 i; i < 32 && shown != 0; ++i) {
            bytes32 secret = states[(tries >> (8 * i)) % 256 % shown].secret;
            try pool.answer(0, secret) {} catch {}
        }
        vm.warp(block.timestamp + WINDOW);
        pool.finish(0);
        assertGe(_balance(alice), _left(states[n]) - (extra ? CAP : 0), "a cap at most");
    }
}
