import { z } from "zod";
import type { Address, Hex } from "viem";
import { actions, callArgs, callFunction, type Action, type CallStep } from "@mortiseagentvault/sdk";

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
const hex = z.string().regex(/^0x([0-9a-fA-F]{2})*$/, "0x-prefixed hex bytes");
const infinityKey = z.object({
  currency0: address,
  currency1: address,
  hooks: address,
  poolManager: address,
  fee: z.number().int().min(0).max(16_777_215),
  parameters: bytes32,
});
const liquidityFields = {
  token0: address.optional(),
  token1: address.optional(),
  tickLower: z.number().int().optional(),
  tickUpper: z.number().int().optional(),
  tokenId: amount.optional(),
  liquidity: amount.optional(),
  amount0: amount.optional(),
  amount1: amount.optional(),
  amount0Min: amount.optional(),
  amount1Min: amount.optional(),
};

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
  z.object({ kind: z.literal("uniswapV2Swap"), tokenIn: address, tokenOut: address, amountIn: amount, amountOutMinimum: amount }).describe(`Exact-input swap on one Uniswap v2 pair; ${ethNote}`),
  z
    .object({ kind: z.literal("pancakeV3Swap"), tokenIn: address, tokenOut: address, fee: z.number().int().describe("pool fee in hundredths of a bip, e.g. 100, 500, 2500"), amountIn: amount, amountOutMinimum: amount })
    .describe(`Exact-input swap on one PancakeSwap v3 pool; ${ethNote}`),
  z.object({ kind: z.literal("pancakeInfinitySwap"), key: infinityKey, zeroForOne: z.boolean(), amountIn: amount, amountOutMinimum: amount }).describe(`Exact-input swap on one PancakeSwap Infinity CL pool; ${ethNote}`),
  z
    .object({ kind: z.literal("aeroSlipstreamSwap"), tokenIn: address, tokenOut: address, tickSpacing: z.number().int(), amountIn: amount, amountOutMinimum: amount })
    .describe(`Exact-input swap on one Aero Slipstream pool, chosen by tick spacing; ${ethNote}`),
  z
    .object({ kind: z.literal("oneInch"), tokenOut: address, ethIn: amount.describe("ETH sent with the call, 0 for an ERC-20 input"), routerCalldata: hex.describe("the 1inch v6 router call from 1inch's swap API, paying the vault") })
    .describe(`A swap through the 1inch router; ${ethNote}`),
  z.object({ kind: z.literal("sushi"), snwapCalldata: hex.describe("the RedSnwapper snwap call from Sushi's swap API, with the vault as recipient") }).describe("A swap through Sushi's RedSnwapper"),
  z
    .object({ kind: z.literal("listaLending"), op: z.enum(["supply", "withdraw"]), market: marketParams, assets: amount, shares: amount })
    .describe("Supply or withdraw the loan token of a listed Lista Lending market; give assets or shares, the other 0"),
  z
    .object({ kind: z.literal("aaveV3"), op: z.enum(["supply", "withdraw"]), asset: address, amount: amount.describe("115792089237316195423570985008687907853269984665640564039457584007913129639935 withdraws everything") })
    .describe("Supply an asset to Aave v3 (Kaskad) or withdraw it"),
  z
    .object({
      kind: z.literal("priors"),
      op: z.enum(["deposit", "withdraw", "borrow", "repay"]),
      amount: amount.optional(),
      minShares: amount.optional(),
      shares: amount.optional(),
      agentId: amount.optional(),
      maxFee: amount.optional(),
      term: amount.optional(),
      loanId: amount.optional(),
    })
    .describe("The Priors credit pool: deposit needs amount and minShares; withdraw needs shares; borrow needs agentId, amount, maxFee and term (seconds); repay needs loanId"),
  z
    .object({
      kind: z.literal("beefy"),
      op: z.enum(["clmDeposit", "clmWithdraw", "vaultDeposit", "vaultWithdraw"]),
      target: address,
      amount: amount.optional(),
      amount0: amount.optional(),
      amount1: amount.optional(),
      minShares: amount.optional(),
      shares: amount.optional(),
      minAmount0: amount.optional(),
      minAmount1: amount.optional(),
    })
    .describe("Beefy at a listed target: clmDeposit needs amount0, amount1, minShares; clmWithdraw needs shares, minAmount0, minAmount1; vaultDeposit needs amount; vaultWithdraw needs shares"),
  z
    .object({ kind: z.literal("pendle"), op: z.enum(["buy", "sell", "redeem"]), market: address, token: address, amountIn: amount, minOut: amount })
    .describe("Pendle PT on a listed market: amountIn is the token for buy and the PT for sell and redeem"),
  z
    .object({ kind: z.literal("aeroLiquidity"), op: z.enum(["mint", "increase", "decrease", "collect", "burn"]), tickSpacing: z.number().int().optional(), ...liquidityFields })
    .describe("Aero CL position: mint needs token0, token1, tickSpacing, ticks, amount0/1 and amount0/1Min; increase needs tokenId, amount0/1 and amount0/1Min; decrease needs tokenId, liquidity and amount0/1Min; collect and burn need tokenId"),
  z
    .object({ kind: z.literal("lighter"), op: z.enum(["deposit", "withdraw", "claim", "cancelAll"]), accountIndex: z.number().int().nonnegative().optional(), amount: amount.optional() })
    .describe("USDG margin in the vault's Lighter account: deposit and claim need amount; withdraw needs accountIndex and amount; cancelAll needs accountIndex"),
  z
    .object({ kind: z.literal("layerZeroOft"), dstEid: z.number().int().nonnegative(), to: bytes32, minRate: amount, maxFee: amount, amountLD: amount, minAmountLD: amount })
    .describe("Send USDG over LayerZero on a listed route; the native fee comes from the vault's ETH"),
  z
    .object({ kind: z.literal("ccip"), destinationChainSelector: amount, receiver: address, token: address, maxFee: amount, amount })
    .describe("Send a token over Chainlink CCIP on a listed route; the fee comes from the vault's ETH"),
  z
    .object({ kind: z.literal("morphoBorrow"), op: z.enum(["supplyCollateral", "withdrawCollateral", "borrow", "repay"]), market: marketParams, amount, maxLtv: amount.describe("the listed loan-to-value ceiling, a 1e18 fraction") })
    .describe("Borrow on Morpho Blue under the ceiling the owner listed"),
  z
    .object({ kind: z.literal("erc8004"), op: z.enum(["register", "setUri", "setMetadata"]), agentId: amount.optional(), uri: z.string().optional(), key: z.string().optional(), value: hex.optional() })
    .describe("The vault's ERC-8004 identity: register needs uri; setUri needs agentId and uri; setMetadata needs agentId, key and value"),
  z
    .object({
      kind: z.literal("call"),
      adapter: address.describe("a call adapter the owner lets this agent use (mortise_call_adapters lists them)"),
      steps: z
        .array(
          z.object({
            spec: z.number().int().min(0).max(63).describe("the listed function's index in the adapter"),
            value: amount.optional().describe("ETH the call carries, in wei; 0 when left out"),
            signature: z.string().max(400).optional().describe("the listed function, such as report(uint256); checked against the adapter's selector before anything is sent"),
            values: z
              .array(z.union([z.string().max(200), z.boolean()]))
              .max(32)
              .optional()
              .describe("with signature: the arguments in order; integers as decimal strings, addresses and fixed bytes as 0x hex, booleans as true or false"),
            args: hex.optional().describe("instead of signature and values: the argument words as raw hex, 32 bytes each"),
          }),
        )
        .min(1)
        .max(16),
    })
    .describe("Calls functions the owner listed in a call adapter, such as a protocol's keeper function, in order as one batch; the adapter fixes each function's target, argument limits, ETH limit and minimum interval"),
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
    case "uniswapV2Swap":
      return actions.uniswapV2Swap({ tokenIn: A(a.tokenIn), tokenOut: A(a.tokenOut), amountIn: B(a.amountIn), amountOutMinimum: B(a.amountOutMinimum) });
    case "pancakeV3Swap":
      return actions.pancakeV3Swap({ tokenIn: A(a.tokenIn), tokenOut: A(a.tokenOut), fee: a.fee, amountIn: B(a.amountIn), amountOutMinimum: B(a.amountOutMinimum) });
    case "pancakeInfinitySwap":
      return actions.pancakeInfinitySwap({
        key: { currency0: A(a.key.currency0), currency1: A(a.key.currency1), hooks: A(a.key.hooks), poolManager: A(a.key.poolManager), fee: a.key.fee, parameters: a.key.parameters as Hex },
        zeroForOne: a.zeroForOne,
        amountIn: B(a.amountIn),
        amountOutMinimum: B(a.amountOutMinimum),
      });
    case "aeroSlipstreamSwap":
      return actions.aeroSlipstreamSwap({ tokenIn: A(a.tokenIn), tokenOut: A(a.tokenOut), tickSpacing: a.tickSpacing, amountIn: B(a.amountIn), amountOutMinimum: B(a.amountOutMinimum) });
    case "oneInch":
      return actions.oneInch({ tokenOut: A(a.tokenOut), ethIn: B(a.ethIn), routerCalldata: a.routerCalldata as Hex });
    case "sushi":
      return actions.sushi({ snwapCalldata: a.snwapCalldata as Hex });
    case "listaLending":
      return actions.listaLending({ op: a.op, market: market(a.market), assets: B(a.assets), shares: B(a.shares) });
    case "aaveV3":
      return actions.aaveV3({ op: a.op, asset: A(a.asset), amount: B(a.amount) });
    case "priors": {
      const n = (name: keyof typeof a) => B(need(a[name] as string | undefined, name, `priors ${a.op}`));
      if (a.op === "deposit") return actions.priors({ op: "deposit", amount: n("amount"), minShares: n("minShares") });
      if (a.op === "withdraw") return actions.priors({ op: "withdraw", shares: n("shares") });
      if (a.op === "borrow") return actions.priors({ op: "borrow", agentId: n("agentId"), amount: n("amount"), maxFee: n("maxFee"), term: n("term") });
      return actions.priors({ op: "repay", loanId: n("loanId") });
    }
    case "beefy": {
      const n = (name: keyof typeof a) => B(need(a[name] as string | undefined, name, `beefy ${a.op}`));
      const target = A(a.target);
      if (a.op === "clmDeposit") return actions.beefy({ op: "clmDeposit", target, amount0: n("amount0"), amount1: n("amount1"), minShares: n("minShares") });
      if (a.op === "clmWithdraw") return actions.beefy({ op: "clmWithdraw", target, shares: n("shares"), minAmount0: n("minAmount0"), minAmount1: n("minAmount1") });
      if (a.op === "vaultDeposit") return actions.beefy({ op: "vaultDeposit", target, amount: n("amount") });
      return actions.beefy({ op: "vaultWithdraw", target, shares: n("shares") });
    }
    case "pendle":
      return actions.pendle({ op: a.op, market: A(a.market), token: A(a.token), amountIn: B(a.amountIn), minOut: B(a.minOut) });
    case "aeroLiquidity": {
      const op = a.op;
      const n = (name: keyof typeof a) => need(a[name] as string | undefined, name, `aeroLiquidity ${op}`);
      const i = (name: keyof typeof a) => need(a[name] as number | undefined, name, `aeroLiquidity ${op}`);
      if (op === "mint") {
        return actions.aeroLiquidity({
          op,
          token0: A(n("token0")),
          token1: A(n("token1")),
          tickSpacing: i("tickSpacing"),
          tickLower: i("tickLower"),
          tickUpper: i("tickUpper"),
          amount0: B(n("amount0")),
          amount1: B(n("amount1")),
          amount0Min: B(n("amount0Min")),
          amount1Min: B(n("amount1Min")),
        });
      }
      if (op === "increase") {
        return actions.aeroLiquidity({ op, tokenId: B(n("tokenId")), liquidity: 0n, amount0: B(n("amount0")), amount1: B(n("amount1")), amount0Min: B(n("amount0Min")), amount1Min: B(n("amount1Min")) });
      }
      if (op === "decrease") {
        return actions.aeroLiquidity({ op, tokenId: B(n("tokenId")), liquidity: B(n("liquidity")), amount0: 0n, amount1: 0n, amount0Min: B(n("amount0Min")), amount1Min: B(n("amount1Min")) });
      }
      return actions.aeroLiquidity({ op, tokenId: B(n("tokenId")) });
    }
    case "lighter": {
      const op = a.op;
      const amt = () => B(need(a.amount, "amount", `lighter ${op}`));
      const idx = () => need(a.accountIndex, "accountIndex", `lighter ${op}`);
      if (op === "deposit") return actions.lighter({ op, amount: amt() });
      if (op === "claim") return actions.lighter({ op, amount: amt() });
      if (op === "withdraw") return actions.lighter({ op, accountIndex: idx(), amount: amt() });
      return actions.lighter({ op, accountIndex: idx() });
    }
    case "layerZeroOft":
      return actions.layerZeroOft({ dstEid: a.dstEid, to: a.to as Hex, minRate: B(a.minRate), maxFee: B(a.maxFee), amountLD: B(a.amountLD), minAmountLD: B(a.minAmountLD) });
    case "ccip":
      return actions.ccip({ destinationChainSelector: B(a.destinationChainSelector), receiver: A(a.receiver), token: A(a.token), maxFee: B(a.maxFee), amount: B(a.amount) });
    case "morphoBorrow":
      return actions.morphoBorrow({ op: a.op, market: market(a.market), amount: B(a.amount), maxLtv: B(a.maxLtv) });
    case "erc8004": {
      const op = a.op;
      if (op === "register") return actions.erc8004({ op, uri: need(a.uri, "uri", "erc8004 register") });
      const agentId = B(need(a.agentId, "agentId", `erc8004 ${op}`));
      if (op === "setUri") return actions.erc8004({ op, agentId, uri: need(a.uri, "uri", "erc8004 setUri") });
      return actions.erc8004({ op, agentId, key: need(a.key, "key", "erc8004 setMetadata"), value: need(a.value, "value", "erc8004 setMetadata") as Hex });
    }
    case "call":
      return actions.call(A(a.adapter), a.steps.map(callStepOf));
  }
}

/** A call step's argument words: from the signature and values, or the raw words as given. */
export function callStepOf(st: { spec: number; value?: string; signature?: string; values?: (string | boolean)[]; args?: string }): CallStep {
  const value = st.value === undefined ? 0n : B(st.value);
  if (st.signature !== undefined) {
    if (st.args !== undefined) throw new Error(`call step ${st.spec}: give signature and values, or args, not both`);
    const fn = callFunction(st.signature);
    const values = st.values ?? [];
    if (values.length !== fn.inputs.length) throw new Error(`${fn.name} takes ${fn.inputs.length} arguments, ${values.length} given`);
    const typed = fn.inputs.map((p, i) => {
      const v = values[i]!;
      const where = `${fn.name} argument ${i + 1} (${p.type})`;
      if (/^u?int\d*$/.test(p.type)) {
        if (typeof v !== "string" || !/^-?\d+$/.test(v)) throw new Error(`${where}: give the integer as a decimal string`);
        return BigInt(v);
      }
      if (p.type === "bool") {
        if (typeof v === "boolean") return v;
        if (v === "true" || v === "false") return v === "true";
        throw new Error(`${where}: give true or false`);
      }
      if (p.type === "address" || /^bytes\d+$/.test(p.type)) {
        const digits = p.type === "address" ? 40 : 2 * Number(p.type.slice(5));
        if (typeof v !== "string" || !new RegExp(`^0x[0-9a-fA-F]{${digits}}$`).test(v)) throw new Error(`${where}: give 0x and exactly ${digits} hex digits`);
        return v;
      }
      throw new Error(`${where}: only fixed-size arguments go by signature; give the raw words in args instead`);
    });
    return { spec: st.spec, value, args: callArgs(st.signature, typed) };
  }
  if (st.values !== undefined) throw new Error(`call step ${st.spec}: values need the signature they are for`);
  if (st.args === undefined) throw new Error(`call step ${st.spec}: give signature and values, or args`);
  return { spec: st.spec, value, args: st.args as Hex };
}

function market(m: z.infer<typeof marketParams>) {
  return { loanToken: A(m.loanToken), collateralToken: A(m.collateralToken), oracle: A(m.oracle), irm: A(m.irm), lltv: B(m.lltv) };
}

function key(k: z.infer<typeof poolKey>) {
  return { currency0: A(k.currency0), currency1: A(k.currency1), fee: k.fee, tickSpacing: k.tickSpacing, hooks: A(k.hooks) };
}
