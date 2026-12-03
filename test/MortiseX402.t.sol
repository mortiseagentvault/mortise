// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseX402Escrow} from "../src/MortiseX402Escrow.sol";
import {X402Adapter} from "../src/adapters/X402Adapter.sol";
import {LiveVault} from "./LiveVault.sol";

/// @notice The two transferWithAuthorization forms of USDG on Robinhood Chain (EIP-3009).
interface IUsdg3009 {
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;

    function cancelAuthorization(address authorizer, bytes32 nonce, bytes calldata signature) external;
}

/// @notice X402Adapter and MortiseX402Escrow against the live Gate and the real USDG on Robinhood Chain: an agent
/// funds a payment, and a facilitator collects it with transferWithAuthorization, the escrow signing by ERC-1271.
contract MortiseX402ForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 128560000;

    MortiseX402Escrow internal escrow;
    X402Adapter internal x402;
    address internal server;
    address internal facilitator;

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        escrow = new MortiseX402Escrow(USDG);
        x402 = new X402Adapter(address(GATE), address(escrow));
        server = makeAddr("x402 server");
        facilitator = makeAddr("facilitator");
        deal(USDG, vault, 100e6);
        _enableAgent(address(x402));
        _listMarket(address(x402), _addr(server));
        _setCap(USDG, 50e6);
    }

    function _pay(uint256 value, bytes32 nonce) internal returns (uint256 validBefore) {
        validBefore = vm.getBlockTimestamp() + 10 minutes;
        _run(address(x402), abi.encode(server, value, uint256(0), validBefore, nonce));
    }

    function _collect(uint256 value, uint256 validBefore, bytes32 nonce) internal {
        vm.prank(facilitator);
        IUsdg3009(USDG).transferWithAuthorization(address(escrow), server, value, 0, validBefore, nonce, hex"");
    }

    function test_PayAndServerCollects() public {
        uint256 validBefore = _pay(2e6, keccak256("n1"));
        assertEq(IERC20(USDG).balanceOf(address(escrow)), 2e6, "payment funded");
        assertEq(GATE.cap(vault, agent, USDG).used, 2e6, "charged to the USDG cap");
        assertEq(IERC20(USDG).allowance(vault, address(escrow)), 0, "no allowance left");

        _collect(2e6, validBefore, keccak256("n1"));
        assertEq(IERC20(USDG).balanceOf(server), 2e6, "server paid by the escrow");
        assertEq(IERC20(USDG).balanceOf(address(escrow)), 0, "nothing left in the escrow");

        vm.warp(validBefore);
        vm.expectRevert(abi.encodeWithSelector(MortiseX402Escrow.AlreadyPaid.selector, keccak256("n1")));
        escrow.reclaim(keccak256("n1"));
    }

    function test_ServerCollectsWithTheVrsForm() public {
        uint256 validBefore = _pay(1e6, keccak256("n2"));
        vm.prank(facilitator);
        IUsdg3009(USDG)
            .transferWithAuthorization(
                address(escrow), server, 1e6, 0, validBefore, keccak256("n2"), 0, bytes32(0), bytes32(0)
            );
        assertEq(IERC20(USDG).balanceOf(server), 1e6, "paid through the v, r, s form");
    }

    function test_UncollectedPaymentComesBack() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        uint256 validBefore = _pay(3e6, keccak256("n3"));
        vm.expectRevert(abi.encodeWithSelector(MortiseX402Escrow.StillOpen.selector, validBefore));
        escrow.reclaim(keccak256("n3"));

        vm.warp(validBefore);
        vm.prank(makeAddr("anyone"));
        escrow.reclaim(keccak256("n3"));
        assertEq(IERC20(USDG).balanceOf(vault), before, "value back to the vault");
        vm.expectRevert(abi.encodeWithSelector(MortiseX402Escrow.AlreadyClosed.selector, keccak256("n3")));
        escrow.reclaim(keccak256("n3"));
    }

    function test_RevertWhen_ServerAsksForMoreOrForAnotherRecipient() public {
        uint256 validBefore = _pay(1e6, keccak256("n4"));
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdg3009(USDG).transferWithAuthorization(address(escrow), server, 2e6, 0, validBefore, keccak256("n4"), hex"");
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdg3009(USDG)
            .transferWithAuthorization(address(escrow), facilitator, 1e6, 0, validBefore, keccak256("n4"), hex"");
        assertEq(IERC20(USDG).balanceOf(address(escrow)), 1e6, "payment untouched");
    }

    function test_RevertWhen_CollectedAfterExpiry() public {
        uint256 validBefore = _pay(1e6, keccak256("n5"));
        vm.warp(validBefore);
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdg3009(USDG).transferWithAuthorization(address(escrow), server, 1e6, 0, validBefore, keccak256("n5"), hex"");
    }

    function test_OnlyRecordedDigestsAreValid() public {
        _pay(1e6, bytes32(0));
        bytes32 digest = escrow.digestFor(server, 1e6, 0, vm.getBlockTimestamp() + 10 minutes, bytes32(0));
        assertEq(escrow.isValidSignature(digest, ""), bytes4(0x1626ba7e), "the recorded digest");
        assertEq(escrow.isValidSignature(keccak256("anything"), ""), bytes4(0xffffffff), "any other hash");
    }

    function test_RevertWhen_NonceTaken() public {
        _pay(1e6, keccak256("n6"));
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _pay(1e6, keccak256("n6"));
    }

    function test_RevertWhen_WindowTooLong() public {
        vm.expectRevert(abi.encodeWithSelector(EXECUTION_FAILED));
        _run(
            address(x402),
            abi.encode(server, uint256(1e6), uint256(0), vm.getBlockTimestamp() + 2 days, keccak256("n7"))
        );
    }

    function test_OnlyTheTransferIsApproved() public {
        uint256 validBefore = _pay(1e6, keccak256("c1"));
        vm.expectRevert();
        IUsdg3009(USDG).cancelAuthorization(address(escrow), keccak256("c1"), hex"");
        vm.prank(server);
        vm.expectRevert();
        IUsdg3009(USDG).receiveWithAuthorization(address(escrow), server, 1e6, 0, validBefore, keccak256("c1"), hex"");
        _collect(1e6, validBefore, keccak256("c1"));
        assertEq(IERC20(USDG).balanceOf(server), 1e6, "still collectable as a transfer");
    }

    function test_PaymentsComeBackToTheirOwnFunder() public {
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        uint256 validBefore = vm.getBlockTimestamp() + 10 minutes;
        _fund(alice, 2e6, validBefore, keccak256("a"));
        _fund(bob, 3e6, validBefore, keccak256("b"));
        vm.warp(validBefore);
        escrow.reclaim(keccak256("b"));
        escrow.reclaim(keccak256("a"));
        assertEq(IERC20(USDG).balanceOf(alice), 2e6, "alice refunded her own payment");
        assertEq(IERC20(USDG).balanceOf(bob), 3e6, "bob refunded his own payment");
    }

    function test_RevertWhen_PaidToTheEscrow() public {
        vm.expectRevert(MortiseX402Escrow.SelfPayment.selector);
        escrow.authorize(address(escrow), 1e6, 0, vm.getBlockTimestamp() + 10 minutes, keccak256("s"));
    }

    function _fund(address funder, uint256 value, uint256 validBefore, bytes32 nonce) internal {
        deal(USDG, funder, value);
        vm.startPrank(funder);
        IERC20(USDG).approve(address(escrow), value);
        escrow.authorize(server, value, 0, validBefore, nonce);
        vm.stopPrank();
    }

    function test_RevertWhen_RecipientNotListedEvenWithOpenMarkets() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(x402), true)));
        _rootBatch(s);
        address other = makeAddr("other server");
        vm.expectRevert(abi.encodeWithSelector(X402Adapter.NotListed.selector, other));
        _run(
            address(x402),
            abi.encode(other, uint256(1e6), uint256(0), vm.getBlockTimestamp() + 10 minutes, keccak256("o"))
        );
    }

    function test_RevertWhen_RecipientNotListed() public {
        address other = makeAddr("other server");
        vm.expectRevert(abi.encodeWithSelector(X402Adapter.NotListed.selector, other));
        _run(
            address(x402),
            abi.encode(other, uint256(1e6), uint256(0), vm.getBlockTimestamp() + 10 minutes, keccak256("n8"))
        );
    }

    function test_RevertWhen_OverCap() public {
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 60e6, 50e6));
        _pay(60e6, keccak256("n9"));
    }
}
