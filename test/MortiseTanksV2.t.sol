// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {MortiseGasTanks, MortiseGasTank} from "../src/MortiseGasTanks.sol";
import {MortiseExitTanks, MortiseExitTank} from "../src/MortiseExitTanks.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

/// @notice Gas and exit tanks deployed for Lock v2: they pay a v2 vault's ops in each signing mode, take v2 guardians
/// as guardians, halt while a v2 recovery is pending, and the exit tank pays the way out of it.
contract MortiseTanksV2Test is QuantumLockV2Base {
    uint128 internal constant PER_OP = 0.01 ether;
    uint128 internal constant DAILY = 0.05 ether;

    MortiseGasTanks internal tanks;
    MortiseExitTanks internal exitTanks;
    uint32 internal today;

    function setUp() public override {
        super.setUp();
        MortiseRootValidator ecdsaValidator = new MortiseRootValidator();
        MortiseSigner ecdsaSigner = new MortiseSigner(address(ecdsaValidator));
        MortiseTimelock ecdsaTimelock =
            new MortiseTimelock(address(gate), address(ecdsaValidator), address(subVaults), address(ecdsaSigner));
        tanks = new MortiseGasTanks(
            address(gate), address(ecdsaValidator), address(lock), address(ecdsaTimelock), address(timelock)
        );
        exitTanks = new MortiseExitTanks(
            address(gate),
            address(subVaults),
            address(ecdsaValidator),
            address(lock),
            address(ecdsaTimelock),
            address(timelock),
            address(tanks),
            address(new MortisePauseGuard(address(gate)))
        );
        today = uint32(block.timestamp / 1 days);
    }

    function _tank(address v, string memory hssName, string memory slhName) internal returns (address t) {
        t = tanks.createTank(v);
        vm.deal(address(this), 1 ether);
        (bool ok,) = t.call{value: 1 ether}("");
        assertTrue(ok, "fill failed");
        _rootRunsWith(
            v,
            _single(address(tanks), abi.encodeCall(MortiseGasTanks.setLimits, (PER_OP, DAILY))),
            hssName,
            0,
            0,
            slhName,
            ""
        );
    }

    function _tankOp(address v, address t, bytes memory callData, string memory hssName, string memory slhName)
        internal
        returns (PackedUserOperation memory op)
    {
        op = _op(v, callData);
        op.accountGasLimits = bytes32((uint256(3_000_000) << 128) | uint256(300_000));
        op.paymasterAndData = abi.encodePacked(t, uint128(150_000), uint128(0), today);
        op = _signOp(op, rootPk, hssName, 0, 1, slhName);
    }

    function test_TankPaysV2VaultOps() public {
        address slhOnly = factory.createVault(_v2Root(root, "", "owner-slh"), 2);
        vm.deal(slhOnly, 1 ether);
        address hssTank = _tank(vault, "owner", "");
        address slhTank = _tank(slhOnly, "", "owner-slh");

        uint256 vaultEth = vault.balance;
        uint256 tankEth = MortiseGasTank(payable(hssTank)).balance();
        _handle(_tankOp(vault, hssTank, _setAgent(makeAddr("a")), "owner", ""), "");
        assertTrue(gate.isAgent(vault, makeAddr("a")), "HSS vault op ran");
        assertEq(vault.balance, vaultEth, "the vault paid nothing");
        assertLt(MortiseGasTank(payable(hssTank)).balance(), tankEth, "the tank paid");

        vaultEth = slhOnly.balance;
        _handle(_tankOp(slhOnly, slhTank, _setAgent(makeAddr("b")), "", "owner-slh"), "");
        assertTrue(gate.isAgent(slhOnly, makeAddr("b")), "SLH-DSA vault op ran");
        assertEq(slhOnly.balance, vaultEth, "the vault paid nothing");
    }

    function test_ExitTankPaysTheV2RecoveryCancel() public {
        address exit = exitTanks.createTank(vault);
        vm.deal(address(this), 1 ether);
        (bool ok,) = exit.call{value: 1 ether}("");
        assertTrue(ok, "fill failed");
        _rootRuns(
            vault,
            _single(address(exitTanks), abi.encodeCall(MortiseExitTanks.setLimits, (PER_OP, DAILY))),
            "owner",
            0,
            0
        );
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        vm.prank(vault);
        lock.setGuardians(guardians, 1, 7 days);
        vm.prank(guardian);
        lock.approveRecovery(vault, _v2Root(makeAddr("new root"), "recovered", ""));
        assertTrue(lock.hasPendingRecovery(vault), "pending");

        _handle(
            _tankOp(vault, exit, _setAgent(makeAddr("a")), "owner", ""),
            abi.encodeWithSelector(
                IEntryPoint.FailedOpWithRevert.selector,
                0,
                "AA33 reverted",
                abi.encodeWithSelector(MortiseExitTank.NotAnExit.selector)
            )
        );
        uint256 vaultEth = vault.balance;
        _handle(
            _tankOp(vault, exit, _lockCall(abi.encodeCall(MortiseQuantumLockV2.cancelRecovery, ())), "owner", ""), ""
        );
        assertFalse(lock.hasPendingRecovery(vault), "cancelled, paid by the exit tank");
        assertEq(vault.balance, vaultEth, "the vault paid nothing");
    }

    function test_V2GuardianFreezesAndRecoveryHalts() public {
        _tank(vault, "owner", "");
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        vm.prank(vault);
        lock.setGuardians(guardians, 1, 7 days);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(MortiseGasTanks.NotAllowed.selector, makeAddr("stranger")));
        tanks.freeze(vault);
        vm.prank(guardian);
        tanks.freeze(vault);
        assertTrue(tanks.tankOf(vault).frozen, "frozen by a lock v2 guardian");

        assertFalse(tanks.isHalted(vault), "not halted yet");
        vm.prank(guardian);
        lock.approveRecovery(vault, _v2Root(makeAddr("new root"), "recovered", ""));
        assertTrue(tanks.isHalted(vault), "halted while a lock v2 recovery is pending");
    }
}
