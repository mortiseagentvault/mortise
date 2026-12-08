// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BellwetherCheck} from "../src/BellwetherCheck.sol";
import {BellwetherGuard, IBellwetherSignal, IPauseGuardWatcher} from "../src/BellwetherGuard.sol";
import {CreatorFeeSplitter, IPonsFeeEscrow, IPonsLaunchFactory} from "../src/CreatorFeeSplitter.sol";

/// @dev A signal source and a pause recorder for the symbolic guard checks only; the fork tests run the guard
/// against a real ladder and the live MortisePauseGuard.
contract SignalSource is IBellwetherSignal {
    uint8 public level;

    function set(uint8 l) external {
        level = l;
    }

    function signal() external view returns (uint8) {
        return level;
    }
}

contract PauseRecorder is IPauseGuardWatcher {
    mapping(address vault => uint256) public pauses;

    function pause(address vault) external {
        ++pauses[vault];
    }
}

/// @notice Symbolic checks for Bellwether: the answer checker's input guards for every curve, base point, target
/// and scalar (the double-and-add itself is covered by the differential vectors in BellwetherCheckTest), and the
/// splitter's arithmetic and access rules (paths that reach Pons are covered by the fork tests), and the guard's
/// trigger rule.
contract BellwetherHalmosTest is Test {
    address internal constant ESCROW = address(0xE5C);
    address internal constant FACTORY = address(0xFAC);
    address internal constant TOKEN = address(0x70C);
    address internal constant LAUNCH = address(0x1A0);
    address internal constant POT = address(0x907);
    CreatorFeeSplitter internal splitter;

    function setUp() public {
        splitter = new CreatorFeeSplitter(IPonsFeeEscrow(ESCROW), IPonsLaunchFactory(FACTORY), TOKEN, LAUNCH, POT);
    }

    /// For every amount the two shares add up to the claim, the pot gets floor(10%) and nothing reverts.
    function check_SplitIsExact(uint256 claimed) public view {
        (uint256 toPot, uint256 toLaunch) = splitter.splitOf(claimed);
        assert(toPot + toLaunch == claimed);
        assert(toPot == claimed / 10);
        // The launch wallet gets 90% plus the rounding remainder, which is below 10 wei.
        assert(toLaunch == toPot * 9 + claimed % 10);
    }

    function check_ReceiveOnlyFromTheEscrow(address sender, uint256 value) public {
        vm.assume(sender != ESCROW);
        vm.deal(sender, value);
        vm.prank(sender);
        (bool ok, bytes memory ret) = address(splitter).call{value: value}("");
        assert(!ok && bytes4(ret) == CreatorFeeSplitter.NotEscrow.selector);
    }

    function check_OnlyLaunchAnnounces(address caller, address to) public {
        vm.assume(caller != LAUNCH);
        vm.prank(caller);
        (bool ok, bytes memory ret) = address(splitter).call(abi.encodeCall(CreatorFeeSplitter.announceMove, (to)));
        assert(!ok && bytes4(ret) == CreatorFeeSplitter.NotLaunch.selector);
    }

    function check_OnlyLaunchCancelsOrExecutes(address caller, address to, bool execute) public {
        vm.assume(caller != LAUNCH);
        vm.assume(to != address(0) && to != address(splitter));
        vm.prank(LAUNCH);
        splitter.announceMove(to);
        vm.warp(block.timestamp + 365 days);
        vm.prank(caller);
        (bool ok, bytes memory ret) = address(splitter)
            .call(
                execute
                    ? abi.encodeCall(CreatorFeeSplitter.executeMove, ())
                    : abi.encodeCall(CreatorFeeSplitter.cancelMove, ())
            );
        assert(!ok && bytes4(ret) == CreatorFeeSplitter.NotLaunch.selector);
        assert(splitter.pendingRecipient() == to);
    }

    /// Any execution before the full 30 days fails, whatever the start time and however close to the end.
    function check_MoveWaitsThirtyDays(uint64 start, uint64 waited, address to) public {
        vm.assume(start < type(uint64).max / 2);
        vm.assume(waited < 30 days);
        vm.assume(to != address(0) && to != address(splitter));
        vm.warp(start);
        vm.prank(LAUNCH);
        splitter.announceMove(to);
        assert(splitter.moveAt() == uint64(start) + 30 days);
        vm.warp(uint256(start) + waited);
        vm.prank(LAUNCH);
        (bool ok, bytes memory ret) = address(splitter).call(abi.encodeCall(CreatorFeeSplitter.executeMove, ()));
        // The revert must be the wait itself, not the later call to the factory.
        assert(!ok && bytes4(ret) == CreatorFeeSplitter.TooEarly.selector);
        assert(splitter.pendingRecipient() == to);
    }

    function check_AnnounceRejectsZeroAndSelf(bool self) public {
        address to = self ? address(splitter) : address(0);
        vm.prank(LAUNCH);
        (bool ok, bytes memory ret) = address(splitter).call(abi.encodeCall(CreatorFeeSplitter.announceMove, (to)));
        assert(!ok && bytes4(ret) == CreatorFeeSplitter.BadRecipient.selector);
    }

    function check_RejectsScalarOutsideTheGroup(
        uint256 p,
        uint256 n,
        uint256 gx,
        uint256 gy,
        uint256 px,
        uint256 py,
        uint256 k
    ) public pure {
        vm.assume(k == 0 || k >= n);
        assert(!BellwetherCheck.check(p, n, gx, gy, px, py, k));
    }

    function check_RejectsTargetOffTheCurve(
        uint256 p,
        uint256 n,
        uint256 gx,
        uint256 gy,
        uint256 px,
        uint256 py,
        uint256 k
    ) public pure {
        vm.assume(p != 0);
        vm.assume(px >= p || py >= p || mulmod(py, py, p) != addmod(mulmod(mulmod(px, px, p), px, p), 7, p));
        assert(!BellwetherCheck.check(p, n, gx, gy, px, py, k));
    }

    function check_RejectsBaseOffTheCurve(
        uint256 p,
        uint256 n,
        uint256 gx,
        uint256 gy,
        uint256 px,
        uint256 py,
        uint256 k
    ) public pure {
        vm.assume(p != 0);
        vm.assume(gx >= p || gy >= p || mulmod(gy, gy, p) != addmod(mulmod(mulmod(gx, gx, p), gx, p), 7, p));
        assert(!BellwetherCheck.check(p, n, gx, gy, px, py, k));
    }

    /// A vault is paused only when the signal reaches its level, at most once per signal level, never for a level
    /// it did not choose, and only levels 0 to 2 can be set.
    function check_GuardTriggersOnlyAtTheChosenLevel(address vault, uint8 level, uint8 s1, uint8 s2) public {
        SignalSource source = new SignalSource();
        PauseRecorder recorder = new PauseRecorder();
        BellwetherGuard guard = new BellwetherGuard(source, recorder);
        vm.prank(vault);
        (bool set,) = address(guard).call(abi.encodeCall(BellwetherGuard.setLevel, (level)));
        assert(set == (level <= 2));
        source.set(s1);
        (bool first,) = address(guard).call(abi.encodeCall(BellwetherGuard.trigger, (vault)));
        assert(first == (set && level != 0 && s1 >= level));
        assert(recorder.pauses(vault) == (first ? 1 : 0));
        source.set(s2);
        (bool second,) = address(guard).call(abi.encodeCall(BellwetherGuard.trigger, (vault)));
        uint8 last = first ? s1 : 0;
        assert(second == (set && level != 0 && s2 >= level && s2 > last));
        assert(recorder.pauses(vault) == (first ? 1 : 0) + (second ? 1 : 0));
    }
}
