import { bytesToHex, getAddress, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";
import { gateAbi } from "./abis.ts";
import { actions, markets, x402Payment } from "./actions.ts";
import { mortise } from "./addresses.ts";
import { actionReceipt, sendActions, type ActionReceipt, type SendOptions } from "./agent.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const NETWORKS = ["eip155:4663", "robinhood"];

/** One entry of a server's x402 `accepts`, as v2 (amount) or v1 (maxAmountRequired) sends it. */
export interface X402Requirement {
  scheme: string;
  network: string;
  amount?: string;
  maxAmountRequired?: string;
  asset: string;
  payTo: string;
  maxTimeoutSeconds?: number;
  extra?: Record<string, unknown>;
  [key: string]: unknown;
}

/** What a server asked for in its 402 answer: the version, every option, and the resource (v2). */
export interface X402Required {
  x402Version: number;
  accepts: X402Requirement[];
  resource?: unknown;
  extensions?: unknown;
}

// UTF-8 JSON in base64, as x402's headers carry it.
const toBase64 = (s: string) => btoa(Array.from(new TextEncoder().encode(s), (c) => String.fromCharCode(c)).join(""));
const fromBase64 = (s: string) => new TextDecoder().decode(Uint8Array.from(atob(s), (c) => c.charCodeAt(0)));

/** Reads a 402 answer: the PAYMENT-REQUIRED header (v2), or the JSON body (v1). */
export function x402Required(headers: Headers, body: unknown): X402Required {
  const header = headers.get("payment-required");
  const required = (header ? JSON.parse(fromBase64(header)) : body) as X402Required | undefined;
  if (!required || !Array.isArray(required.accepts)) throw new Error("the answer carries no x402 payment requirements");
  return required;
}

/** The option a Mortise vault can pay: exact scheme, Robinhood Chain, USDG. */
export function robinhoodUsdg(required: X402Required): X402Requirement {
  const r = required.accepts.find((a) => a.scheme === "exact" && NETWORKS.includes(a.network) && a.asset.toLowerCase() === USDG.toLowerCase());
  if (!r) throw new Error(`the server takes no USDG on Robinhood Chain: ${required.accepts.map((a) => `${a.network} ${a.asset}`).join(", ")}`);
  return r;
}

/**
 * The fields of one payment for a requirement, valid from 10 minutes ago until the server's timeout (at most an hour).
 * The window holds by the chain's clock, which the escrow reads, and by this machine's, which a facilitator reads.
 */
export function x402Terms(r: X402Requirement, chainNow: bigint) {
  const value = BigInt(r.amount ?? r.maxAmountRequired ?? "0");
  if (value <= 0n) throw new Error("the requirement names no amount");
  const nonce = bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
  const timeout = BigInt(Math.min(Math.max(Number(r.maxTimeoutSeconds ?? 300), 60), 3600));
  const wallNow = BigInt(Math.floor(Date.now() / 1000));
  const earliest = chainNow < wallNow ? chainNow : wallNow;
  const latest = chainNow > wallNow ? chainNow : wallNow;
  return { to: getAddress(r.payTo), value, validAfter: earliest - 600n, validBefore: latest + timeout, nonce };
}

/** The request header that carries a payment funded in the escrow: PAYMENT-SIGNATURE (v2) or X-PAYMENT (v1). */
export function x402Header(required: X402Required, r: X402Requirement, terms: ReturnType<typeof x402Terms>): Record<string, string> {
  const payload = x402Payment(terms);
  if (required.x402Version === 1) return { "X-PAYMENT": toBase64(JSON.stringify({ x402Version: 1, scheme: "exact", network: r.network, payload })) };
  const body = { x402Version: required.x402Version, payload, resource: required.resource, accepted: r, ...(required.extensions ? { extensions: required.extensions } : {}) };
  return { "PAYMENT-SIGNATURE": toBase64(JSON.stringify(body)) };
}

/** The server's settlement answer, from PAYMENT-RESPONSE (v2) or X-PAYMENT-RESPONSE (v1), if it sent one. */
export function x402Settlement(headers: Headers): Record<string, unknown> | undefined {
  const h = headers.get("payment-response") ?? headers.get("x-payment-response");
  if (!h) return undefined;
  try {
    return JSON.parse(fromBase64(h)) as Record<string, unknown>;
  } catch {
    return undefined;
  }
}

/** Whether USDG has marked the escrow's authorization used, which is what a collected payment leaves behind. */
export function x402Collected(client: PublicClient, nonce: Hex): Promise<boolean> {
  return client.readContract({
    address: USDG,
    abi: [{ type: "function", name: "authorizationState", inputs: [{ type: "address" }, { type: "bytes32" }], outputs: [{ type: "bool" }], stateMutability: "view" }],
    functionName: "authorizationState",
    args: [mortise.x402Escrow, nonce],
  });
}

/** A failure after the payment's terms were fixed: `terms.nonce` is what x402Escrow.reclaim needs if it was funded. */
export class X402PaymentError extends Error {
  readonly terms: ReturnType<typeof x402Terms>;
  constructor(message: string, terms: ReturnType<typeof x402Terms>, cause: unknown) {
    super(message, { cause });
    this.name = "X402PaymentError";
    this.terms = terms;
  }
}

export interface X402Result {
  status: number;
  body: string;
  /** Whether the server collected the payment; if not, x402Escrow.reclaim(nonce) returns it after validBefore. */
  collected: boolean;
  settlement?: Record<string, unknown>;
  funding: ActionReceipt;
  terms: ReturnType<typeof x402Terms>;
}

/**
 * Pays an x402 resource from the vault through MortiseX402Escrow, as the agent: reads the 402 answer, funds one payment
 * to the payee the owner listed, and asks again with the payment. The server's facilitator must accept a contract
 * payer (ERC-1271), as the official @x402/evm facilitator does. Refuses a price above `maxValue` (USDG raw units).
 */
export async function payX402(
  client: PublicClient,
  wallet: Wallet,
  vault: Address,
  url: string,
  o: { init?: RequestInit; maxValue: bigint; send?: SendOptions },
): Promise<X402Result> {
  const first = await fetch(url, o.init);
  if (first.status !== 402) throw new Error(`expected a 402 answer from ${url}, got ${first.status}`);
  let body: unknown;
  try {
    body = await first.json();
  } catch {
    body = undefined;
  }
  const required = x402Required(first.headers, body);
  const r = robinhoodUsdg(required);
  const terms = x402Terms(r, (await client.getBlock()).timestamp);
  if (terms.value > o.maxValue) throw new Error(`the price ${terms.value} is above the ${o.maxValue} USDG raw units allowed`);
  const listed = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [vault, mortise.x402, markets.x402Payee(terms.to)] });
  if (!listed) throw new Error(`the payee ${terms.to} is not listed: the owner lists it with gate.setMarket(mortise.x402, markets.x402Payee(payee), true)`);
  let funding: ActionReceipt;
  try {
    funding = await actionReceipt(client, await sendActions(client, wallet, vault, [actions.x402(terms)], o.send));
  } catch (err) {
    throw new X402PaymentError(`funding the payment failed or was not confirmed: ${(err as Error).message}`, terms, err);
  }
  try {
    const paid = await fetch(url, { ...o.init, headers: { ...Object.fromEntries(new Headers(o.init?.headers).entries()), ...x402Header(required, r, terms) } });
    return { status: paid.status, body: await paid.text(), collected: await x402Collected(client, terms.nonce), settlement: x402Settlement(paid.headers), funding, terms };
  } catch (err) {
    throw new X402PaymentError(`the payment was funded but sending it failed: ${(err as Error).message}`, terms, err);
  }
}
