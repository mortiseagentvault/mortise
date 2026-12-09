import {
  bytesToHex,
  encodeAbiParameters,
  encodeFunctionData,
  encodePacked,
  getAddress,
  keccak256,
  toHex,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { privateKeyToAccount, sign } from "viem/accounts";
import { gateAbi } from "./abis.ts";
import { actions, markets, x402Payment, x402PayerPayload, type X402PayerPayment } from "./actions.ts";
import { mortise, x402PayerDeployBlock } from "./addresses.ts";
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

// The longest window the escrow and X402PayerAdapter accept (their MAX_WINDOW), less a minute of margin.
const MAX_WINDOW = 86_400n - 60n;
// A seller that names no extra.minValidSeconds gets at most an hour, so an uncollected payment comes back soon.
const PLAIN_CAP = 3_600n;
// Above a seller's minValidSeconds, for the seconds between the quote and the seller reading the payment.
const SLACK = 300n;

/** The seller's maxTimeoutSeconds: 300 when it names none or an unusable one, `longest` for an endless one. */
function timeoutOf(v: unknown, longest: bigint): bigint {
  const n = v === undefined || v === null ? Number.NaN : Number(v);
  if (!(n > 0)) return 300n;
  return Number.isFinite(n) ? BigInt(Math.ceil(n)) : longest;
}

/** The seller's extra.minValidSeconds, rounded up: 0 when it names none. */
function minValidOf(v: unknown): bigint {
  const n = v === undefined || v === null ? Number.NaN : Number(v);
  if (!(n > 0)) return 0n;
  if (!Number.isFinite(n)) throw new Error("the server asks for a payment valid forever; nothing was paid");
  return BigInt(Math.ceil(n));
}

/**
 * The fields of one payment for a requirement, valid from 10 minutes ago until the server's maxTimeoutSeconds (at most
 * an hour). A seller that collects only once the work is done names extra.minValidSeconds: its payment stays valid
 * for its maxTimeoutSeconds and at least five minutes past its minValidSeconds, up to the day the contracts allow.
 * The window holds by the chain's clock, which the contracts read, and by this machine's, which a facilitator reads.
 */
export function x402Terms(r: X402Requirement, chainNow: bigint) {
  const value = BigInt(r.amount ?? r.maxAmountRequired ?? "0");
  if (value <= 0n) throw new Error("the requirement names no amount");
  const nonce = bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
  const wallNow = BigInt(Math.floor(Date.now() / 1000));
  const earliest = chainNow < wallNow ? chainNow : wallNow;
  const latest = chainNow > wallNow ? chainNow : wallNow;
  // validBefore is counted from the later clock, and the contracts bound it from the chain's.
  const longest = MAX_WINDOW - (latest - chainNow);
  if (longest < 60n) throw new Error(`this machine's clock is ${latest - chainNow} seconds ahead of the chain's; nothing was paid`);
  const minValid = minValidOf(r.extra?.minValidSeconds);
  let timeout = timeoutOf(r.maxTimeoutSeconds, longest);
  if (minValid === 0n) {
    if (timeout > PLAIN_CAP) timeout = PLAIN_CAP;
  } else {
    if (minValid + SLACK > longest) {
      throw new Error(
        longest < PLAIN_CAP
          ? `this machine's clock is ${latest - chainNow} seconds ahead of the chain's; nothing was paid`
          : `the server asks for a payment valid ${minValid} seconds; a Mortise payment stays open at most ${longest - SLACK}; nothing was paid`,
      );
    }
    if (timeout < minValid + SLACK) timeout = minValid + SLACK;
  }
  if (timeout < 60n) timeout = 60n;
  if (timeout > longest) timeout = longest;
  return { to: getAddress(r.payTo), value, validAfter: earliest - 600n, validBefore: latest + timeout, nonce };
}

/** The request header that carries a payment funded in the escrow: PAYMENT-SIGNATURE (v2) or X-PAYMENT (v1). */
export function x402Header(required: X402Required, r: X402Requirement, terms: ReturnType<typeof x402Terms>): Record<string, string> {
  return x402HeaderFor(required, r, x402Payment(terms));
}

/** The request header for any exact-scheme payload: PAYMENT-SIGNATURE (v2) or X-PAYMENT (v1). */
export function x402HeaderFor(required: X402Required, r: X402Requirement, payload: unknown): Record<string, string> {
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

/**
 * Sends a paid request. While the server answers 402 and the payment is still open (not collected, its validBefore
 * more than 10 seconds away), sends the same request again after 1, 2 and 4 seconds: a facilitator whose node is a few
 * blocks behind may not see the funding yet. The authorization settles at most once, so a repeat cannot pay twice.
 * `init.body`, if any, must be a string, so it can be sent again. `o.until` (milliseconds, as Date.now) is when the
 * caller stops waiting: no request is sent again after it.
 */
export async function x402SendPaid(
  url: string,
  init: RequestInit,
  collected: () => Promise<boolean>,
  validBefore: bigint,
  o: { delaysMs?: number[]; until?: number } = {},
) {
  const delaysMs = o.delaysMs ?? [1_000, 2_000, 4_000];
  for (let i = 0; ; i++) {
    const response = await fetch(url, init);
    const body = await response.text();
    const done = await collected();
    const wait = delaysMs[i];
    const at = wait === undefined ? 0 : Date.now() + wait;
    if (response.status !== 402 || done || wait === undefined || BigInt(Math.floor(at / 1000)) + 10n >= validBefore || (o.until !== undefined && at >= o.until)) {
      return { response, body, collected: done, attempts: i + 1 };
    }
    await new Promise((r) => setTimeout(r, wait));
  }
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
    const init = { ...o.init, headers: { ...Object.fromEntries(new Headers(o.init?.headers).entries()), ...x402Header(required, r, terms) } };
    const paid = await x402SendPaid(url, init, () => x402Collected(client, terms.nonce), terms.validBefore);
    return { status: paid.response.status, body: paid.body, collected: paid.collected, settlement: x402Settlement(paid.response.headers), funding, terms };
  } catch (err) {
    throw new X402PaymentError(`the payment was funded but sending it failed: ${(err as Error).message}`, terms, err);
  }
}

/*//////////////////////////////////////////////////////////////
                         ONE-TIME PAYER KEYS
//////////////////////////////////////////////////////////////*/

const TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
  toHex("TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"),
);

const usdg3009Abi = [
  { type: "function", name: "DOMAIN_SEPARATOR", inputs: [], outputs: [{ type: "bytes32" }], stateMutability: "view" },
  { type: "function", name: "balanceOf", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }], stateMutability: "view" },
  { type: "function", name: "authorizationState", inputs: [{ type: "address" }, { type: "bytes32" }], outputs: [{ type: "bool" }], stateMutability: "view" },
  {
    type: "function",
    name: "transferWithAuthorization",
    inputs: [
      { name: "from", type: "address" },
      { name: "to", type: "address" },
      { name: "value", type: "uint256" },
      { name: "validAfter", type: "uint256" },
      { name: "validBefore", type: "uint256" },
      { name: "nonce", type: "bytes32" },
      { name: "signature", type: "bytes" },
    ],
    outputs: [],
    stateMutability: "nonpayable",
  },
] as const;

interface Authorization {
  from: Address;
  to: Address;
  value: bigint;
  validAfter: bigint;
  validBefore: bigint;
  nonce: Hex;
}

/** Signs a USDG TransferWithAuthorization with `key`, under the token's own EIP-712 domain read from the chain. */
export async function signUsdgAuthorization(client: PublicClient, key: Hex, a: Authorization): Promise<Hex> {
  const domain = await client.readContract({ address: USDG, abi: usdg3009Abi, functionName: "DOMAIN_SEPARATOR" });
  const structHash = keccak256(
    encodeAbiParameters(
      [{ type: "bytes32" }, { type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }, { type: "uint256" }, { type: "bytes32" }],
      [TRANSFER_WITH_AUTHORIZATION_TYPEHASH, a.from, a.to, a.value, a.validAfter, a.validBefore, a.nonce],
    ),
  );
  return sign({ hash: keccak256(encodePacked(["bytes2", "bytes32", "bytes32"], ["0x1901", domain, structHash])), privateKey: key, to: "hex" });
}

/** The USDG a payer key holds and whether a nonce of it was used. */
export async function x402PayerState(client: PublicClient, payer: Address, nonce?: Hex) {
  const balance = await client.readContract({ address: USDG, abi: usdg3009Abi, functionName: "balanceOf", args: [payer] });
  const used = nonce ? await client.readContract({ address: USDG, abi: usdg3009Abi, functionName: "authorizationState", args: [payer, nonce] }) : false;
  return { balance, used };
}

/** What x402PayerLimits has read of the vault's listings, kept between calls so each call reads only new blocks. */
export interface X402PayerScan {
  scannedTo: bigint;
  markets: Set<Hex>;
}

/**
 * The payees the owner listed for one-time payer payments, with the limit per payment of each, as listed now. Pass
 * the same `scan` object to later calls to read only the blocks after the last call.
 */
export async function x402PayerLimits(client: PublicClient, vault: Address, scan?: X402PayerScan): Promise<{ payee: Address; limit: bigint }[]> {
  const event = gateAbi.find((e) => e.type === "event" && e.name === "MarketSet") as Extract<(typeof gateAbi)[number], { type: "event"; name: "MarketSet" }>;
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const found = new Set(scan?.markets ?? []);
  // In chunks the RPC accepts.
  let step = 500_000n;
  // A later call reads the last 1000 blocks again, in case a node answered behind the head the first time.
  const from = scan ? scan.scannedTo + 1n - 1000n : x402PayerDeployBlock;
  for (let start = from < x402PayerDeployBlock ? x402PayerDeployBlock : from; start <= head; ) {
    const end = start + step - 1n > head ? head : start + step - 1n;
    try {
      const logs = await client.getLogs({ address: mortise.gate, event, args: { vault, adapter: mortise.x402Payer }, fromBlock: start, toBlock: end });
      for (const l of logs) found.add(l.args.market as Hex);
      start = end + 1n;
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
    }
  }
  // Kept only once the whole range was read.
  if (scan) {
    scan.markets = found;
    scan.scannedTo = head;
  }
  const seen = [...found];
  const listed = await Promise.all(
    seen.map((m) => client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [vault, mortise.x402Payer, m] })),
  );
  return seen.filter((_, i) => listed[i]).map((m) => ({ payee: getAddress(`0x${m.slice(-40)}`), limit: BigInt(m) >> 160n }));
}

/** The smallest limit per payment the owner listed for the payee that covers the price. */
export async function x402PayerLimitFor(client: PublicClient, vault: Address, terms: { to: Address; value: bigint }, scan?: X402PayerScan): Promise<bigint> {
  const limits = (await x402PayerLimits(client, vault, scan)).filter((l) => l.payee === getAddress(terms.to) && l.limit >= terms.value);
  if (limits.length === 0) {
    throw new Error(`the payee ${terms.to} is not listed for ${terms.value}: the owner lists it with gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(payee, limit), true)`);
  }
  return limits.reduce((a, b) => (b.limit < a.limit ? b : a)).limit;
}

/** The last payment a payer key signed. Until it is collected or its validBefore passes, a server may still collect it. */
export interface X402PayerLast {
  nonce: Hex;
  validBefore: bigint;
}

/**
 * Whether a key's last payment can no longer be collected: the server collected it, or its validBefore passed. An
 * authorization stays valid whatever the key holds, so a key whose last payment is open must not be funded again or
 * refunded: the open authorization could collect the new funding, or fail the server's collection.
 */
export async function x402PayerClosed(client: PublicClient, payer: Address, last: X402PayerLast): Promise<boolean> {
  const [{ used }, now] = await Promise.all([x402PayerState(client, payer, last.nonce), client.getBlock().then((b) => b.timestamp)]);
  return used || now >= last.validBefore;
}

/**
 * Checks a payment can go through X402PayerAdapter and signs it with `payerKey`: the owner listed the payee with a
 * limit at or above the price (by default the smallest such limit; `limit` names one, checked as listed), the key
 * holds no USDG, and its `last` payment is closed. `last` is null only for a key that never signed a payment. Sends
 * nothing. Record the returned payment's nonce and validBefore as the key's `last` before the vault funds the key.
 */
export async function prepareX402Payer(
  client: PublicClient,
  vault: Address,
  terms: ReturnType<typeof x402Terms>,
  payerKey: Hex,
  last: X402PayerLast | null,
  limit?: bigint,
): Promise<X402PayerPayment> {
  if (limit === undefined) {
    limit = await x402PayerLimitFor(client, vault, terms);
  } else if (
    limit < terms.value ||
    !(await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isMarket", args: [vault, mortise.x402Payer, markets.x402PayerLimit(terms.to, limit)] }))
  ) {
    throw new Error(`the payee ${terms.to} is not listed for ${terms.value} with the limit ${limit}`);
  }
  const payer = privateKeyToAccount(payerKey).address;
  if (last && !(await x402PayerClosed(client, payer, last))) {
    throw new Error(`the last payment of the payer key ${payer} can still be collected until ${last.validBefore}: reuse the key after then, or use another key`);
  }
  if ((await x402PayerState(client, payer)).balance !== 0n) throw new Error(`the payer key ${payer} still holds USDG: refund it first, or use another key`);
  const signature = await signUsdgAuthorization(client, payerKey, { from: payer, ...terms });
  return { payer, limit, signature, ...terms };
}

/** A failure once the payment was signed: `last` is the key's record from then on, funded or not. */
export class X402PayerError extends Error {
  readonly payment: X402PayerPayment;
  readonly last: X402PayerLast;
  constructor(message: string, payment: X402PayerPayment, cause: unknown) {
    super(message, { cause });
    this.name = "X402PayerError";
    this.payment = payment;
    this.last = { nonce: payment.nonce, validBefore: payment.validBefore };
  }
}

export interface X402PayerResult {
  status: number;
  body: string;
  /** Whether the server collected the payment; if not, x402Refund sends it back to the vault after its validBefore. */
  collected: boolean;
  settlement?: Record<string, unknown>;
  funding: ActionReceipt;
  payment: X402PayerPayment;
  /** What a later payment or refund from this key needs. */
  last: X402PayerLast;
}

/**
 * Pays an x402 resource from the vault through a one-time payer key, as the agent, for servers that accept only a
 * plain key as the payer: reads the 402 answer, signs the server's authorization with the key, has the vault fund
 * exactly that value at the key, and asks again with the payment. The owner must have listed the payee with
 * gate.setMarket(mortise.x402Payer, markets.x402PayerLimit(payee, limit), true) and given the agent access to
 * mortise.x402Payer. Refuses a price above `maxValue` (USDG raw units).
 *
 * Store `payerKey` (from generatePrivateKey) before calling: a payment the server does not collect stays with the key,
 * and a lost key loses it. `last` is the key's last payment, null for a key that never signed one; the key is reused
 * once that payment is closed and the key holds nothing, as sellers that tie credits and rented machines to the key
 * (Texel) need. `onSigned` receives the new record before the vault funds the key: store it there, replacing the old
 * one, so a refund or the next payment never relies on a record older than an open payment. Run one payment per key
 * at a time.
 */
export async function payX402WithKey(
  client: PublicClient,
  wallet: Wallet,
  vault: Address,
  url: string,
  o: {
    init?: RequestInit;
    maxValue: bigint;
    payerKey: Hex;
    last: X402PayerLast | null;
    onSigned: (last: X402PayerLast) => void | Promise<void>;
    /** The same object across calls, so each payment reads only the owner's listings since the last one. */
    scan?: X402PayerScan;
    send?: SendOptions;
  },
): Promise<X402PayerResult> {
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
  const payment = await prepareX402Payer(client, vault, terms, o.payerKey, o.last, await x402PayerLimitFor(client, vault, terms, o.scan));
  const last = { nonce: payment.nonce, validBefore: payment.validBefore };
  await o.onSigned(last);
  const payer = payment.payer;
  let funding: ActionReceipt;
  try {
    funding = await actionReceipt(client, await sendActions(client, wallet, vault, [actions.x402Payer(payment)], o.send));
  } catch (err) {
    throw new X402PayerError(`funding the payment failed or was not confirmed: ${(err as Error).message}`, payment, err);
  }
  try {
    const init = { ...o.init, headers: { ...Object.fromEntries(new Headers(o.init?.headers).entries()), ...x402HeaderFor(required, r, x402PayerPayload(payment)) } };
    const paid = await x402SendPaid(url, init, async () => (await x402PayerState(client, payer, payment.nonce)).used, payment.validBefore);
    return { status: paid.response.status, body: paid.body, collected: paid.collected, settlement: x402Settlement(paid.response.headers), funding, payment, last };
  } catch (err) {
    throw new X402PayerError(`the payment was funded but sending it failed: ${(err as Error).message}`, payment, err);
  }
}

/**
 * Sends everything a payer key holds back to the vault, with a TransferWithAuthorization the key signs and `wallet`
 * submits (and pays the gas for), once the key's `last` payment is closed (null for a key that never signed one).
 * The refund is itself an authorization of the key: `onSigned` receives it as the key's new `last` before it is sent;
 * store it there. Returns undefined when the key holds nothing.
 */
export async function x402Refund(
  client: PublicClient,
  wallet: Wallet,
  vault: Address,
  payerKey: Hex,
  last: X402PayerLast | null,
  onSigned: (last: X402PayerLast) => void | Promise<void>,
) {
  const call = await x402RefundCall(client, vault, payerKey, last);
  if (!call) return undefined;
  await onSigned(call.last);
  await client.call({ account: wallet.account, to: call.to, data: call.data });
  const hash = await wallet.sendTransaction({ to: call.to, data: call.data });
  const receipt = await client.waitForTransactionReceipt({ hash, timeout: 180_000 });
  if (receipt.status !== "success") throw new Error(`the refund ${hash} reverted`);
  return { transactionHash: hash, payer: call.payer, value: call.value, last: call.last };
}

/**
 * The USDG call that sends everything a payer key holds back to the vault: a TransferWithAuthorization the key signs,
 * valid for ten minutes, which any account may send, with that authorization as the key's new `last`. Undefined when
 * the key holds nothing. Refused while the key's `last` payment can still be collected: that authorization would stay
 * valid after the refund.
 */
export async function x402RefundCall(client: PublicClient, vault: Address, payerKey: Hex, last: X402PayerLast | null) {
  const payer = privateKeyToAccount(payerKey).address;
  const { balance } = await x402PayerState(client, payer);
  if (balance === 0n) return undefined;
  if (last && !(await x402PayerClosed(client, payer, last))) {
    throw new Error(`the last payment of the payer key ${payer} can still be collected until ${last.validBefore}: refund it after then`);
  }
  const now = (await client.getBlock()).timestamp;
  const auth = { from: payer, to: vault, value: balance, validAfter: now - 600n, validBefore: now + 600n, nonce: bytesToHex(crypto.getRandomValues(new Uint8Array(32))) };
  const signature = await signUsdgAuthorization(client, payerKey, auth);
  const data = encodeFunctionData({
    abi: usdg3009Abi,
    functionName: "transferWithAuthorization",
    args: [auth.from, auth.to, auth.value, auth.validAfter, auth.validBefore, auth.nonce, signature],
  });
  return { to: USDG, data, payer, value: balance, last: { nonce: auth.nonce, validBefore: auth.validBefore } };
}
