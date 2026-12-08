// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";

interface IGateMarketsPayer {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

interface IEip3009Payer {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title X402PayerAdapter
/// @notice Pays x402 servers that accept only a plain key as the payer. The agent signs the server's EIP-3009
/// TransferWithAuthorization with a one-time key; the vault then sends exactly that value to the key's address, and
/// the server collects it from there. The vault sends nothing unless the signed authorization already pays a payee
/// the owner listed, within the owner's limit per payment.
/// @dev Action data: abi.encode(address payer, address to, uint256 value, uint256 limit, uint256 validAfter,
/// uint256 validBefore, bytes32 nonce, bytes signature). The market packs the payee and the limit per payment:
/// bytes32(limit << 160 | to). It must be listed even with open markets. The value is charged to the actor's cap.
/// A payment the server does not collect stays with the payer key until the agent sends it back with a signed
/// transfer; a lost key loses it. The agent holds the payer keys, so a funded key can send its value anywhere: what a
/// compromised agent can take through this adapter is bounded by its cap for the token, shared with every adapter
/// it uses, not by the listed payees. Give it to an agent with a small cap of its own.
contract X402PayerAdapter is IMortiseAdapter {
    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    /// @notice The longest a payment may stay open for the server to collect.
    uint256 public constant MAX_WINDOW = 1 days;
    // secp256k1n / 2: a higher s is the malleable twin of a valid signature.
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    address public immutable GATE;
    address public immutable TOKEN;

    error ZeroAddress();
    error ZeroValue();
    error NotListed(address to, uint256 limit);
    error OverLimit(uint256 value, uint256 limit);
    error BadWindow();
    error BadPayer(address payer);
    error BadSignature();
    error NonceUsed(bytes32 nonce);
    error PayerNotEmpty(address payer);

    constructor(address gate, address token) {
        if (gate == address(0) || token == address(0)) revert ZeroAddress();
        GATE = gate;
        TOKEN = token;
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](1);
        r[0] = CallRule(TOKEN, IEip3009Payer.transfer.selector);
    }

    /// @notice The market that lets the vault pay `to` up to `limit` raw token units per payment.
    function marketOf(address to, uint256 limit) public pure returns (bytes32) {
        // A limit above 96 bits would not fit the market.
        if (limit > type(uint96).max) revert NotListed(to, limit);
        return bytes32((limit << 160) | uint256(uint160(to)));
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (
            address payer,
            address to,
            uint256 value,
            uint256 limit,
            uint256 validAfter,
            uint256 validBefore,
            bytes32 nonce,
            bytes memory signature
        ) = abi.decode(data, (address, address, uint256, uint256, uint256, uint256, bytes32, bytes));
        if (to == address(0)) revert ZeroAddress();
        if (value == 0) revert ZeroValue();
        p.market = marketOf(to, limit);
        if (!IGateMarketsPayer(GATE).isMarket(vault, address(this), p.market)) revert NotListed(to, limit);
        if (value > limit) revert OverLimit(value, limit);
        // Windows are seconds to a day; seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (validBefore <= block.timestamp || validBefore > block.timestamp + MAX_WINDOW || validAfter >= validBefore) {
            revert BadWindow();
        }
        // A payer with code (EIP-7702) could approve any signature through ERC-1271, or move the funds itself.
        if (payer == address(0) || payer == vault || payer == to || payer.code.length != 0) revert BadPayer(payer);
        if (_signer(_digest(payer, to, value, validAfter, validBefore, nonce), signature) != payer) {
            revert BadSignature();
        }
        if (IEip3009Payer(TOKEN).authorizationState(payer, nonce)) revert NonceUsed(nonce);
        // The vault funds one payment per key at a time. An empty key is not proof that no earlier authorization is
        // open, since one stays valid until its validBefore: the SDK reuses or refunds a key only once its last payment
        // was collected or expired. Dust sent by anyone makes the agent sweep the key back to the vault first.
        // forge-lint: disable-next-line(incorrect-strict-equality)
        if (IEip3009Payer(TOKEN).balanceOf(payer) != 0) revert PayerNotEmpty(payer);
        p.calls = new Execution[](1);
        p.calls[0] = Execution(TOKEN, 0, abi.encodeCall(IEip3009Payer.transfer, (payer, value)));
        p.tokens = new address[](1);
        p.tokens[0] = TOKEN;
    }

    function _digest(address from, address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce)
        private
        view
        returns (bytes32)
    {
        bytes32 structHash = keccak256(
            abi.encode(TRANSFER_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce)
        );
        return keccak256(abi.encodePacked("\x19\x01", IEip3009Payer(TOKEN).DOMAIN_SEPARATOR(), structHash));
    }

    /// @dev The address that signed `digest` with a 65-byte r, s, v signature, or address(0).
    function _signer(bytes32 digest, bytes memory signature) private pure returns (address) {
        if (signature.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(signature, 32))
            s := mload(add(signature, 64))
            v := byte(0, mload(add(signature, 96)))
        }
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) return address(0);
        return ecrecover(digest, v, r, s);
    }
}
