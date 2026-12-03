// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @notice The EIP-3009 and EIP-712 views of the token this escrow pays in.
interface IEip3009 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
}

/// @title MortiseX402Escrow
/// @notice Lets a Mortise vault pay x402 servers. An x402 payment is an EIP-3009 transferWithAuthorization signed by
/// the payer; a vault's root key cannot sign for an agent, so the agent funds this escrow instead and the escrow is
/// the payer. Each payment is funded with exactly its value when it is authorized, and the escrow approves, through
/// ERC-1271, only the TransferWithAuthorization digests it recorded, while they are open and inside their window.
/// A payment no server collected by validBefore can be reclaimed by anyone, and its value goes back to the vault
/// that funded it.
/// @dev One escrow per token (USDG on Robinhood Chain). The server sees the escrow as the payer. Nonces are unique
/// per escrow, so a nonce already recorded or already used at the token is refused, whoever recorded it: use a
/// random nonce, and pick another if it is taken. The signature bytes are ignored: the digest alone decides.
/// Tokens sent to the escrow other than through authorize cannot be recovered.
contract MortiseX402Escrow {
    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    /// @notice The longest a payment may stay open, which bounds how long its value is locked.
    uint256 public constant MAX_WINDOW = 1 days;
    bytes4 private constant MAGIC = 0x1626ba7e;

    struct Payment {
        address vault;
        uint64 validBefore;
        bool closed;
        uint256 value;
        bytes32 nonce;
    }

    address public immutable TOKEN;

    mapping(bytes32 digest => Payment) public payments;
    mapping(bytes32 nonce => bytes32 digest) public digestOf;

    event Authorized(
        address indexed vault,
        address indexed to,
        bytes32 indexed nonce,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 digest
    );
    event Reclaimed(address indexed vault, bytes32 indexed nonce, uint256 value);

    error ZeroAddress();
    error ZeroValue();
    error SelfPayment();
    error BadWindow();
    error NonceTaken(bytes32 nonce);
    error UnknownNonce(bytes32 nonce);
    error StillOpen(uint256 validBefore);
    error AlreadyPaid(bytes32 nonce);
    error AlreadyClosed(bytes32 nonce);

    constructor(address token) {
        if (token == address(0)) revert ZeroAddress();
        TOKEN = token;
    }

    /// @notice Funds a payment of `value` to `to` from the caller and records its EIP-3009 digest.
    function authorize(address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce)
        external
        returns (bytes32 digest)
    {
        if (to == address(0)) revert ZeroAddress();
        // Paid to itself, a collected payment could never be reclaimed.
        if (to == address(this)) revert SelfPayment();
        if (value == 0) revert ZeroValue();
        // Windows are minutes to a day; seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (validBefore <= block.timestamp || validBefore > block.timestamp + MAX_WINDOW || validAfter >= validBefore) {
            revert BadWindow();
        }
        if (digestOf[nonce] != bytes32(0) || IEip3009(TOKEN).authorizationState(address(this), nonce)) {
            revert NonceTaken(nonce);
        }
        digest = digestFor(to, value, validAfter, validBefore, nonce);
        digestOf[nonce] = digest;
        // validBefore fits: it is at most a day from now.
        // forge-lint: disable-next-line(unsafe-typecast)
        payments[digest] = Payment(msg.sender, uint64(validBefore), false, value, nonce);
        emit Authorized(msg.sender, to, nonce, value, validAfter, validBefore, digest);
        SafeTransferLib.safeTransferFrom(TOKEN, msg.sender, address(this), value);
    }

    /// @notice ERC-1271: valid only for a recorded payment's digest while it is open and before its validBefore.
    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        Payment storage p = payments[hash];
        // forge-lint: disable-next-line(block-timestamp)
        if (p.vault != address(0) && !p.closed && block.timestamp < p.validBefore) return MAGIC;
        return 0xffffffff;
    }

    /// @notice Sends an expired, uncollected payment back to the vault that funded it. Anyone may call it.
    function reclaim(bytes32 nonce) external {
        bytes32 digest = digestOf[nonce];
        Payment storage p = payments[digest];
        if (p.vault == address(0)) revert UnknownNonce(nonce);
        if (p.closed) revert AlreadyClosed(nonce);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < p.validBefore) revert StillOpen(p.validBefore);
        if (IEip3009(TOKEN).authorizationState(address(this), nonce)) revert AlreadyPaid(nonce);
        p.closed = true;
        emit Reclaimed(p.vault, nonce, p.value);
        SafeTransferLib.safeTransfer(TOKEN, p.vault, p.value);
    }

    /// @notice The EIP-712 digest of a TransferWithAuthorization from this escrow, under the token's domain.
    function digestFor(address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce)
        public
        view
        returns (bytes32)
    {
        bytes32 structHash = keccak256(
            abi.encode(TRANSFER_WITH_AUTHORIZATION_TYPEHASH, address(this), to, value, validAfter, validBefore, nonce)
        );
        return keccak256(abi.encodePacked("\x19\x01", IEip3009(TOKEN).DOMAIN_SEPARATOR(), structHash));
    }
}
