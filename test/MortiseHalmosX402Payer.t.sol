// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Plan} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {X402PayerAdapter} from "../src/adapters/X402PayerAdapter.sol";

/// @notice Stands for the USDG views the adapter reads: a fixed EIP-712 domain, and the authorization state and
/// balance the proof sets. The fork tests run the adapter against the real USDG.
contract UsdgViews {
    mapping(address => mapping(bytes32 => bool)) public authorizationState;
    mapping(address => uint256) public balanceOf;

    function DOMAIN_SEPARATOR() external pure returns (bytes32) {
        return keccak256("USDG on Robinhood Chain");
    }

    function set(address payer, bytes32 nonce, bool used, uint256 balance) external {
        authorizationState[payer][nonce] = used;
        balanceOf[payer] = balance;
    }
}

/// @notice Symbolic proofs with Halmos for X402PayerAdapter. Each holds for every value of its arguments, with a real
/// MortiseGate holding the vault's listed market.
contract MortiseHalmosX402PayerTest is Test {
    address internal constant VAULT = address(0x1001);
    uint256 internal constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    struct Input {
        address listedTo;
        uint96 listedLimit;
        address payer;
        address to;
        uint256 value;
        uint256 limit;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 nonce;
        bytes32 r;
        bytes32 s;
        uint8 v;
        bool used;
        uint256 balance;
    }

    MortiseGate internal gate;
    UsdgViews internal usdg;
    X402PayerAdapter internal adapter;

    function setUp() public {
        gate = new MortiseGate();
        usdg = new UsdgViews();
        adapter = new X402PayerAdapter(address(gate), address(usdg));
        vm.prank(VAULT);
        gate.onInstall("");
    }

    /// @notice The market names one payee and one limit: two markets are equal only for the same payee and limit.
    function check_MarketNamesOnePayeeAndLimit(address to1, uint96 limit1, address to2, uint96 limit2) public view {
        if (adapter.marketOf(to1, limit1) == adapter.marketOf(to2, limit2)) {
            assert(to1 == to2);
            assert(limit1 == limit2);
        }
    }

    /// @notice A plan exists only for the payee and limit the vault listed, a value within that limit, an open window
    /// of at most a day, a payer without code that is neither the vault nor the payee, a low-s signature by the payer
    /// over exactly this authorization, an unused nonce and an empty payer; and the plan is then one transfer of
    /// exactly that value to the payer, in the token it declares.
    function check_PlanFundsOnlyAListedPayeeWithinItsLimit(Input memory i) public {
        bytes32 listed = adapter.marketOf(i.listedTo, i.listedLimit);
        vm.prank(VAULT);
        gate.setMarket(address(adapter), listed, true);
        usdg.set(i.payer, i.nonce, i.used, i.balance);

        Plan memory p = adapter.plan(VAULT, _data(i));

        assert(i.to == i.listedTo && i.limit == i.listedLimit);
        assert(p.market == listed);
        assert(i.value != 0 && i.value <= i.limit);
        assert(i.validBefore > block.timestamp && i.validBefore <= block.timestamp + 1 days);
        assert(i.validAfter < i.validBefore);
        assert(i.payer != address(0) && i.payer != VAULT && i.payer != i.to && i.payer.code.length == 0);
        assert(uint256(i.s) <= HALF_N && (i.v == 27 || i.v == 28));
        assert(ecrecover(_digest(i), i.v, i.r, i.s) == i.payer);
        assert(!i.used && i.balance == 0);
        assert(p.calls.length == 1 && p.tokens.length == 1 && p.tokens[0] == address(usdg));
        Execution memory c = p.calls[0];
        assert(c.target == address(usdg) && c.value == 0);
        assert(keccak256(c.callData) == keccak256(abi.encodeCall(UsdgTransfer.transfer, (i.payer, i.value))));
        assert(!p.isSwap);
    }

    function _digest(Input memory i) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                adapter.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
                i.payer,
                i.to,
                i.value,
                i.validAfter,
                i.validBefore,
                i.nonce
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", usdg.DOMAIN_SEPARATOR(), structHash));
    }

    function _data(Input memory i) internal pure returns (bytes memory) {
        return abi.encode(
            i.payer, i.to, i.value, i.limit, i.validAfter, i.validBefore, i.nonce, abi.encodePacked(i.r, i.s, i.v)
        );
    }
}

interface UsdgTransfer {
    function transfer(address to, uint256 amount) external returns (bool);
}
