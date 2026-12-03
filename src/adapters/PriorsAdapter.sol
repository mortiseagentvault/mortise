// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter, ANY_TOKEN} from "../interfaces/IMortise.sol";
import {IERC20Approve} from "../interfaces/IApprovals.sol";

/// @notice The fields of a Priors CreditPoolV2 loan, in ABI order.
struct PriorsLoan {
    uint256 agentId;
    uint256 sponsorId;
    uint256 principal;
    uint256 fee;
    uint256 sponsorCut;
    uint256 reserveCut;
    uint256 premium;
    address owner;
    uint64 issuedAt;
    uint64 dueAt;
    uint64 defaultableAt;
    uint64 minScoreTerm;
    uint64 closedAt;
    uint8 status;
}

interface IPriorsPool {
    function deposit(uint256 assets, address receiver, uint256 minShares) external returns (uint256);
    function withdraw(uint256 shares, address receiver) external returns (uint256);
    function borrow(uint256 agentId, uint256 amount, uint64 term, address to, uint256 maxFee) external returns (uint256);
    function repay(uint256 loanId, uint256 expectedAgentId, uint256 maxDue) external;
    function getLoan(uint256 loanId) external view returns (PriorsLoan memory);
    function delegateOf(uint256 agentId) external view returns (address);
    function isController(uint256 agentId, address who) external view returns (bool);
}

interface IGateMarketsPriors {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @title PriorsAdapter
/// @notice The Priors credit pool for ERC-8004 agents on Robinhood Chain, from both sides: the vault lends USDG to
/// the pool and takes it back, or borrows USDG on an agent identity it owns and repays it. Withdrawals and loans
/// always pay the vault, and the vault only ever repays loans it took itself.
/// @dev Action data: abi.encode(Op op, uint256 id, uint256 amount, uint256 limit, uint64 term), with unused fields
/// zero: Deposit (amount, limit = minimum shares), Withdraw (amount = shares), Borrow (id = agent id, amount, limit
/// = maximum fee, term), Repay (id = loan id). The market is keccak256("priors.lend") for Deposit and Withdraw, and
/// borrowOf(agentId) for Borrow and Repay: the owner lists each identity on its own, and should list only
/// identities the vault registered itself, since a sponsor premium set before an identity was handed to the vault
/// goes to that sponsor on every loan. Borrow needs the identity listed with setMarket: open markets never add one,
/// since anyone can hand the vault an identity. Repay keeps the Gate's usual market check. Borrowing and repaying
/// are refused while the identity has an active pool delegate other than the vault: a delegate can borrow to
/// itself, and Repay would then pay its loan from the vault. Pool shares are not a token, so a withdrawal is
/// bounded by the vault's shares, not by a cap; a deposit moves the vault's seven-day hold clock, so an early full
/// withdrawal pays the pool's 0.5% exit fee.
contract PriorsAdapter is IMortiseAdapter {
    enum Op {
        Deposit,
        Withdraw,
        Borrow,
        Repay
    }

    address public constant POOL = 0x281210097f0de7A8FB6F87310AF0f089c9C8DE21;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    bytes32 public constant LEND = keccak256("priors.lend");
    bytes32 public constant BORROW = keccak256("priors.borrow");

    address public immutable GATE;

    error ZeroAddress();
    error ZeroAmount();
    error NotListed(uint256 agentId);
    error NotVaultLoan(uint256 loanId, address owner);
    error DelegateActive(uint256 agentId, address delegate);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice The market the owner lists to let the agent borrow and repay on one identity.
    function borrowOf(uint256 agentId) public pure returns (bytes32) {
        return keccak256(abi.encode(BORROW, agentId));
    }

    function rules() external pure returns (CallRule[] memory r) {
        r = new CallRule[](5);
        r[0] = CallRule(USDG, IERC20Approve.approve.selector);
        r[1] = CallRule(POOL, IPriorsPool.deposit.selector);
        r[2] = CallRule(POOL, IPriorsPool.withdraw.selector);
        r[3] = CallRule(POOL, IPriorsPool.borrow.selector);
        r[4] = CallRule(POOL, IPriorsPool.repay.selector);
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        (Op op, uint256 id, uint256 amount, uint256 limit, uint64 term) =
            abi.decode(data, (Op, uint256, uint256, uint256, uint64));
        if (amount == 0 && op != Op.Repay) revert ZeroAmount();
        p.tokens = new address[](1);
        p.tokens[0] = USDG;
        if (op == Op.Deposit) {
            p.market = LEND;
            p.calls = new Execution[](2);
            p.calls[0] = Execution(USDG, 0, abi.encodeCall(IERC20Approve.approve, (POOL, amount)));
            p.calls[1] = Execution(POOL, 0, abi.encodeCall(IPriorsPool.deposit, (amount, vault, limit)));
        } else if (op == Op.Withdraw) {
            p.market = LEND;
            p.calls = new Execution[](1);
            p.calls[0] = Execution(POOL, 0, abi.encodeCall(IPriorsPool.withdraw, (amount, vault)));
        } else if (op == Op.Borrow) {
            p.market = borrowOf(id);
            if (!IGateMarketsPriors(GATE).isMarket(vault, address(this), p.market)) revert NotListed(id);
            _checkNoDelegate(vault, id);
            p.calls = new Execution[](1);
            p.calls[0] = Execution(POOL, 0, abi.encodeCall(IPriorsPool.borrow, (id, amount, term, vault, limit)));
        } else {
            PriorsLoan memory l = IPriorsPool(POOL).getLoan(id);
            // The owner recorded at borrow time: a loan someone else took never draws on the vault.
            if (l.owner != vault) revert NotVaultLoan(id, l.owner);
            p.market = borrowOf(l.agentId);
            _checkNoDelegate(vault, l.agentId);
            uint256 due = l.principal + l.fee;
            p.calls = new Execution[](2);
            p.calls[0] = Execution(USDG, 0, abi.encodeCall(IERC20Approve.approve, (POOL, due)));
            p.calls[1] = Execution(POOL, 0, abi.encodeCall(IPriorsPool.repay, (id, l.agentId, due)));
        }
    }

    /// @dev A delegate counts only while the identity's owner is the one who set it, as in the pool itself.
    function _checkNoDelegate(address vault, uint256 agentId) private view {
        address d = IPriorsPool(POOL).delegateOf(agentId);
        if (d != address(0) && d != vault && IPriorsPool(POOL).isController(agentId, d)) {
            revert DelegateActive(agentId, d);
        }
    }
}
