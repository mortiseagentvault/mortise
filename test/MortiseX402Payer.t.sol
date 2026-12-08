// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {X402PayerAdapter} from "../src/adapters/X402PayerAdapter.sol";
import {LiveVault} from "./LiveVault.sol";

/// @notice The EIP-3009 calls of USDG on Robinhood Chain that a server or the agent makes from the payer key.
interface IUsdgPayer {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);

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
}

/// @notice X402PayerAdapter against the live Gate and the real USDG on Robinhood Chain: the agent signs a server's
/// authorization with a one-time key, the vault funds that key, and the server collects with transferWithAuthorization.
contract MortiseX402PayerForkTest is LiveVault {
    uint256 internal constant FORK_BLOCK = 133090000;
    uint256 internal constant LIMIT = 5e6;
    bytes32 internal constant TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    X402PayerAdapter internal payerAdapter;
    address internal server;
    address internal facilitator;
    address internal payer;
    uint256 internal payerPk;

    struct Auth {
        address from;
        address to;
        uint256 value;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
    }

    function setUp() public {
        _forkLive(vm.envOr("FORK_BLOCK", FORK_BLOCK));
        payerAdapter = new X402PayerAdapter(address(GATE), USDG);
        server = makeAddr("x402 server");
        facilitator = makeAddr("facilitator");
        (payer, payerPk) = makeAddrAndKey("one-time payer");
        deal(USDG, vault, 100e6);
        _enableAgent(address(payerAdapter));
        _listMarket(address(payerAdapter), payerAdapter.marketOf(server, LIMIT));
        _setCap(USDG, 50e6);
        // Anyone can derive these test keys: they must hold nothing and have no code at the fork block.
        assertEq(payer.code.length, 0, "the payer key has code at this block");
        assertEq(IERC20(USDG).balanceOf(payer), 0, "the payer key holds USDG at this block");
    }

    function _auth(address to, uint256 value, bytes32 nonce) internal view returns (Auth memory) {
        return Auth(payer, to, value, 0, vm.getBlockTimestamp() + 10 minutes, nonce);
    }

    function _sign(uint256 pk, Auth memory a) internal view returns (uint8 v, bytes32 r, bytes32 s) {
        bytes32 structHash =
            keccak256(abi.encode(TYPEHASH, a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce));
        (v, r, s) =
            vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", IUsdgPayer(USDG).DOMAIN_SEPARATOR(), structHash)));
    }

    function _signature(uint256 pk, Auth memory a) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = _sign(pk, a);
        return abi.encodePacked(r, s, v);
    }

    /// @dev The action data for the authorization `a` under the limit `limit`, with `signature`.
    function _data(Auth memory a, uint256 limit, bytes memory signature) internal pure returns (bytes memory) {
        return abi.encode(a.from, a.to, a.value, limit, a.validAfter, a.validBefore, a.nonce, signature);
    }

    function _fund(Auth memory a) internal {
        _run(address(payerAdapter), _data(a, LIMIT, _signature(payerPk, a)));
    }

    function _collect(Auth memory a) internal {
        // Signed first: the signature reads USDG's domain, a call that would take the prank.
        bytes memory signature = _signature(payerPk, a);
        vm.prank(facilitator);
        IUsdgPayer(USDG)
            .transferWithAuthorization(a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce, signature);
    }

    function test_PayAndServerCollects() public {
        Auth memory a = _auth(server, 2e6, keccak256("n1"));
        uint256 before = IERC20(USDG).balanceOf(vault);
        _fund(a);
        assertEq(IERC20(USDG).balanceOf(payer), 2e6, "the payer key holds exactly the payment");
        assertEq(IERC20(USDG).balanceOf(vault), before - 2e6, "the vault sent exactly the payment");
        assertEq(GATE.cap(vault, agent, USDG).used, 2e6, "charged to the USDG cap");

        _collect(a);
        assertEq(IERC20(USDG).balanceOf(server), 2e6, "server paid from the payer key");
        assertEq(IERC20(USDG).balanceOf(payer), 0, "the payer key is empty again");
        assertTrue(IUsdgPayer(USDG).authorizationState(payer, a.nonce), "authorization used");
    }

    function test_ServerCollectsWithTheVrsForm() public {
        Auth memory a = _auth(server, 1e6, keccak256("n2"));
        _fund(a);
        (uint8 v, bytes32 r, bytes32 s) = _sign(payerPk, a);
        vm.prank(facilitator);
        IUsdgPayer(USDG).transferWithAuthorization(a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce, v, r, s);
        assertEq(IERC20(USDG).balanceOf(server), 1e6, "paid through the v, r, s form");
    }

    function test_UncollectedPaymentGoesBackToTheVault() public {
        uint256 before = IERC20(USDG).balanceOf(vault);
        Auth memory a = _auth(server, 3e6, keccak256("n3"));
        _fund(a);
        // The agent signs a transfer back to the vault with the payer key and sends it from its own wallet.
        Auth memory back = Auth(payer, vault, 3e6, 0, vm.getBlockTimestamp() + 10 minutes, keccak256("refund n3"));
        bytes memory backSignature = _signature(payerPk, back);
        vm.prank(agent);
        IUsdgPayer(USDG)
            .transferWithAuthorization(
                back.from, back.to, back.value, back.validAfter, back.validBefore, back.nonce, backSignature
            );
        assertEq(IERC20(USDG).balanceOf(vault), before, "value back in the vault");
        bytes memory signature = _signature(payerPk, a);
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdgPayer(USDG)
            .transferWithAuthorization(a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce, signature);
        assertEq(IERC20(USDG).balanceOf(server), 0, "the server cannot collect a refunded payment");
    }

    function test_SameKeyPaysAgainOnceEmpty() public {
        Auth memory a = _auth(server, 1e6, keccak256("k1"));
        _fund(a);
        _collect(a);
        Auth memory b = _auth(server, 2e6, keccak256("k2"));
        _fund(b);
        _collect(b);
        assertEq(IERC20(USDG).balanceOf(server), 3e6, "two payments from one key, one at a time");
    }

    function test_RevertWhen_PayerNotEmpty() public {
        _fund(_auth(server, 1e6, keccak256("e1")));
        Auth memory b = _auth(server, 1e6, keccak256("e2"));
        bytes memory data = _data(b, LIMIT, _signature(payerPk, b));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.PayerNotEmpty.selector, payer));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_PayeeNotListedEvenWithOpenMarkets() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(abi.encodeCall(MortiseGate.setOpenMarkets, (agent, address(payerAdapter), true)));
        _rootBatch(s);
        address other = makeAddr("other server");
        Auth memory a = _auth(other, 1e6, keccak256("o1"));
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NotListed.selector, other, LIMIT));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_AgentNamesAHigherLimit() public {
        Auth memory a = _auth(server, 8e6, keccak256("l1"));
        bytes memory data = _data(a, 10e6, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NotListed.selector, server, 10e6));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_LimitTooWideForTheMarket() public {
        Auth memory a = _auth(server, 1e6, keccak256("l2"));
        uint256 wide = uint256(type(uint96).max) + 1;
        bytes memory data = _data(a, wide, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NotListed.selector, server, wide));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_OverLimit() public {
        Auth memory a = _auth(server, LIMIT + 1, keccak256("l3"));
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.OverLimit.selector, LIMIT + 1, LIMIT));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignedForAnotherRecipient() public {
        Auth memory signed = _auth(makeAddr("thief"), 1e6, keccak256("s1"));
        Auth memory claimed = _auth(server, 1e6, keccak256("s1"));
        bytes memory data = _data(claimed, LIMIT, _signature(payerPk, signed));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignedForAnotherValueOrWindow() public {
        Auth memory claimed = _auth(server, 1e6, keccak256("s2"));
        Auth memory more = _auth(server, 2e6, keccak256("s2"));
        bytes memory data = _data(claimed, LIMIT, _signature(payerPk, more));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);

        Auth memory longer = _auth(server, 1e6, keccak256("s2"));
        longer.validBefore += 1;
        data = _data(claimed, LIMIT, _signature(payerPk, longer));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignedByAnotherKey() public {
        (, uint256 otherPk) = makeAddrAndKey("other key");
        Auth memory a = _auth(server, 1e6, keccak256("s3"));
        bytes memory data = _data(a, LIMIT, _signature(otherPk, a));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignatureMalleatedOrMalformed() public {
        Auth memory a = _auth(server, 1e6, keccak256("s4"));
        (uint8 v, bytes32 r, bytes32 s) = _sign(payerPk, a);
        bytes memory twin = abi.encodePacked(r, bytes32(N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        bytes memory data = _data(a, LIMIT, twin);
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);

        data = _data(a, LIMIT, abi.encodePacked(r, s));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);

        data = _data(a, LIMIT, abi.encodePacked(r, s, uint8(v - 27)));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_NonceAlreadyUsed() public {
        Auth memory a = _auth(server, 1e6, keccak256("u1"));
        _fund(a);
        _collect(a);
        Auth memory again = _auth(server, 1e6, keccak256("u1"));
        bytes memory data = _data(again, LIMIT, _signature(payerPk, again));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NonceUsed.selector, keccak256("u1")));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_WindowExpiredTooLongOrInverted() public {
        Auth memory a = _auth(server, 1e6, keccak256("w1"));
        a.validBefore = vm.getBlockTimestamp();
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(X402PayerAdapter.BadWindow.selector);
        _run(address(payerAdapter), data);

        a.validBefore = vm.getBlockTimestamp() + 1 days + 1;
        data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(X402PayerAdapter.BadWindow.selector);
        _run(address(payerAdapter), data);

        a.validBefore = vm.getBlockTimestamp() + 10 minutes;
        a.validAfter = a.validBefore;
        data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(X402PayerAdapter.BadWindow.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_PayerIsTheVaultOrThePayee() public {
        Auth memory a = _auth(server, 1e6, keccak256("p1"));
        a.from = vault;
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.BadPayer.selector, vault));
        _run(address(payerAdapter), data);

        a.from = server;
        data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.BadPayer.selector, server));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_ZeroValue() public {
        Auth memory a = _auth(server, 0, keccak256("z1"));
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(X402PayerAdapter.ZeroValue.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_OverCap() public {
        _listMarket(address(payerAdapter), payerAdapter.marketOf(server, 60e6));
        Auth memory a = _auth(server, 60e6, keccak256("c1"));
        bytes memory data = _data(a, 60e6, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 60e6, 50e6));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_MarketRemoved() public {
        Execution[] memory s = new Execution[](1);
        s[0] = _gateCall(
            abi.encodeCall(MortiseGate.setMarket, (address(payerAdapter), payerAdapter.marketOf(server, LIMIT), false))
        );
        _rootBatch(s);
        Auth memory a = _auth(server, 1e6, keccak256("r1"));
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NotListed.selector, server, LIMIT));
        _run(address(payerAdapter), data);
    }

    function test_OpenAuthorizationCollectsTheNextFundingOfAReusedKey() public {
        // Why the SDK reuses or refunds a key only once its last payment is collected or expired: an authorization
        // stays valid whatever the key holds, and the adapter cannot see it.
        Auth memory a = _auth(server, 2e6, keccak256("stale"));
        _fund(a);
        _refund(2e6, keccak256("early refund"));
        Auth memory b = _auth(server, 3e6, keccak256("next"));
        _fund(b);
        _collect(a);
        assertEq(IERC20(USDG).balanceOf(server), 2e6, "the open authorization took part of the next funding");
    }

    function test_ExpiredAuthorizationCannotCollectAfterReuse() public {
        Auth memory a = _auth(server, 2e6, keccak256("expires"));
        _fund(a);
        vm.warp(a.validBefore);
        _refund(2e6, keccak256("refund after expiry"));
        Auth memory b = _auth(server, 3e6, keccak256("after expiry"));
        _fund(b);
        bytes memory signature = _signature(payerPk, a);
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdgPayer(USDG)
            .transferWithAuthorization(a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce, signature);
        _collect(b);
        assertEq(IERC20(USDG).balanceOf(server), 3e6, "only the new payment was collected");
    }

    function test_RevertWhen_SameKeyTwiceInOneExecute() public {
        Auth memory a = _auth(server, 1e6, keccak256("b1"));
        Auth memory b = _auth(server, 1e6, keccak256("b2"));
        Action[] memory actions = new Action[](2);
        actions[0] = Action(address(payerAdapter), _data(a, LIMIT, _signature(payerPk, a)));
        actions[1] = Action(address(payerAdapter), _data(b, LIMIT, _signature(payerPk, b)));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.PayerNotEmpty.selector, payer));
        GATE.execute(vault, actions);
    }

    function test_FreshKeysInOneExecuteAreBoundedByTheCap() public {
        // Ten payments at the limit reach the 50 USDG cap exactly; the eleventh does not fit.
        Action[] memory actions = new Action[](10);
        for (uint256 i; i < 10; ++i) {
            actions[i] = _freshKeyAction(i);
        }
        vm.prank(agent);
        GATE.execute(vault, actions);
        assertEq(GATE.cap(vault, agent, USDG).used, 50e6, "the whole cap, no more");
        Action[] memory one = new Action[](1);
        one[0] = _freshKeyAction(10);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, USDG, 55e6, 50e6));
        GATE.execute(vault, one);
    }

    function test_ValueAtTheLimitPays() public {
        Auth memory a = _auth(server, LIMIT, keccak256("edge"));
        _fund(a);
        _collect(a);
        assertEq(IERC20(USDG).balanceOf(server), LIMIT, "a payment equal to the limit");
    }

    function test_FutureValidAfterIsCollectedOnlyFromThen() public {
        Auth memory a = _auth(server, 1e6, keccak256("later"));
        a.validAfter = vm.getBlockTimestamp() + 1 minutes;
        _fund(a);
        bytes memory signature = _signature(payerPk, a);
        vm.prank(facilitator);
        vm.expectRevert();
        IUsdgPayer(USDG)
            .transferWithAuthorization(a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce, signature);
        vm.warp(a.validAfter + 1);
        _collect(a);
        assertEq(IERC20(USDG).balanceOf(server), 1e6, "collected once valid");
    }

    function test_RevertWhen_PayerHasCode() public {
        // An EIP-7702 delegation designator: the delegate's code could approve signatures or move the funds.
        vm.etch(payer, abi.encodePacked(hex"ef0100", makeAddr("delegate")));
        Auth memory a = _auth(server, 1e6, keccak256("code"));
        bytes memory data = _data(a, LIMIT, _signature(payerPk, a));
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.BadPayer.selector, payer));
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignatureIsZeroOrHighS() public {
        Auth memory a = _auth(server, 1e6, keccak256("zero"));
        (uint8 v, bytes32 r,) = _sign(payerPk, a);
        bytes memory data = _data(a, LIMIT, abi.encodePacked(bytes32(0), bytes32(0), v));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);

        uint256 highS = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0 + 1;
        data = _data(a, LIMIT, abi.encodePacked(r, bytes32(highS), v));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_RevertWhen_SignedUnderAnotherDomain() public {
        Auth memory a = _auth(server, 1e6, keccak256("domain"));
        bytes32 structHash =
            keccak256(abi.encode(TYPEHASH, a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce));
        bytes32 otherDomain = keccak256("USDG on another chain");
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(payerPk, keccak256(abi.encodePacked("\x19\x01", otherDomain, structHash)));
        bytes memory data = _data(a, LIMIT, abi.encodePacked(r, s, v));
        vm.expectRevert(X402PayerAdapter.BadSignature.selector);
        _run(address(payerAdapter), data);
    }

    function test_MarketOfRefusesALimitAbove96Bits() public {
        uint256 wide = uint256(type(uint96).max) + 1;
        vm.expectRevert(abi.encodeWithSelector(X402PayerAdapter.NotListed.selector, server, wide));
        payerAdapter.marketOf(server, wide);
    }

    /// @dev The agent signs a transfer of `value` from the payer key back to the vault and sends it itself.
    function _refund(uint256 value, bytes32 nonce) internal {
        Auth memory back = Auth(payer, vault, value, 0, vm.getBlockTimestamp() + 10 minutes, nonce);
        bytes memory signature = _signature(payerPk, back);
        vm.prank(agent);
        IUsdgPayer(USDG)
            .transferWithAuthorization(
                back.from, back.to, back.value, back.validAfter, back.validBefore, back.nonce, signature
            );
    }

    function _freshKeyAction(uint256 i) internal returns (Action memory) {
        (address key, uint256 pk) = makeAddrAndKey(string(abi.encodePacked("fresh payer ", vm.toString(i))));
        assertEq(key.code.length + IERC20(USDG).balanceOf(key), 0, "a fresh key has code or USDG at this block");
        Auth memory a = Auth(key, server, LIMIT, 0, vm.getBlockTimestamp() + 10 minutes, keccak256("fresh"));
        return Action(address(payerAdapter), _data(a, LIMIT, _signature(pk, a)));
    }

    function test_MarketPacksPayeeAndLimit() public view {
        bytes32 m = payerAdapter.marketOf(server, LIMIT);
        assertEq(address(uint160(uint256(m))), server, "payee in the low 160 bits");
        assertEq(uint256(m) >> 160, LIMIT, "limit in the high 96 bits");
    }

    function test_OnlyRuleIsTheTokenTransfer() public view {
        assertEq(payerAdapter.rules().length, 1, "one rule");
        assertEq(payerAdapter.rules()[0].target, USDG, "on USDG only");
        assertEq(payerAdapter.rules()[0].selector, IERC20.transfer.selector, "transfer only");
    }
}
