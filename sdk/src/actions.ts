import { encodeAbiParameters, keccak256, pad, type Address, type Hex } from "viem";
import { external, mortise } from "./addresses.ts";

/** One step for the Gate: an adapter and its input. */
export interface Action {
  adapter: Address;
  data: Hex;
}

/** Uniswap v4 PoolKey; address(0) is native ETH. */
export interface PoolKey {
  currency0: Address;
  currency1: Address;
  fee: number;
  tickSpacing: number;
  hooks: Address;
}

/** Morpho Blue MarketParams. */
export interface MarketParams {
  loanToken: Address;
  collateralToken: Address;
  oracle: Address;
  irm: Address;
  lltv: bigint;
}

const poolKeyType = {
  type: "tuple",
  components: [
    { name: "currency0", type: "address" },
    { name: "currency1", type: "address" },
    { name: "fee", type: "uint24" },
    { name: "tickSpacing", type: "int24" },
    { name: "hooks", type: "address" },
  ],
} as const;

const marketParamsType = {
  type: "tuple",
  components: [
    { name: "loanToken", type: "address" },
    { name: "collateralToken", type: "address" },
    { name: "oracle", type: "address" },
    { name: "irm", type: "address" },
    { name: "lltv", type: "uint256" },
  ],
} as const;

/** The Uniswap v4 pool id, which is the market UniswapV4Adapter and UniswapV4LiquidityAdapter report. */
export function poolId(key: PoolKey): Hex {
  return keccak256(encodeAbiParameters([poolKeyType], [key]));
}

/** The Morpho Blue market id, which is the market MorphoBlueAdapter reports. */
export function morphoMarketId(m: MarketParams): Hex {
  return keccak256(encodeAbiParameters([marketParamsType], [m]));
}

/** Action data for every adapter, in exactly the layout each adapter's plan() decodes. */
export const actions = {
  /** Exact-input swap on one Uniswap v3 pool; address(0) is ETH. The minimum is raised to the vault's floor. */
  uniswapV3Swap: (a: { tokenIn: Address; tokenOut: Address; fee: number; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.uniswapV3,
    data: encodeAbiParameters(
      [{ type: "tuple", components: [{ name: "tokenIn", type: "address" }, { name: "tokenOut", type: "address" }, { name: "fee", type: "uint24" }, { name: "amountIn", type: "uint128" }, { name: "amountOutMinimum", type: "uint128" }] }],
      [a],
    ),
  }),

  /** Exact-input swap on one Uniswap v4 pool, hook included. */
  uniswapV4Swap: (a: { key: PoolKey; zeroForOne: boolean; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.uniswapV4,
    data: encodeAbiParameters([poolKeyType, { type: "bool" }, { type: "uint128" }, { type: "uint128" }], [a.key, a.zeroForOne, a.amountIn, a.amountOutMinimum]),
  }),

  /** Supply or withdraw a Morpho Blue market's loan token; give either assets or shares, the other 0. */
  morpho: (a: { op: "supply" | "withdraw"; market: MarketParams; assets: bigint; shares: bigint }): Action => ({
    adapter: mortise.morphoBlue,
    data: encodeAbiParameters([{ type: "uint8" }, marketParamsType, { type: "uint256" }, { type: "uint256" }], [a.op === "supply" ? 0 : 1, a.market, a.assets, a.shares]),
  }),

  /** Buy or sell a Pons V2 token on its bonding curve; amounts in the launch's pair token (or ETH) and the token. */
  pons: (a: { side: "buy" | "sell"; token: Address; amountIn: bigint; minOut: bigint }): Action => ({
    adapter: mortise.pons,
    data: encodeAbiParameters([{ type: "bool" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }], [a.side === "buy", a.token, a.amountIn, a.minOut]),
  }),

  /** Buy or sell through the Flap Portal (bonding curve, or the DEX after graduation). */
  flap: (a: { tokenIn: Address; tokenOut: Address; amountIn: bigint; minOut: bigint }): Action => ({
    adapter: mortise.flap,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }], [a.tokenIn, a.tokenOut, a.amountIn, a.minOut]),
  }),

  /** Deposit assets into, withdraw assets from, or redeem shares of a listed ERC-4626 vault. */
  erc4626: (a: { op: "deposit" | "withdraw" | "redeem"; target: Address; amount: bigint }): Action => ({
    adapter: mortise.erc4626,
    data: encodeAbiParameters([{ type: "uint8" }, { type: "address" }, { type: "uint256" }], [{ deposit: 0, withdraw: 1, redeem: 2 }[a.op], a.target, a.amount]),
  }),

  /** Send an ERC-20 to a recipient the owner listed for it (market: transferMarket(token, to)). */
  transfer: (a: { token: Address; to: Address; amount: bigint }): Action => ({
    adapter: mortise.transfer,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint256" }], [a.token, a.to, a.amount]),
  }),

  /** Move a token or ETH (address(0)) to another vault of the family. */
  familyTransfer: (a: { token: Address; to: Address; amount: bigint }): Action => ({
    adapter: mortise.familyTransfer,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint256" }], [a.token, a.to, a.amount]),
  }),

  /** Wrap ETH into WETH or unwrap it. */
  weth: (a: { wrap: boolean; amount: bigint }): Action => ({
    adapter: mortise.weth,
    data: encodeAbiParameters([{ type: "bool" }, { type: "uint256" }], [a.wrap, a.amount]),
  }),

  /** Bridge an ERC-20 through Across on a listed route; recipient and outputToken are bytes32. */
  across: (b: {
    destinationChainId: bigint;
    recipient: Hex;
    inputToken: Address;
    outputToken: Hex;
    minRate: bigint;
    inputAmount: bigint;
    outputAmount: bigint;
    quoteTimestamp: number;
    fillDeadline: number;
  }): Action => ({
    adapter: mortise.across,
    data: encodeAbiParameters(
      [
        {
          type: "tuple",
          components: [
            { name: "destinationChainId", type: "uint256" },
            { name: "recipient", type: "bytes32" },
            { name: "inputToken", type: "address" },
            { name: "outputToken", type: "bytes32" },
            { name: "minRate", type: "uint256" },
            { name: "inputAmount", type: "uint256" },
            { name: "outputAmount", type: "uint256" },
            { name: "quoteTimestamp", type: "uint32" },
            { name: "fillDeadline", type: "uint32" },
          ],
        },
      ],
      [b],
    ),
  }),

  /** Uniswap v3 positions: Mint and Increase take up to amount0/amount1; Decrease takes `liquidity`. */
  uniswapV3Liquidity: (
    a:
      | { op: "mint"; token0: Address; token1: Address; fee: number; tickLower: number; tickUpper: number; amount0: bigint; amount1: bigint; amount0Min: bigint; amount1Min: bigint }
      | { op: "increase" | "decrease"; tokenId: bigint; liquidity: bigint; amount0: bigint; amount1: bigint; amount0Min: bigint; amount1Min: bigint }
      | { op: "collect" | "burn"; tokenId: bigint },
  ): Action => {
    let op: number;
    let args: Hex;
    if (a.op === "mint") {
      op = 0;
      args = encodeAbiParameters(
        [{ type: "tuple", components: [{ name: "token0", type: "address" }, { name: "token1", type: "address" }, { name: "fee", type: "uint24" }, { name: "tickLower", type: "int24" }, { name: "tickUpper", type: "int24" }, { name: "amount0", type: "uint256" }, { name: "amount1", type: "uint256" }, { name: "amount0Min", type: "uint256" }, { name: "amount1Min", type: "uint256" }] }],
        [a],
      );
    } else if (a.op === "increase" || a.op === "decrease") {
      op = a.op === "increase" ? 1 : 2;
      args = encodeAbiParameters(
        [{ type: "tuple", components: [{ name: "tokenId", type: "uint256" }, { name: "liquidity", type: "uint128" }, { name: "amount0", type: "uint256" }, { name: "amount1", type: "uint256" }, { name: "amount0Min", type: "uint256" }, { name: "amount1Min", type: "uint256" }] }],
        [a],
      );
    } else {
      op = a.op === "collect" ? 3 : 4;
      args = encodeAbiParameters([{ type: "uint256" }], [a.tokenId]);
    }
    return { adapter: mortise.uniswapV3Liquidity, data: encodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], [op, args]) };
  },

  /** Uniswap v4 positions: amounts are maximums for Mint and Increase, minimums for Decrease and Burn. */
  uniswapV4Liquidity: (
    a:
      | { op: "mint"; key: PoolKey; tickLower: number; tickUpper: number; liquidity: bigint; amount0: bigint; amount1: bigint }
      | { op: "increase" | "decrease"; tokenId: bigint; liquidity: bigint; amount0: bigint; amount1: bigint }
      | { op: "burn"; tokenId: bigint; amount0Min: bigint; amount1Min: bigint },
  ): Action => {
    let op: number;
    let args: Hex;
    if (a.op === "mint") {
      op = 0;
      args = encodeAbiParameters(
        [{ type: "tuple", components: [{ name: "key", type: "tuple", components: poolKeyType.components }, { name: "tickLower", type: "int24" }, { name: "tickUpper", type: "int24" }, { name: "liquidity", type: "uint256" }, { name: "amount0", type: "uint128" }, { name: "amount1", type: "uint128" }] }],
        [a],
      );
    } else if (a.op !== "burn") {
      op = a.op === "increase" ? 1 : 2;
      args = encodeAbiParameters(
        [{ type: "tuple", components: [{ name: "tokenId", type: "uint256" }, { name: "liquidity", type: "uint256" }, { name: "amount0", type: "uint128" }, { name: "amount1", type: "uint128" }] }],
        [a],
      );
    } else {
      op = 3;
      args = encodeAbiParameters([{ type: "uint256" }, { type: "uint128" }, { type: "uint128" }], [a.tokenId, a.amount0Min, a.amount1Min]);
    }
    return { adapter: mortise.uniswapV4Liquidity, data: encodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], [op, args]) };
  },
};

// Lowercase, as bytes32 values come back from the chain.
const addressMarket = (a: Address): Hex => pad(a.toLowerCase() as Hex, { size: 32 });
const pairHash = (a: Address, b: Address): Hex => keccak256(encodeAbiParameters([{ type: "address" }, { type: "address" }], [a, b]));

/**
 * The market id each adapter reports, which the owner allows with gate.setMarket(adapter, market, true).
 * Each one matches the adapter's plan(); the tests check them against the contracts.
 */
export const markets = {
  /** The pool address from the official v3 factory (UniswapV3Adapter and UniswapV3LiquidityAdapter). */
  uniswapV3Pool: (pool: Address) => addressMarket(pool),
  /** The PoolId (UniswapV4Adapter and UniswapV4LiquidityAdapter). */
  uniswapV4Pool: (key: PoolKey) => poolId(key),
  morpho: (m: MarketParams) => morphoMarketId(m),
  /** The token's bonding curve. */
  ponsCurve: (curve: Address) => addressMarket(curve),
  /** The pair, lower address first. */
  flapPair: (a: Address, b: Address) => (BigInt(a) < BigInt(b) ? pairHash(a, b) : pairHash(b, a)),
  erc4626: (target: Address) => addressMarket(target),
  /** Lets the transfer adapter send `token` to `to`. */
  transfer: (token: Address, to: Address) => pairHash(token, to),
  /** The token allowed to move inside the family. */
  familyTransfer: (token: Address) => addressMarket(token),
  weth: () => addressMarket(external.weth),
  acrossRoute: (r: { destinationChainId: bigint; recipient: Hex; inputToken: Address; outputToken: Hex; minRate: bigint }) =>
    keccak256(
      encodeAbiParameters(
        [{ type: "uint256" }, { type: "bytes32" }, { type: "address" }, { type: "bytes32" }, { type: "uint256" }],
        [r.destinationChainId, r.recipient, r.inputToken, r.outputToken, r.minRate],
      ),
    ),
};
