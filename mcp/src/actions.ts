import { z } from "zod";
import type { Address, Hex } from "viem";
import { actions, type Action } from "@mortiseagentvault/sdk";

// Amounts are integer strings in the token's smallest unit (wei for ETH, 1e-6 for USDG), so no precision is lost.
const amount = z.string().regex(/^\d+$/, "an integer string in the token's smallest unit");
const address = z.string().regex(/^0x[0-9a-fA-F]{40}$/, "a 0x-prefixed 20-byte address");
const bytes32 = z.string().regex(/^0x[0-9a-fA-F]{64}$/, "a 0x-prefixed 32-byte value");
const ethNote = "0x0000000000000000000000000000000000000000 is native ETH";

const poolKey = z.object({
  currency0: address,
  currency1: address,
  fee: z.number().int().min(0).max(16_777_215),
  tickSpacing: z.number().int(),
  hooks: address,
});
const marketParams = z.object({ loanToken: address, collateralToken: address, oracle: address, irm: address, lltv: amount });

export const actionSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("weth"), wrap: z.boolean().describe("true wraps ETH into WETH, false unwraps"), amount }),
  z
    .object({ kind: z.literal("uniswapV3Swap"), tokenIn: address, tokenOut: address, fee: z.number().int().describe("pool fee in hundredths of a bip, e.g. 100, 500, 3000"), amountIn: amount, amountOutMinimum: amount })
    .describe(`Exact-input swap on one Uniswap v3 pool; ${ethNote}`),
  z.object({ kind: z.literal("uniswapV4Swap"), key: poolKey, zeroForOne: z.boolean(), amountIn: amount, amountOutMinimum: amount }).describe(`Exact-input swap on one Uniswap v4 pool; ${ethNote}`),
  z
    .object({ kind: z.literal("morpho"), op: z.enum(["supply", "withdraw"]), market: marketParams, assets: amount, shares: amount })
    .describe("Supply or withdraw the loan token of a Morpho Blue market; give assets or shares, the other 0"),
  z.object({ kind: z.literal("pons"), side: z.enum(["buy", "sell"]), token: address, amountIn: amount, minOut: amount }).describe("Buy or sell a Pons token on its bonding curve"),
  z.object({ kind: z.literal("flap"), tokenIn: address, tokenOut: address, amountIn: amount, minOut: amount }).describe(`Buy or sell through the Flap Portal; ${ethNote}`),
  z.object({ kind: z.literal("erc4626"), op: z.enum(["deposit", "withdraw", "redeem"]), target: address, amount }).describe("Deposit into, withdraw from or redeem shares of an ERC-4626 vault"),
  z.object({ kind: z.literal("transfer"), token: address, to: address, amount }).describe("Send an ERC-20 to a recipient the owner listed for it"),
  z.object({ kind: z.literal("familyTransfer"), token: address, to: address, amount }).describe(`Move a token to another vault of the same family; ${ethNote}`),
  z
    .object({
      kind: z.literal("across"),
      destinationChainId: amount,
      recipient: bytes32,
      inputToken: address,
      outputToken: bytes32,
      minRate: amount,
      inputAmount: amount,
      outputAmount: amount,
      quoteTimestamp: z.number().int().nonnegative(),
      fillDeadline: z.number().int().nonnegative(),
    })
    .describe("Bridge an ERC-20 through Across on a route the owner listed"),
  z
    .object({
      kind: z.literal("uniswapV3Liquidity"),
      op: z.enum(["mint", "increase", "decrease", "collect", "burn"]),
      token0: address.optional(),
      token1: address.optional(),
      fee: z.number().int().optional(),
      tickLower: z.number().int().optional(),
      tickUpper: z.number().int().optional(),
      tokenId: amount.optional(),
      liquidity: amount.optional(),
      amount0: amount.optional(),
      amount1: amount.optional(),
      amount0Min: amount.optional(),
      amount1Min: amount.optional(),
    })
    .describe(
      "Uniswap v3 position: mint needs token0, token1, fee, ticks, amount0/1 and amount0/1Min; increase needs tokenId, amount0/1 and amount0/1Min; decrease needs tokenId, liquidity and amount0/1Min; collect and burn need tokenId",
    ),
  z
    .object({
      kind: z.literal("uniswapV4Liquidity"),
      op: z.enum(["mint", "increase", "decrease", "burn"]),
      key: poolKey.optional(),
      tickLower: z.number().int().optional(),
      tickUpper: z.number().int().optional(),
      tokenId: amount.optional(),
      liquidity: amount.optional(),
      amount0: amount.optional(),
      amount1: amount.optional(),
      amount0Min: amount.optional(),
      amount1Min: amount.optional(),
    })
    .describe("Uniswap v4 position: amounts are maximums for mint and increase, minimums for decrease and burn"),
]);

export type ActionInput = z.infer<typeof actionSchema>;

const A = (s: string) => s as Address;
const B = (s: string) => BigInt(s);
function need<T>(v: T | undefined, name: string, op: string): T {
  if (v === undefined) throw new Error(`${op} needs ${name}`);
  return v;
}

/** Turns a validated tool input into the action data the adapter decodes. */
export function toAction(a: ActionInput): Action {
  switch (a.kind) {
    case "weth":
      return actions.weth({ wrap: a.wrap, amount: B(a.amount) });
    case "uniswapV3Swap":
      return actions.uniswapV3Swap({ tokenIn: A(a.tokenIn), tokenOut: A(a.tokenOut), fee: a.fee, amountIn: B(a.amountIn), amountOutMinimum: B(a.amountOutMinimum) });
    case "uniswapV4Swap":
      return actions.uniswapV4Swap({ key: key(a.key), zeroForOne: a.zeroForOne, amountIn: B(a.amountIn), amountOutMinimum: B(a.amountOutMinimum) });
    case "morpho":
      return actions.morpho({
        op: a.op,
        market: { loanToken: A(a.market.loanToken), collateralToken: A(a.market.collateralToken), oracle: A(a.market.oracle), irm: A(a.market.irm), lltv: B(a.market.lltv) },
        assets: B(a.assets),
        shares: B(a.shares),
      });
    case "pons":
      return actions.pons({ side: a.side, token: A(a.token), amountIn: B(a.amountIn), minOut: B(a.minOut) });
    case "flap":
      return actions.flap({ tokenIn: A(a.tokenIn), tokenOut: A(a.tokenOut), amountIn: B(a.amountIn), minOut: B(a.minOut) });
    case "erc4626":
      return actions.erc4626({ op: a.op, target: A(a.target), amount: B(a.amount) });
    case "transfer":
      return actions.transfer({ token: A(a.token), to: A(a.to), amount: B(a.amount) });
    case "familyTransfer":
      return actions.familyTransfer({ token: A(a.token), to: A(a.to), amount: B(a.amount) });
    case "across":
      return actions.across({
        destinationChainId: B(a.destinationChainId),
        recipient: a.recipient as Hex,
        inputToken: A(a.inputToken),
        outputToken: a.outputToken as Hex,
        minRate: B(a.minRate),
        inputAmount: B(a.inputAmount),
        outputAmount: B(a.outputAmount),
        quoteTimestamp: a.quoteTimestamp,
        fillDeadline: a.fillDeadline,
      });
    case "uniswapV3Liquidity": {
      const op = a.op;
      const n = (name: keyof typeof a) => need(a[name] as string | undefined, name, `uniswapV3Liquidity ${op}`);
      const i = (name: keyof typeof a) => need(a[name] as number | undefined, name, `uniswapV3Liquidity ${op}`);
      if (op === "mint") {
        return actions.uniswapV3Liquidity({
          op,
          token0: A(n("token0")),
          token1: A(n("token1")),
          fee: i("fee"),
          tickLower: i("tickLower"),
          tickUpper: i("tickUpper"),
          amount0: B(n("amount0")),
          amount1: B(n("amount1")),
          amount0Min: B(n("amount0Min")),
          amount1Min: B(n("amount1Min")),
        });
      }
      // The adapter reads only the amounts on increase and only the liquidity on decrease; the field it
      // ignores is not asked for.
      if (op === "increase") {
        return actions.uniswapV3Liquidity({ op, tokenId: B(n("tokenId")), liquidity: 0n, amount0: B(n("amount0")), amount1: B(n("amount1")), amount0Min: B(n("amount0Min")), amount1Min: B(n("amount1Min")) });
      }
      if (op === "decrease") {
        return actions.uniswapV3Liquidity({ op, tokenId: B(n("tokenId")), liquidity: B(n("liquidity")), amount0: 0n, amount1: 0n, amount0Min: B(n("amount0Min")), amount1Min: B(n("amount1Min")) });
      }
      return actions.uniswapV3Liquidity({ op, tokenId: B(n("tokenId")) });
    }
    case "uniswapV4Liquidity": {
      const op = a.op;
      const n = (name: keyof typeof a) => need(a[name] as string | undefined, name, `uniswapV4Liquidity ${op}`);
      if (op === "mint") {
        return actions.uniswapV4Liquidity({
          op,
          key: key(need(a.key, "key", "uniswapV4Liquidity mint")),
          tickLower: need(a.tickLower, "tickLower", "uniswapV4Liquidity mint"),
          tickUpper: need(a.tickUpper, "tickUpper", "uniswapV4Liquidity mint"),
          liquidity: B(n("liquidity")),
          amount0: B(n("amount0")),
          amount1: B(n("amount1")),
        });
      }
      if (op === "burn") return actions.uniswapV4Liquidity({ op, tokenId: B(n("tokenId")), amount0Min: B(n("amount0Min")), amount1Min: B(n("amount1Min")) });
      return actions.uniswapV4Liquidity({ op, tokenId: B(n("tokenId")), liquidity: B(n("liquidity")), amount0: B(n("amount0")), amount1: B(n("amount1")) });
    }
  }
}

function key(k: z.infer<typeof poolKey>) {
  return { currency0: A(k.currency0), currency1: A(k.currency1), fee: k.fee, tickSpacing: k.tickSpacing, hooks: A(k.hooks) };
}
