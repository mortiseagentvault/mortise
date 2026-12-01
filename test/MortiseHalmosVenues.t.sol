// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Action, Plan} from "../src/interfaces/IMortise.sol";
import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {DcaModule} from "../src/modules/DcaModule.sol";

/// @notice Exposes the Gate's swap check, which execute and trigger run after an action's calls.
contract GateSwapProbe is MortiseGate {
    function checkSwap(address vault, address actor, Plan memory p, uint256[] memory before, uint256[] memory afterward)
        external
        view
    {
        _checkSwap(_key(vault), actor, p, before, afterward);
    }
}

/// @notice Symbolic proofs with Halmos for open trading's swap rule, the deposit router's fee rules and the DCA
/// schedule: every check_
/// function holds for all values of its arguments. Neither needs chain state; the fork tests cover deposits,
/// valuation and DCA runs through the Gate against real venues.
/// @custom:halmos --loop 2
contract MortiseHalmosVenuesTest is Test {
    address internal constant GATE = address(0x6a7e);
    address internal constant OWNER = address(0x0e1);
    address internal constant FEE_RECIPIENT = address(0xfee);
    uint256 internal constant MAX_FEE_BPS = 50;
    uint256 internal constant FEE_RAISE_DELAY = 7 days;
    uint256 internal constant FEE_APPLY_WINDOW = 7 days;

    address internal constant VAULT = address(0x1001);
    address internal constant TOKEN_IN = address(0x2001);
    address internal constant TOKEN_OUT = address(0x2002);

    MortiseDepositRouter internal router;
    DcaModule internal dca;
    GateSwapProbe internal probe;

    function setUp() public {
        router = new MortiseDepositRouter(
            GATE, OWNER, FEE_RECIPIENT, 10, 0, new address[](0), new MortiseDepositRouter.Feed[](0)
        );
        dca = new DcaModule();
        probe = new GateSwapProbe();
        vm.prank(VAULT);
        probe.onInstall("");
    }

    /*//////////////////////////////////////////////////////////////
                              OPEN TRADING
    //////////////////////////////////////////////////////////////*/

    /// @notice A swap passes only if the vault spent the input and received the output, and then: with a floor
    /// set, only at or above it, whether the actor's floor is open or not; with no floor, only for an actor
    /// with an open floor and only if the pair has no rate the other way either.
    function check_OpenFloorWaivesOnlyAMissingFloor(
        address actor,
        bool open,
        uint128 rate,
        uint128 reverseRate,
        uint96 inBefore,
        uint96 inAfter,
        uint96 outBefore,
        uint96 outAfter
    ) public {
        vm.startPrank(VAULT);
        probe.setMinRate(TOKEN_IN, TOKEN_OUT, rate);
        probe.setMinRate(TOKEN_OUT, TOKEN_IN, reverseRate);
        probe.setOpenFloor(actor, open);
        vm.stopPrank();

        Plan memory p;
        p.tokens = new address[](2);
        p.tokens[0] = TOKEN_IN;
        p.tokens[1] = TOKEN_OUT;
        p.isSwap = true;
        p.swapIn = TOKEN_IN;
        p.swapOut = TOKEN_OUT;
        uint256[] memory before = new uint256[](2);
        uint256[] memory afterward = new uint256[](2);
        (before[0], before[1], afterward[0], afterward[1]) = (inBefore, outBefore, inAfter, outAfter);

        (bool ok,) =
            address(probe).staticcall(abi.encodeCall(GateSwapProbe.checkSwap, (VAULT, actor, p, before, afterward)));
        bool settled = inAfter < inBefore && outAfter > outBefore;
        uint256 spent = settled ? uint256(inBefore) - inAfter : 0;
        uint256 received = settled ? uint256(outAfter) - outBefore : 0;
        bool expected = settled && (rate == 0 ? open && reverseRate == 0 : received * 1e36 >= spent * rate);
        assert(ok == expected);
    }

    /*//////////////////////////////////////////////////////////////
                                ROUTER FEE
    //////////////////////////////////////////////////////////////*/

    /// @notice Through any two fee changes by anyone, at any increasing times, with or without anyone applying a
    /// waiting raise, the fee never passes 50 bps.
    function check_FeeNeverPassesTheMaximum(
        address caller1,
        uint256 fee1,
        address caller2,
        uint256 fee2,
        uint64 t1,
        uint64 t2,
        uint64 t3,
        uint64 t4,
        bool apply1,
        bool apply2
    ) public {
        vm.assume(t1 <= t2 && t2 <= t3 && t3 <= t4);
        _change(caller1, fee1, t1, t2, apply1);
        _change(caller2, fee2, t3, t4, apply2);
        assert(router.feeBps() <= MAX_FEE_BPS);
        assert(router.pendingFeeAt() == 0 || router.pendingFeeBps() <= MAX_FEE_BPS);
    }

    /// @notice A raise takes effect only after the full delay and before it lapses; otherwise the old fee stands.
    function check_FeeRaiseWaitsSevenDays(uint256 newFee, uint32 wait) public {
        uint256 old = router.feeBps();
        vm.assume(newFee > old && newFee <= MAX_FEE_BPS);
        uint256 start = block.timestamp;
        vm.prank(OWNER);
        router.setFee(newFee);
        assert(router.feeBps() == old);
        vm.warp(start + wait);
        (bool ok,) = address(router).call(abi.encodeCall(MortiseDepositRouter.applyFee, ()));
        if (wait < FEE_RAISE_DELAY || wait > FEE_RAISE_DELAY + FEE_APPLY_WINDOW) {
            assert(!ok);
            assert(router.feeBps() == old);
        } else {
            assert(ok);
            assert(router.feeBps() == newFee);
        }
    }

    /// @notice Lowering the fee takes effect at once and cancels any raise still waiting.
    function check_FeeLowerIsImmediateAndCancelsARaise(uint256 raise, uint256 lower, uint32 wait) public {
        uint256 old = router.feeBps();
        vm.assume(raise > old && raise <= MAX_FEE_BPS && lower <= old);
        vm.prank(OWNER);
        router.setFee(raise);
        vm.prank(OWNER);
        router.setFee(lower);
        assert(router.feeBps() == lower);
        vm.warp(block.timestamp + wait);
        (bool ok,) = address(router).call(abi.encodeCall(MortiseDepositRouter.applyFee, ()));
        assert(!ok);
        assert(router.feeBps() == lower);
    }

    /// @notice Only the owner changes the fee or its recipient.
    function check_OnlyTheOwnerSetsTheFee(address caller, uint256 fee, address recipient) public {
        vm.assume(caller != OWNER);
        uint256 before = router.feeBps();
        vm.prank(caller);
        (bool ok1,) = address(router).call(abi.encodeCall(MortiseDepositRouter.setFee, (fee)));
        vm.prank(caller);
        (bool ok2,) = address(router).call(abi.encodeCall(MortiseDepositRouter.setFeeRecipient, (recipient)));
        assert(!ok1 && !ok2);
        assert(router.feeBps() == before && router.feeRecipient() == FEE_RECIPIENT);
    }

    /*//////////////////////////////////////////////////////////////
                                   DCA
    //////////////////////////////////////////////////////////////*/

    /// @notice A run happens only when its keeper triggers it, when due and while runs are left. It proposes exactly the stored action,
    /// uses up one run, and sets the next run strictly in the future, at most one interval after the later
    /// of the due time and now, so a late trigger never lets missed runs pile up.
    function check_DcaRunsOnlyWhenDueAndCountsDown(
        address adapter,
        bytes32 word,
        address keeper,
        address caller,
        uint64 interval,
        uint64 nextAt,
        uint32 runsLeft,
        uint64 now_
    ) public {
        vm.warp(now_);
        Action memory action = Action(adapter, abi.encode(word));
        bytes memory state = abi.encode(DcaModule.Plan(action, keeper, interval, nextAt, runsLeft));
        (bool ok, bytes memory ret) = address(dca).call(abi.encodeCall(DcaModule.propose, (address(0), caller, state)));
        if (!ok) return;

        assert(caller == keeper);
        assert(runsLeft > 0 && interval > 0 && now_ >= nextAt);
        (Action[] memory actions, bytes memory nextState) = abi.decode(ret, (Action[], bytes));
        assert(actions.length == 1);
        assert(actions[0].adapter == adapter && keccak256(actions[0].data) == keccak256(action.data));
        DcaModule.Plan memory next = abi.decode(nextState, (DcaModule.Plan));
        assert(next.runsLeft == runsLeft - 1);
        assert(next.interval == interval && next.action.adapter == adapter && next.keeper == keeper);
        assert(next.nextAt > now_);
        uint256 later = nextAt > now_ ? nextAt : now_;
        assert(next.nextAt <= later + interval);
    }

    /// @notice A plan triggered by anyone but its keeper, with no runs left, with no interval, or not yet due,
    /// never runs.
    function check_DcaRefusesWhenNotRunnable(
        address adapter,
        address keeper,
        address caller,
        uint64 interval,
        uint64 nextAt,
        uint32 runsLeft,
        uint64 now_
    ) public {
        vm.assume(caller != keeper || runsLeft == 0 || interval == 0 || now_ < nextAt);
        vm.warp(now_);
        bytes memory state = abi.encode(DcaModule.Plan(Action(adapter, ""), keeper, interval, nextAt, runsLeft));
        (bool ok,) = address(dca).call(abi.encodeCall(DcaModule.propose, (address(0), caller, state)));
        assert(!ok);
    }

    /// @dev Any caller tries a fee change at one time, and anyone may try to apply a waiting raise later.
    function _change(address caller, uint256 fee, uint64 setAt, uint64 applyAt, bool applyNow)
        private
        returns (bool set, bool applied)
    {
        vm.warp(setAt);
        vm.prank(caller);
        (set,) = address(router).call(abi.encodeCall(MortiseDepositRouter.setFee, (fee)));
        vm.warp(applyAt);
        if (applyNow) (applied,) = address(router).call(abi.encodeCall(MortiseDepositRouter.applyFee, ()));
    }
}
