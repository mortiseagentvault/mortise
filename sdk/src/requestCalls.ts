// The Gate calls a request's plug stands for, as the app's plug-in form builds them: adapter access, the market,
// caps and price floors for one actor. An agent that holds its vault's root (the self-run path) builds the same calls
// the app builds for an owner.
import { encodeAbiParameters, erc20Abi, getAddress, keccak256, pad, parseAbi, parseEther, parseUnits, type Address, type Hex, type PublicClient } from "viem";
import { gateAbi } from "./abis.ts";
import { ETH, mortise } from "./addresses.ts";
import { markets } from "./actions.ts";
import { gate } from "./calls.ts";
import type { Call } from "./userop.ts";
import { REQUEST_ADAPTERS, requestAdapterKey, type RequestCap, type RequestFloor, type RequestMarket, type RequestPlug } from "./request.ts";

export interface RequestToken {
  address: Address;
  symbol: string;
  decimals: number;
}

/** "ETH" or a token address, with its decimals and the symbol its contract reports. */
export async function requestToken(client: PublicClient, t: string): Promise<RequestToken> {
  if (t === "ETH" || t.toLowerCase() === ETH) return { address: ETH, symbol: "ETH", decimals: 18 };
  const address = getAddress(t);
  const decimals = await client.readContract({ address, abi: erc20Abi, functionName: "decimals" }).catch(() => {
    throw new Error(`${address} does not answer as an ERC-20 token.`);
  });
  // Only messages show the symbol; a token whose symbol() does not decode is named by its address.
  const symbol = await client.readContract({ address, abi: erc20Abi, functionName: "symbol" }).catch(() => address);
  return { address, symbol, decimals: Number(decimals) };
}

/** An amount in the token's units, refused when it has more decimals than the token, so nothing is rounded. */
export function requestUnits(amount: string, t: RequestToken): bigint {
  const a = amount.trim();
  if (!/^\d+(\.\d+)?$/.test(a)) throw new Error(`"${amount}" is not an amount such as 0.5.`);
  if ((a.split(".")[1] ?? "").length > t.decimals) throw new Error(`${t.symbol} has ${t.decimals} decimals: give the amount with at most ${t.decimals}.`);
  return parseUnits(a, t.decimals);
}

/** The Gate's rate for "at least `price` of the bought token for 1 sold": raw out per 1e36 raw in, rounded up. */
export function requestFloorRate(price: string, sellDecimals: number, buyDecimals: number): bigint {
  const p = price.trim();
  if (!/^\d+(\.\d+)?$/.test(p)) throw new Error(`"${price}" is not a number such as 0.0003.`);
  const [i, f = ""] = p.split(".");
  const scaled = BigInt(i + f) * 10n ** BigInt(36 + buyDecimals);
  const div = 10n ** BigInt(f.length + sellDecimals);
  const rate = (scaled + div - 1n) / div;
  if (rate === 0n) throw new Error("That floor is too small to express for these tokens. Give a larger price.");
  return rate;
}

const OFT_DECIMALS = 6;
const MORPHO_BLUE: Address = "0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010";
const morphoAbi = parseAbi(["function idToMarketParams(bytes32) view returns (address, address, address, address, uint256)"]);
const BAND = new Set<string>(["uniswapV3Liquidity", "uniswapV4Liquidity", "aeroLiquidity"]);

const ethFee = (v: string) => {
  if (!/^\d+(\.\d{1,18})?$/.test(v) || !(Number(v) > 0)) throw new Error("Give the highest fee per send in ETH, such as 0.003, with at most 18 decimals.");
  return parseEther(v);
};
const ltvWad = (v: string) => {
  if (!/^\d+(\.\d{1,2})?$/.test(v) || !(Number(v) > 0) || !(Number(v) < 100)) throw new Error("Give the LTV ceiling as a percent between 0 and 100, such as 60.");
  const [i, f = ""] = v.split(".");
  return BigInt(i + f.padEnd(2, "0")) * 10n ** 14n;
};
const payLimit = (v: string) => {
  if (!/^\d+(\.\d{1,6})?$/.test(v)) throw new Error("Give the limit per payment in USDG with at most 6 decimals, such as 0.10.");
  const raw = parseUnits(v, 6);
  if (raw <= 0n || raw >= 1n << 96n) throw new Error("The limit per payment must be above zero and below 2^96 units.");
  return raw;
};
const word = (a: Address) => pad(a.toLowerCase() as Hex, { size: 32 });

/** The market id of a request's market, as the adapter reports it; undefined for an adapter with none. */
export async function requestMarketId(client: PublicClient, adapter: Address, m: RequestMarket = {}): Promise<Hex | undefined> {
  const key = requestAdapterKey(adapter);
  if (!key) throw new Error(`${adapter} is not an adapter a request can name`);
  const kind = REQUEST_ADAPTERS[key];
  const tok = async (t: string | undefined) => (await requestToken(client, t ?? "")).address;
  switch (kind) {
    case "none":
      return key === "weth" ? markets.weth() : undefined;
    case "fixed":
      return key === "credit" ? markets.credit() : markets.lighter();
    case "pool":
    case "address":
      return word(getAddress(m.a!));
    case "id32":
      return m.a!.toLowerCase() as Hex;
    case "asset":
      return word(await tok(m.a));
    case "direction": {
      const [a, b] = [await tok(m.a), await tok(m.b)];
      if (a === b) throw new Error("Selling and buying must be two different tokens.");
      return markets.swapPair(a, b);
    }
    case "priors":
      return m.id ? markets.priorsBorrow(BigInt(m.id)) : markets.priorsLend();
    case "borrowLtv": {
      const id = m.a!.toLowerCase() as Hex;
      const ltv = ltvWad(m.ltv!);
      const lltv = (await client.readContract({ address: MORPHO_BLUE, abi: morphoAbi, functionName: "idToMarketParams", args: [id] }))[4];
      if (lltv === 0n) throw new Error("No Morpho Blue market has that id.");
      if (ltv >= lltv) throw new Error(`The ceiling must be below the market's LLTV of ${Number(lltv / 10n ** 14n) / 100}%.`);
      return keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [id, ltv]));
    }
    case "payerLimit": {
      const payee = getAddress(m.a!);
      if (BigInt(payee) === 0n) throw new Error("The zero address cannot be paid.");
      return markets.x402PayerLimit(payee, payLimit(m.limit!));
    }
    case "lzRoute": {
      const eid = Number(m.chain);
      if (!Number.isInteger(eid) || eid <= 0 || eid > 0xffffffff) throw new Error("Give the LayerZero endpoint id of the destination, such as 30101.");
      if (!(Number(m.minRate) > 0) || Number(m.minRate) > 1) throw new Error("Give the least received for 1 USDG sent, such as 0.99.");
      return markets.layerZeroRoute({ dstEid: eid, to: word(getAddress(m.recipient!)), minRate: requestFloorRate(m.minRate!, OFT_DECIMALS, OFT_DECIMALS), maxFee: ethFee(m.fee!) });
    }
    case "ccipRoute": {
      const sel = BigInt(m.chain!);
      if (sel === 0n || sel >= 2n ** 64n) throw new Error("Give the CCIP chain selector of the destination.");
      const token = await tok(m.a);
      if (token === ETH) throw new Error("CCIP sends a token; ETH pays the fee.");
      return markets.ccipRoute({ destinationChainSelector: sel, receiver: getAddress(m.recipient!), token, maxFee: ethFee(m.fee!) });
    }
    case "pair":
      return markets.flapPair(await tok(m.a), await tok(m.b));
    case "transfer":
      return markets.transfer(await tok(m.a), getAddress(m.recipient!));
    case "token":
      return markets.familyTransfer(await tok(m.a));
    case "route": {
      const input = await requestToken(client, m.a!);
      const chain = BigInt(m.chain!);
      if (chain <= 0n) throw new Error("Give the destination chain id.");
      const outDecimals = Number(m.outDecimals ?? String(input.decimals));
      if (!Number.isInteger(outDecimals) || outDecimals < 0 || outDecimals > 36) throw new Error("Give the output token's decimals on the destination chain.");
      return markets.acrossRoute({ destinationChainId: chain, recipient: word(getAddress(m.recipient!)), inputToken: input.address, outputToken: word(getAddress(m.outToken!)), minRate: requestFloorRate(m.minRate!, input.decimals, outDecimals) });
    }
  }
}

/** The Gate call for one cap of `actor`. */
export async function requestCapCall(client: PublicClient, actor: Address, c: RequestCap): Promise<Call> {
  const t = await requestToken(client, c.token);
  const limit = requestUnits(c.amount, t);
  if (limit <= 0n) throw new Error(`Give a cap above zero for ${t.symbol}.`);
  return gate.setCap(actor, t.address, limit, BigInt(c.days) * 86_400n);
}

/** The Gate call for one price floor; floors hold for every agent of the vault. */
export async function requestFloorCall(client: PublicClient, f: RequestFloor): Promise<Call> {
  const [sell, buy] = [await requestToken(client, f.sell), await requestToken(client, f.buy)];
  return gate.setMinRate(sell.address, buy.address, requestFloorRate(f.price, sell.decimals, buy.decimals));
}

/** The Gate calls of a request's plug for `actor`, in the order the app's plug-in form makes them. */
export async function requestPlugCalls(client: PublicClient, actor: Address, p: RequestPlug): Promise<Call[]> {
  const key = requestAdapterKey(p.adapter);
  if (!key) throw new Error(`${p.adapter} is not an adapter a request can name`);
  if (BAND.has(key)) {
    if (p.floors.length !== 2) throw new Error("A price band needs both directions: give the floor for each.");
    const [a, b] = p.floors;
    if (a!.sell.toLowerCase() !== b!.buy.toLowerCase() || a!.buy.toLowerCase() !== b!.sell.toLowerCase()) throw new Error("The two floors must be the same pair in opposite directions.");
  }
  const calls: Call[] = [gate.setAdapterAccess(actor, p.adapter, true)];
  const id = await requestMarketId(client, p.adapter, p.market);
  if (id) calls.push(gate.setMarket(p.adapter, id, true));
  for (const c of p.caps) calls.push(await requestCapCall(client, actor, c));
  for (const f of p.floors) calls.push(await requestFloorCall(client, f));
  return calls;
}

/** Turns an adapter's access for `actor` off; its markets stay listed for other agents. */
export const revokeAdapterCall = (actor: Address, adapter: Address): Call => gate.setAdapterAccess(actor, adapter, false);

/**
 * Sets a cap to zero, so the Gate refuses every spend of that token by `actor`. The period stays as it is: a lower
 * limit in the same period is a tightening a timelock lets through at once.
 */
export async function removeCapCall(client: PublicClient, vault: Address, actor: Address, token: string): Promise<Call> {
  const t = (await requestToken(client, token)).address;
  const cur = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "cap", args: [vault, actor, t] });
  if (cur.period === 0n) throw new Error(`${t} has no cap for this agent, so there is nothing to remove.`);
  return gate.setCap(actor, t, 0n, BigInt(cur.period));
}
