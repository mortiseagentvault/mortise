// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";
import {MortiseX402Escrow} from "../MortiseX402Escrow.sol";

interface IGateMarketsX402 {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title X402Adapter
/// @notice Pays x402 servers from the vault: funds a payment in MortiseX402Escrow, which then stands as the
/// EIP-3009 payer the server collects from. The approval is exact and spent in the same batch.
/// @dev Action data: abi.encode(address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce),
/// the fields of the server's payment requirements. The market is the recipient, and it must be listed even with
/// open markets, since a payment is a transfer out: an agent pays only servers the owner listed. The token is
/// charged to the actor's cap when the payment is funded; a payment no server collects comes back to the vault
/// after validBefore.
contract X402Adapter is IMortiseAdapter {
    address public immutable GATE;
    address public immutable ESCROW;
    address public immutable TOKEN;

    error ZeroAddress();
    error NotListed(address to);

    constructor(address gate, address escrow) {
        if (gate == address(0) || escrow == address(0)) revert ZeroAddress();
        GATE = gate;
        ESCROW = escrow;
        TOKEN = MortiseX402Escrow(escrow).TOKEN();
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](2);
        r[0] = CallRule(ANY_TOKEN, IERC20Approve.approve.selector);
        r[1] = CallRule(ESCROW, MortiseX402Escrow.authorize.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (address to, uint256 value, uint256 validAfter, uint256 validBefore, bytes32 nonce) =
            abi.decode(data, (address, uint256, uint256, uint256, bytes32));
        p.market = bytes32(uint256(uint160(to)));
        if (!IGateMarketsX402(GATE).isMarket(vault, address(this), p.market)) revert NotListed(to);
        p.calls = new Execution[](2);
        p.calls[0] = Execution(TOKEN, 0, abi.encodeCall(IERC20Approve.approve, (ESCROW, value)));
        p.calls[1] = Execution(
            ESCROW, 0, abi.encodeCall(MortiseX402Escrow.authorize, (to, value, validAfter, validBefore, nonce))
        );
        p.tokens = new address[](1);
        p.tokens[0] = TOKEN;
    }
}
