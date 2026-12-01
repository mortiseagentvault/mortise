// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {Action, IMortiseModule} from "../interfaces/IMortise.sol";
import {ChainlinkPrice, Feed} from "./ChainlinkPrice.sol";
import {Budget, ModuleBudget} from "./ModuleBudget.sol";

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// @title RebalanceModule
/// @notice Keeps two tokens of the vault near a target share of their combined value, priced by Chainlink. When
/// a token's share leaves the band around its target, the module sells the excess through the swap the owner
/// prepared for that direction. The pair's keeper triggers it through the Gate, so the module's adapter access,
/// markets and caps and the vault's price floors apply to every sale.
/// @dev Holds no storage: the vault's pairs live in the Gate, set by the root with setModule as abi.encode(Pair[]).
/// The amount sold is written into word `wordA` or `wordB` of the prepared swap's data and the least it must
/// return into word `minOutWordA` or `minOutWordB`: the Chainlink value of the amount sold, less `slippageBps`,
/// in units of the other token. Both words must hold zero as placeholders. A sale is cut to the module's cap left
/// in the Gate for the token sold, and pairs that share a token count what earlier sales of the trigger spend.
/// The keeper chooses when a sale runs and is trusted with timing; the oracle minimum and the vault's floors
/// bound its price. A sale fails when the pool trades further from the feed than the slippage allows (fees and
/// price impact count, and stock feeds can be days old over a weekend), and a failed sale fails its keeper's
/// whole trigger, so a pair that must not hold others up gets its own keeper. setModule replaces every pair, so
/// an update waiting under the timelock carries the pairs' times as they were when it was scheduled.
contract RebalanceModule is IMortiseModule {
    uint256 public constant MAX_PAIRS = 4;
    /// @notice Longest wait between sales, so the next sale time always fits.
    uint64 public constant MAX_INTERVAL = 366 days;
    uint256 private constant BPS = 10_000;

    /// @notice The Gate whose caps limit the sales.
    address public immutable GATE;

    /// @notice tokenA should hold targetBpsA of the pair's value, give or take bandBps. A sale worth less than
    /// minTradeUsd (18 decimals) waits. After a sale, the pair waits `interval` seconds. address(0) is ETH.
    struct Pair {
        address keeper;
        address tokenA;
        address tokenB;
        Feed feedA;
        Feed feedB;
        uint16 targetBpsA;
        uint16 bandBps;
        uint16 slippageBps;
        uint64 interval;
        uint64 nextAt;
        uint256 minTradeUsd;
        Action sellA;
        uint16 wordA;
        uint16 minOutWordA;
        Action sellB;
        uint16 wordB;
        uint16 minOutWordB;
    }

    /// @dev One direction of a pair: what is sold, for what, and through which prepared swap.
    struct Leg {
        address token;
        uint256 price;
        address other;
        uint256 otherPrice;
        Action swap;
        uint16 word;
        uint16 minOutWord;
    }

    error NothingToRun();
    error ZeroAddress();
    error InvalidPairs();
    error BadTemplate(uint256 pair);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function propose(address vault, address caller, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState)
    {
        Pair[] memory pairs = abi.decode(state, (Pair[]));
        _validate(pairs);
        actions = new Action[](pairs.length);
        Budget memory budget = ModuleBudget.create(GATE, vault, 2 * MAX_PAIRS);
        uint256 n = 0;
        for (uint256 i; i < pairs.length; ++i) {
            Pair memory p = pairs[i];
            // Rebalances are hours or days apart; seconds of drift do not matter.
            // forge-lint: disable-next-line(block-timestamp)
            if (p.keeper != caller || block.timestamp < p.nextAt) continue;
            (bool ready, Action memory sale) = _sale(budget, p);
            if (!ready) continue;
            actions[n++] = sale;
            p.nextAt = SafeCastLib.toUint64(block.timestamp + p.interval);
        }
        if (n == 0) revert NothingToRun();
        // Drop the unused tail: only the n sales built above run.
        assembly ("memory-safe") {
            mstore(actions, n)
        }
        nextState = abi.encode(pairs);
    }

    /// @notice The state to pass to setModule, checked.
    function encodePairs(Pair[] calldata pairs) external pure returns (bytes memory) {
        Pair[] memory copy = pairs;
        _validate(copy);
        return abi.encode(copy);
    }

    function _validate(Pair[] memory pairs) private pure {
        if (pairs.length == 0 || pairs.length > MAX_PAIRS) revert InvalidPairs();
        for (uint256 i; i < pairs.length; ++i) {
            Pair memory p = pairs[i];
            if (
                p.keeper == address(0) || p.tokenA == p.tokenB || p.targetBpsA == 0 || p.targetBpsA >= BPS
                    || p.bandBps == 0 || p.slippageBps == 0 || p.slippageBps >= BPS || p.interval == 0
                    || p.interval > MAX_INTERVAL || !_isFeed(p.feedA, p.tokenA) || !_isFeed(p.feedB, p.tokenB)
            ) revert InvalidPairs();
            if (
                p.wordA == p.minOutWordA || p.wordB == p.minOutWordB || !_isPlaceholder(p.sellA.data, p.wordA)
                    || !_isPlaceholder(p.sellA.data, p.minOutWordA) || !_isPlaceholder(p.sellB.data, p.wordB)
                    || !_isPlaceholder(p.sellB.data, p.minOutWordB)
            ) revert BadTemplate(i);
        }
    }

    /// @dev A feed with a maximum age whose stock token, if any, is the token it prices.
    function _isFeed(Feed memory f, address token) private pure returns (bool) {
        return f.feed != address(0) && f.maxAge != 0 && (f.stockToken == address(0) || f.stockToken == token);
    }

    /// @dev The sale that brings the pair back to its target, or ready false inside the band, below the minimum
    /// trade, or without a usable price.
    function _sale(Budget memory budget, Pair memory p) private view returns (bool ready, Action memory sale) {
        uint256 priceA = ChainlinkPrice.read(p.feedA);
        uint256 priceB = ChainlinkPrice.read(p.feedB);
        if (priceA == 0 || priceB == 0) return (ready, sale);
        uint256 valueA = _value(budget, p.tokenA, priceA);
        uint256 total = valueA + _value(budget, p.tokenB, priceB);
        if (total == 0) return (ready, sale);
        uint256 targetA = total * p.targetBpsA / BPS;
        uint256 band = total * p.bandBps / BPS;
        if (valueA > targetA + band) {
            return _sell(
                budget, Leg(p.tokenA, priceA, p.tokenB, priceB, p.sellA, p.wordA, p.minOutWordA), valueA - targetA, p
            );
        }
        if (valueA + band < targetA) {
            return _sell(
                budget, Leg(p.tokenB, priceB, p.tokenA, priceA, p.sellB, p.wordB, p.minOutWordB), targetA - valueA, p
            );
        }
    }

    /// @dev Sells `excessUsd` (18 decimals) worth of the leg's token, cut to the budget, unless what is left is
    /// below the minimum trade. The least it must return is its oracle value less the slippage.
    function _sell(Budget memory budget, Leg memory leg, uint256 excessUsd, Pair memory p)
        private
        view
        returns (bool ready, Action memory sale)
    {
        uint256 amount = _units(leg.token, excessUsd, leg.price);
        (uint256 balance, uint256 capLeft) = ModuleBudget.available(budget, leg.token, 0);
        if (amount > balance) amount = balance;
        if (amount > capLeft) amount = capLeft;
        uint256 usd = FixedPointMathLib.fullMulDiv(amount, leg.price, 10 ** _decimals(leg.token));
        if (amount == 0 || usd < p.minTradeUsd) return (ready, sale);
        uint256 minOut = _units(leg.other, usd * (BPS - p.slippageBps) / BPS, leg.otherPrice);
        ready = true;
        sale = _fill(_fill(leg.swap, leg.word, amount), leg.minOutWord, minOut);
        ModuleBudget.use(budget, leg.token, amount);
    }

    /// @dev USD value with 18 decimals of the vault's balance of `token`, less what the trigger already spends.
    function _value(Budget memory budget, address token, uint256 price) private view returns (uint256) {
        (uint256 balance,) = ModuleBudget.available(budget, token, 0);
        return FixedPointMathLib.fullMulDiv(balance, price, 10 ** _decimals(token));
    }

    /// @dev Raw units of `token` worth `usd` (18 decimals).
    function _units(address token, uint256 usd, uint256 price) private view returns (uint256) {
        return FixedPointMathLib.fullMulDiv(usd, 10 ** _decimals(token), price);
    }

    function _decimals(address token) private view returns (uint256) {
        return token == address(0) ? 18 : IDecimals(token).decimals();
    }

    function _fill(Action memory a, uint16 word, uint256 amount) private pure returns (Action memory) {
        bytes memory data = bytes.concat(a.data);
        uint256 offset = 32 * (uint256(word) + 1);
        assembly ("memory-safe") {
            mstore(add(data, offset), amount)
        }
        return Action(a.adapter, data);
    }

    /// @dev True when word `word` of `data` exists and holds zero.
    function _isPlaceholder(bytes memory data, uint16 word) private pure returns (bool zero) {
        uint256 offset = 32 * (uint256(word) + 1);
        if (data.length < offset) return false;
        assembly ("memory-safe") {
            zero := iszero(mload(add(data, offset)))
        }
    }
}
