import { encodeAbiParameters, keccak256, pad, toHex, type Address, type Hex } from "viem";
import { creditPool, external, mortise } from "./addresses.ts";
import { callMarket, encodeCallSteps, type CallStep } from "./callAdapter.ts";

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

/** PancakeSwap Infinity PoolKey of the CL pool manager; address(0) is native ETH. */
export interface InfinityPoolKey {
  currency0: Address;
  currency1: Address;
  hooks: Address;
  poolManager: Address;
  fee: number;
  parameters: Hex;
}

/** The selector of the 1inch v6 router's swap(address,(address,address,address,address,uint256,uint256,uint256),bytes). */
const ONE_INCH_SWAP = "0x07ed2379";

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

const infinityPoolKeyType = {
  type: "tuple",
  components: [
    { name: "currency0", type: "address" },
    { name: "currency1", type: "address" },
    { name: "hooks", type: "address" },
    { name: "poolManager", type: "address" },
    { name: "fee", type: "uint24" },
    { name: "parameters", type: "bytes32" },
  ],
} as const;

const changeType = {
  type: "tuple",
  components: [
    { name: "tokenId", type: "uint256" },
    { name: "liquidity", type: "uint128" },
    { name: "amount0", type: "uint256" },
    { name: "amount1", type: "uint256" },
    { name: "amount0Min", type: "uint256" },
    { name: "amount1Min", type: "uint256" },
  ],
} as const;

/** The 65-byte signature an x402 payment through MortiseX402Escrow carries: the escrow approves by the payment's
 * digest and ignores the bytes, and facilitators that parse a signature before asking the payer contract
 * (ERC-1271) accept this one. */
export const X402_SIGNATURE: Hex = `0x${"0".repeat(63)}1${"0".repeat(63)}11b`;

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

  /** Exact-input swap on one Uniswap v2 pair; address(0) is ETH. The minimum is raised to the vault's floor. */
  uniswapV2Swap: (a: { tokenIn: Address; tokenOut: Address; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.uniswapV2,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }], [a.tokenIn, a.tokenOut, a.amountIn, a.amountOutMinimum]),
  }),

  /** Exact-input swap on one PancakeSwap v3 pool; address(0) is ETH. */
  pancakeV3Swap: (a: { tokenIn: Address; tokenOut: Address; fee: number; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.pancakeV3,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "uint128" }, { type: "uint128" }], [a.tokenIn, a.tokenOut, a.fee, a.amountIn, a.amountOutMinimum]),
  }),

  /** Exact-input swap on one PancakeSwap Infinity CL pool. */
  pancakeInfinitySwap: (a: { key: InfinityPoolKey; zeroForOne: boolean; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.pancakeInfinity,
    data: encodeAbiParameters([infinityPoolKeyType, { type: "bool" }, { type: "uint128" }, { type: "uint128" }], [a.key, a.zeroForOne, a.amountIn, a.amountOutMinimum]),
  }),

  /** Exact-input swap on one Aero Slipstream (CL) pool, chosen by tick spacing; address(0) is ETH. */
  aeroSlipstreamSwap: (a: { tokenIn: Address; tokenOut: Address; tickSpacing: number; amountIn: bigint; amountOutMinimum: bigint }): Action => ({
    adapter: mortise.aeroSlipstream,
    data: encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "int24" }, { type: "uint128" }, { type: "uint128" }], [a.tokenIn, a.tokenOut, a.tickSpacing, a.amountIn, a.amountOutMinimum]),
  }),

  /**
   * A 1inch v6 router `swap` call from 1inch's swap API, through OneInchAdapterV2; tokenOut is what the vault
   * receives, ethIn the ETH sent with it (0 for an ERC-20 input). The router pays the vault at least the call's
   * minimum from its own balance. unoswap routes are not taken: a one-pool v2 route goes through uniswapV2Swap.
   */
  oneInch: (a: { tokenOut: Address; ethIn: bigint; routerCalldata: Hex }): Action => {
    const sel = a.routerCalldata.slice(0, 10).toLowerCase();
    if (sel !== ONE_INCH_SWAP) throw new Error(`the 1inch call must be swap (${ONE_INCH_SWAP}), not ${sel}: ask the 1inch API for a swap route, or use uniswapV2Swap for one pool`);
    return {
      adapter: mortise.oneInchV2,
      data: encodeAbiParameters([{ type: "address" }, { type: "uint256" }, { type: "bytes" }], [a.tokenOut, a.ethIn, a.routerCalldata]),
    };
  },

  /** @deprecated Sushi swaps are no longer offered; this throws. Swap through oneInch, uniswapV2Swap or uniswapV3Swap. */
  sushi: (_a: { snwapCalldata: Hex }): Action => {
    throw new Error("Sushi swaps are no longer offered; swap through oneInch, uniswapV2Swap or uniswapV3Swap");
  },

  /** Supply or withdraw the loan token of a listed Lista Lending (Moolah) market; give either assets or shares, the other 0. */
  listaLending: (a: { op: "supply" | "withdraw"; market: MarketParams; assets: bigint; shares: bigint }): Action => ({
    adapter: mortise.listaLending,
    data: encodeAbiParameters([{ type: "uint8" }, marketParamsType, { type: "uint256" }, { type: "uint256" }], [a.op === "supply" ? 0 : 1, a.market, a.assets, a.shares]),
  }),

  /** Supply an asset to Aave v3 (Kaskad) or withdraw it; maxUint256 withdraws the whole position. */
  aaveV3: (a: { op: "supply" | "withdraw"; asset: Address; amount: bigint }): Action => ({
    adapter: mortise.aaveV3,
    data: encodeAbiParameters([{ type: "uint8" }, { type: "address" }, { type: "uint256" }], [a.op === "supply" ? 0 : 1, a.asset, a.amount]),
  }),

  /** The Priors credit pool: lend USDG (deposit, withdraw shares), or borrow on a listed agent identity and repay a loan. */
  priors: (
    a:
      | { op: "deposit"; amount: bigint; minShares: bigint }
      | { op: "withdraw"; shares: bigint }
      | { op: "borrow"; agentId: bigint; amount: bigint; maxFee: bigint; term: bigint }
      | { op: "repay"; loanId: bigint },
  ): Action => {
    const v =
      a.op === "deposit" ? ([0, 0n, a.amount, a.minShares, 0n] as const)
      : a.op === "withdraw" ? ([1, 0n, a.shares, 0n, 0n] as const)
      : a.op === "borrow" ? ([2, a.agentId, a.amount, a.maxFee, a.term] as const)
      : ([3, a.loanId, 0n, 0n, 0n] as const);
    return {
      adapter: mortise.priors,
      data: encodeAbiParameters([{ type: "uint8" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }, { type: "uint64" }], v),
    };
  },

  /** Beefy: a Cowcentrated Liquidity Manager (clm*) or a Beefy vault (vault*), at a listed target. */
  beefy: (
    a:
      | { op: "clmDeposit"; target: Address; amount0: bigint; amount1: bigint; minShares: bigint }
      | { op: "clmWithdraw"; target: Address; shares: bigint; minAmount0: bigint; minAmount1: bigint }
      | { op: "vaultDeposit"; target: Address; amount: bigint }
      | { op: "vaultWithdraw"; target: Address; shares: bigint },
  ): Action => {
    const v =
      a.op === "clmDeposit" ? ([0, a.target, a.amount0, a.amount1, a.minShares] as const)
      : a.op === "clmWithdraw" ? ([1, a.target, a.shares, a.minAmount0, a.minAmount1] as const)
      : a.op === "vaultDeposit" ? ([2, a.target, a.amount, 0n, 0n] as const)
      : ([3, a.target, a.shares, 0n, 0n] as const);
    return {
      adapter: mortise.beefy,
      data: encodeAbiParameters([{ type: "uint8" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }], v),
    };
  },

  /** Pendle PT on a listed market: buy with a token, sell before maturity, redeem after. amountIn is the token for buy
   * and the PT for sell and redeem; the token must be one the market's SY takes directly. */
  pendle: (a: { op: "buy" | "sell" | "redeem"; market: Address; token: Address; amountIn: bigint; minOut: bigint }): Action => ({
    adapter: mortise.pendle,
    data: encodeAbiParameters(
      [{ type: "uint8" }, { type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }],
      [{ buy: 0, sell: 1, redeem: 2 }[a.op], a.market, a.token, a.amountIn, a.minOut],
    ),
  }),

  /** Aero CL positions: Mint and Increase take up to amount0/amount1; Decrease takes `liquidity`. ERC-20 pairs only. */
  aeroLiquidity: (
    a:
      | { op: "mint"; token0: Address; token1: Address; tickSpacing: number; tickLower: number; tickUpper: number; amount0: bigint; amount1: bigint; amount0Min: bigint; amount1Min: bigint }
      | { op: "increase" | "decrease"; tokenId: bigint; liquidity: bigint; amount0: bigint; amount1: bigint; amount0Min: bigint; amount1Min: bigint }
      | { op: "collect" | "burn"; tokenId: bigint },
  ): Action => {
    let op: number;
    let args: Hex;
    if (a.op === "mint") {
      op = 0;
      args = encodeAbiParameters(
        [{ type: "tuple", components: [{ name: "token0", type: "address" }, { name: "token1", type: "address" }, { name: "tickSpacing", type: "int24" }, { name: "tickLower", type: "int24" }, { name: "tickUpper", type: "int24" }, { name: "amount0", type: "uint256" }, { name: "amount1", type: "uint256" }, { name: "amount0Min", type: "uint256" }, { name: "amount1Min", type: "uint256" }] }],
        [a],
      );
    } else if (a.op === "increase" || a.op === "decrease") {
      op = a.op === "increase" ? 1 : 2;
      args = encodeAbiParameters([changeType], [a]);
    } else {
      op = a.op === "collect" ? 3 : 4;
      args = encodeAbiParameters([{ type: "uint256" }], [a.tokenId]);
    }
    return { adapter: mortise.aeroLiquidity, data: encodeAbiParameters([{ type: "uint8" }, { type: "bytes" }], [op, args]) };
  },

  /**
   * Private AI credit: buys a note of the credit pool, closes one at what the pool's server signed is left of it, or
   * leaves without the server. The credit agent of "@mortiseagentvault/sdk/credit" makes the arguments, and `creditCall`
   * reads them.
   */
  credit: (data: Hex): Action => ({ adapter: mortise.credit, data }),

  /** USDG margin in the vault's own Lighter account: deposit (at least Lighter's 1 USDG minimum), withdraw (paid back to
   * the vault), claim a pending balance, or cancel every open order. Amounts in USDG raw units. */
  lighter: (
    a: { op: "deposit"; amount: bigint } | { op: "withdraw"; accountIndex: number; amount: bigint } | { op: "claim"; amount: bigint } | { op: "cancelAll"; accountIndex: number },
  ): Action => {
    const v =
      a.op === "deposit" ? ([0, 0, a.amount] as const)
      : a.op === "withdraw" ? ([1, a.accountIndex, a.amount] as const)
      : a.op === "claim" ? ([2, 0, a.amount] as const)
      : ([3, a.accountIndex, 0n] as const);
    return { adapter: mortise.lighter, data: encodeAbiParameters([{ type: "uint8" }, { type: "uint48" }, { type: "uint256" }], v) };
  },

  /** Send USDG over LayerZero (the USDG OFT) on a listed route; the native fee is paid from the vault's ETH. */
  layerZeroOft: (a: { dstEid: number; to: Hex; minRate: bigint; maxFee: bigint; amountLD: bigint; minAmountLD: bigint }): Action => ({
    adapter: mortise.layerZeroOft,
    data: encodeAbiParameters(
      [{ type: "uint32" }, { type: "bytes32" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }],
      [a.dstEid, a.to, a.minRate, a.maxFee, a.amountLD, a.minAmountLD],
    ),
  }),

  /** Send a token over Chainlink CCIP on a listed route to an EVM receiver; the fee is paid in ETH from the vault. */
  ccip: (a: { destinationChainSelector: bigint; receiver: Address; token: Address; maxFee: bigint; amount: bigint }): Action => ({
    adapter: mortise.ccip,
    data: encodeAbiParameters(
      [{ type: "uint64" }, { type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }],
      [a.destinationChainSelector, a.receiver, a.token, a.maxFee, a.amount],
    ),
  }),

  /** Borrow on Morpho Blue below a listed loan-to-value ceiling (maxLtv, a 1e18 fraction): collateral in and out,
   * borrow and repay. maxUint256 repays the whole debt. */
  morphoBorrow: (a: { op: "supplyCollateral" | "withdrawCollateral" | "borrow" | "repay"; market: MarketParams; amount: bigint; maxLtv: bigint }): Action => ({
    adapter: mortise.morphoBorrow,
    data: encodeAbiParameters(
      [{ type: "uint8" }, marketParamsType, { type: "uint256" }, { type: "uint256" }],
      [{ supplyCollateral: 0, withdrawCollateral: 1, borrow: 2, repay: 3 }[a.op], a.market, a.amount, a.maxLtv],
    ),
  }),

  /** The vault's ERC-8004 agent identity: register one (uri), change its URI, or set a metadata entry. */
  erc8004: (a: { op: "register"; uri: string } | { op: "setUri"; agentId: bigint; uri: string } | { op: "setMetadata"; agentId: bigint; key: string; value: Hex }): Action => {
    const v =
      a.op === "register" ? ([0, 0n, a.uri, "", "0x"] as const)
      : a.op === "setUri" ? ([1, a.agentId, a.uri, "", "0x"] as const)
      : ([2, a.agentId, "", a.key, a.value] as const);
    return {
      adapter: mortise.erc8004,
      data: encodeAbiParameters([{ type: "uint8" }, { type: "uint256" }, { type: "string" }, { type: "string" }, { type: "bytes" }], v),
    };
  },

  /** Funds one x402 payment in MortiseX402Escrow, to a payee the owner listed: the fields of the server's payment
   * requirements and a fresh random nonce. Then send x402Payment(...) to the server. */
  x402: (a: { to: Address; value: bigint; validAfter: bigint; validBefore: bigint; nonce: Hex }): Action => ({
    adapter: mortise.x402,
    data: encodeAbiParameters(
      [{ type: "address" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }, { type: "bytes32" }],
      [a.to, a.value, a.validAfter, a.validBefore, a.nonce],
    ),
  }),

  /** Calls listed functions through a MortiseCallAdapter, in order as one batch (see callStepFor and callArgs). */
  call: (adapter: Address, steps: CallStep[]): Action => ({ adapter, data: encodeCallSteps(steps) }),

  /** Funds one x402 payment at a one-time payer key, for servers that accept only a plain key as the payer. The
   * adapter checks the signed authorization pays a payee the owner listed within its limit before the vault sends
   * exactly `value` to the key. Then send x402PayerPayload(...) to the server. */
  x402Payer: (a: X402PayerPayment): Action => ({
    adapter: mortise.x402Payer,
    data: encodeAbiParameters(
      [
        { type: "address" },
        { type: "address" },
        { type: "uint256" },
        { type: "uint256" },
        { type: "uint256" },
        { type: "uint256" },
        { type: "bytes32" },
        { type: "bytes" },
      ],
      [a.payer, a.to, a.value, a.limit, a.validAfter, a.validBefore, a.nonce, a.signature],
    ),
  }),
};

/** The exact-scheme payload of an x402 payment funded with actions.x402Payer: the one-time key is the payer. */
export function x402PayerPayload(a: X402PayerPayment) {
  return {
    authorization: { from: a.payer, to: a.to, value: a.value.toString(), validAfter: a.validAfter.toString(), validBefore: a.validBefore.toString(), nonce: a.nonce },
    signature: a.signature,
  };
}

/** One payment through X402PayerAdapter: the server's authorization signed by a one-time payer key. */
export interface X402PayerPayment {
  payer: Address;
  to: Address;
  value: bigint;
  /** The limit per payment the owner listed for this payee. */
  limit: bigint;
  validAfter: bigint;
  validBefore: bigint;
  nonce: Hex;
  /** The payer key's 65-byte EIP-3009 signature of the authorization. */
  signature: Hex;
}

/** The exact-scheme payload of an x402 payment funded with actions.x402: the escrow is the EIP-3009 payer. */
export function x402Payment(a: { to: Address; value: bigint; validAfter: bigint; validBefore: bigint; nonce: Hex }) {
  return {
    authorization: { from: mortise.x402Escrow, to: a.to, value: a.value.toString(), validAfter: a.validAfter.toString(), validBefore: a.validBefore.toString(), nonce: a.nonce },
    signature: X402_SIGNATURE,
  };
}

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
  uniswapV2Pair: (pair: Address) => addressMarket(pair),
  pancakeV3Pool: (pool: Address) => addressMarket(pool),
  pancakeInfinityPool: (key: InfinityPoolKey) => keccak256(encodeAbiParameters([infinityPoolKeyType], [key])),
  /** The pool address from the Aero CL factory (AeroSlipstreamAdapter and AeroLiquidityAdapter). */
  aeroPool: (pool: Address) => addressMarket(pool),
  /** The pair as traded, tokenIn first, address(0) for ETH (OneInchAdapterV2, and the retired OneInchAdapter and SushiAdapter). */
  swapPair: (tokenIn: Address, tokenOut: Address) => pairHash(tokenIn, tokenOut),
  listaLending: (m: MarketParams) => morphoMarketId(m),
  aaveV3: (asset: Address) => addressMarket(asset),
  /** Lending to the Priors pool (deposit and withdraw). */
  priorsLend: () => keccak256(toHex("priors.lend")),
  /** Borrowing and repaying on one agent identity. */
  priorsBorrow: (agentId: bigint) => keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [keccak256(toHex("priors.borrow")), agentId])),
  beefy: (target: Address) => addressMarket(target),
  pendle: (market: Address) => addressMarket(market),
  lighter: () => keccak256(toHex("lighter.usdg")),
  /** The pool of private AI credit (CreditAdapter). */
  credit: () => addressMarket(creditPool.address),
  layerZeroRoute: (r: { dstEid: number; to: Hex; minRate: bigint; maxFee: bigint }) =>
    keccak256(encodeAbiParameters([{ type: "uint32" }, { type: "bytes32" }, { type: "uint256" }, { type: "uint256" }], [r.dstEid, r.to, r.minRate, r.maxFee])),
  ccipRoute: (r: { destinationChainSelector: bigint; receiver: Address; token: Address; maxFee: bigint }) =>
    keccak256(encodeAbiParameters([{ type: "uint64" }, { type: "address" }, { type: "address" }, { type: "uint256" }], [r.destinationChainSelector, r.receiver, r.token, r.maxFee])),
  /** A Morpho Blue market with the loan-to-value ceiling the owner allows on it. */
  morphoBorrow: (m: MarketParams, maxLtv: bigint) => keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [morphoMarketId(m), maxLtv])),
  erc8004: () => keccak256(toHex("erc8004.identity")),
  /** An x402 payee; it must be listed even when the agent has open markets. */
  x402Payee: (to: Address) => addressMarket(to),
  /** An x402 payee paid through a one-time key, with the most one payment may carry (USDG raw units, below 2^96);
   * it must be listed even when the agent has open markets. */
  x402PayerLimit: (to: Address, limit: bigint): Hex => {
    if (limit < 0n || limit >= 1n << 96n) throw new Error("the limit per payment must fit 96 bits");
    return pad(toHex((limit << 160n) | BigInt(to)), { size: 32 });
  },
  /** Listed function `index` of a call adapter, with its target and selector (the adapter's marketOf(index)). */
  callAdapter: (index: number, target: Address, selector: Hex) => callMarket(index, target, selector),
  acrossRoute: (r: { destinationChainId: bigint; recipient: Hex; inputToken: Address; outputToken: Hex; minRate: bigint }) =>
    keccak256(
      encodeAbiParameters(
        [{ type: "uint256" }, { type: "bytes32" }, { type: "address" }, { type: "bytes32" }, { type: "uint256" }],
        [r.destinationChainId, r.recipient, r.inputToken, r.outputToken, r.minRate],
      ),
    ),
};
