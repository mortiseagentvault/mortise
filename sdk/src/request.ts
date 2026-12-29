// Requests an agent signs for its owner: a vault to create, or changes to an existing vault. The agent never holds
// the vault's root on this path. It builds a request, signs it with its own key, and hands the owner a link to the
// Mortise app, which shows exactly what would be signed, checks the request on chain, and asks the owner's wallet.
import { bytesToHex, encodeAbiParameters, getAddress, hexToBigInt, isAddress, keccak256, recoverMessageAddress, type Address, type Hex, type PublicClient } from "viem";
import { factoryAbi } from "./abis.ts";
import { ETH, mortise } from "./addresses.ts";
import { leaseStatus, leasesOfOperator } from "./lease.ts";
import { vaultStatus } from "./vault.ts";

export const REQUEST_VERSION = 1;
/** A request older than this is refused: the agent makes a new one. */
export const REQUEST_MAX_AGE = 7 * 86_400;
/** How far ahead of the reader's clock a request's time may be. */
const CLOCK_SKEW = 300;
/** The app that opens requests. */
export const REQUEST_APP = "https://app.mortiseagentvault.xyz";

/** Lease renewal steps and lead times the app offers, in seconds. */
export const REQUEST_LEASE_STEPS = [3_600, 21_600, 43_200, 86_400, 259_200, 604_800] as const;
export const REQUEST_LEASE_LEADS = [86_400, 259_200, 604_800, 1_209_600, 2_592_000] as const;
/** The range a vault request's lease number is drawn from: far above the small numbers leases take one by one. */
export const REQUEST_LEASE_NUMBER_MIN = 2 ** 32;
export const REQUEST_LEASE_NUMBER_MAX = 2 ** 48 - 1;

/** A new random secret for a vault request: only its link holds it. */
export function requestSecret(): Hex {
  return bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
}

/**
 * The lease number a vault request gives the lease of `vault`: from the request's secret and the vault's address, in
 * [REQUEST_LEASE_NUMBER_MIN, REQUEST_LEASE_NUMBER_MAX]. A lease seen on chain shows its number, but a copy for another
 * vault needs the secret to get that vault's number, so the agent can tell the owner's lease from copies.
 */
export function requestLeaseNumber(secret: Hex, vault: Address): bigint {
  const h = hexToBigInt(keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "address" }], [secret, getAddress(vault)])));
  const span = BigInt(REQUEST_LEASE_NUMBER_MAX - REQUEST_LEASE_NUMBER_MIN + 1);
  return BigInt(REQUEST_LEASE_NUMBER_MIN) + (h % span);
}

/** How the market of an adapter is named, as the app's plug-in form takes it. */
export type RequestMarketKind =
  | "none"
  | "fixed"
  | "pool"
  | "address"
  | "id32"
  | "asset"
  | "pair"
  | "direction"
  | "transfer"
  | "token"
  | "route"
  | "lzRoute"
  | "ccipRoute"
  | "borrowLtv"
  | "payerLimit"
  | "priors";

/** The adapters a request may name, by their key in `mortise`, with the kind of market each takes. */
export const REQUEST_ADAPTERS = {
  uniswapV3: "pool",
  uniswapV4: "id32",
  uniswapV2: "pool",
  pancakeV3: "pool",
  pancakeInfinity: "id32",
  aeroSlipstream: "pool",
  oneInchV2: "direction",
  pons: "address",
  flap: "pair",
  weth: "none",
  morphoBlue: "id32",
  aaveV3: "asset",
  listaLending: "id32",
  priors: "priors",
  erc4626: "address",
  beefy: "address",
  pendle: "address",
  uniswapV3Liquidity: "pool",
  uniswapV4Liquidity: "id32",
  aeroLiquidity: "pool",
  morphoBorrow: "borrowLtv",
  transfer: "transfer",
  across: "route",
  layerZeroOft: "lzRoute",
  ccip: "ccipRoute",
  x402: "address",
  x402Payer: "payerLimit",
  lighter: "fixed",
  familyTransfer: "token",
  credit: "fixed",
} as const satisfies Partial<Record<keyof typeof mortise, RequestMarketKind>>;

export type RequestAdapterKey = keyof typeof REQUEST_ADAPTERS;

/** The market kinds the app's create form takes for a new vault's first adapter. */
export const REQUEST_VAULT_MARKETS: readonly RequestMarketKind[] = ["none", "fixed", "pool", "address", "id32", "pair", "asset", "payerLimit"];

/** A market as the app's plug-in form takes it. Tokens are "ETH" or an address. */
export interface RequestMarket {
  a?: string;
  b?: string;
  chain?: string;
  recipient?: string;
  outToken?: string;
  minRate?: string;
  outDecimals?: string;
  fee?: string;
  ltv?: string;
  id?: string;
  limit?: string;
}
const MARKET_FIELDS = ["a", "b", "chain", "recipient", "outToken", "minRate", "outDecimals", "fee", "ltv", "id", "limit"] as const;

/** At most `amount` of `token` ("ETH" or an address) in each period of `days` whole days. */
export interface RequestCap {
  token: string;
  amount: string;
  days: number;
}
/** At least `price` of `buy` for 1 of `sell`. */
export interface RequestFloor {
  sell: string;
  buy: string;
  price: string;
}
/** One adapter plugged in for the actor: its access, a market, caps and price floors. */
export interface RequestPlug {
  adapter: Address;
  market?: RequestMarket;
  caps: RequestCap[];
  floors: RequestFloor[];
}

/** A new Lock v2 vault, with the agent on a lease and one adapter. The owner makes the phrase and picks guardians. */
export interface VaultRequest {
  v: 1;
  kind: "vault";
  chainId: number;
  /** The agent's key: the lease's operator. */
  agent: Address;
  issuedAt: number;
  /**
   * The lease's renewal step and lead, in seconds, and a random secret only this request holds: the lease's number is
   * requestLeaseNumber(secret, vault), so the agent finds the lease the owner made from this request and no copy.
   */
  lease: { step: number; ahead: number; secret: Hex };
  /** The owner's wallet, when the agent knows it: the agent then takes only a vault whose root holds this wallet. */
  owner: Address | null;
  /** The adapter the agent may use, with its market and one cap, as the app's create form takes them. */
  plug: { adapter: Address; market?: RequestMarket; cap: RequestCap };
  /** The Bellwether signal from which any wallet may pause the vault; 0 to stay out. */
  bellwether: 0 | 1 | 2;
  /** Install the Lock v2 message signer. */
  signer: boolean;
  note: string;
}

/** Adapters, markets, caps and floors for an actor the vault already names. */
export interface ChangeRequest {
  v: 1;
  kind: "change";
  chainId: number;
  vault: Address;
  /** The vault's agent the changes are for: a lease, or an agent key named directly. */
  actor: Address;
  issuedAt: number;
  plugs: RequestPlug[];
  note: string;
}

export type MortiseRequest = VaultRequest | ChangeRequest;

const fail = (what: string): never => {
  throw new Error(`invalid request: ${what}`);
};

function obj(v: unknown, what: string, keys: readonly string[], optional: readonly string[] = []): Record<string, unknown> {
  if (typeof v !== "object" || v === null || Array.isArray(v)) fail(`${what} must be an object`);
  const o = v as Record<string, unknown>;
  for (const k of Object.keys(o)) if (!keys.includes(k) && !optional.includes(k)) fail(`${what} has an unknown field "${k}"`);
  for (const k of keys) if (!(k in o)) fail(`${what} is missing "${k}"`);
  return o;
}

const PRINTABLE = /^[\x20-\x7e]*$/;
function str(v: unknown, what: string, max = 100): string {
  if (typeof v !== "string" || v.length > max || !PRINTABLE.test(v)) fail(`${what} must be printable text of at most ${max} characters`);
  return v as string;
}
function addr(v: unknown, what: string): Address {
  const s = str(v, what, 42);
  // A mixed-case address must carry a correct EIP-55 checksum.
  if (!/^0x[0-9a-fA-F]{40}$/.test(s) || !isAddress(s)) fail(`${what} must be an address`);
  return getAddress(s);
}
function int(v: unknown, what: string, min: number, max: number): number {
  if (typeof v !== "number" || !Number.isSafeInteger(v) || v < min || v > max) fail(`${what} must be a whole number from ${min} to ${max}`);
  return v as number;
}
const DECIMAL = /^\d{1,30}(\.\d{1,36})?$/;
function positive(v: unknown, what: string): string {
  const s = str(v, what, 67);
  if (!DECIMAL.test(s) || !/[1-9]/.test(s)) fail(`${what} must be a decimal number above zero, such as 0.5`);
  return s;
}
function token(v: unknown, what: string): string {
  const s = str(v, what, 42);
  if (s === "ETH") return s;
  const a = addr(s, `${what} ("ETH" or a token address)`);
  // The zero address is ETH too; one spelling keeps two caps or floors for ETH from passing as different tokens.
  return a === ETH ? "ETH" : a;
}

/** The adapter's key in REQUEST_ADAPTERS, by its address. */
export function requestAdapterKey(adapter: Address): RequestAdapterKey | undefined {
  return (Object.keys(REQUEST_ADAPTERS) as RequestAdapterKey[]).find((k) => getAddress(mortise[k]) === getAddress(adapter));
}

/** The market's fields, required and checked by the adapter's kind; fields the kind does not take are refused. */
function market(kind: RequestMarketKind, v: unknown, what: string): RequestMarket | undefined {
  const need: Record<RequestMarketKind, { req: (keyof RequestMarket)[]; opt?: (keyof RequestMarket)[] }> = {
    none: { req: [] },
    fixed: { req: [] },
    pool: { req: ["a"] },
    address: { req: ["a"] },
    id32: { req: ["a"] },
    asset: { req: ["a"] },
    pair: { req: ["a", "b"] },
    direction: { req: ["a", "b"] },
    transfer: { req: ["a", "recipient"] },
    token: { req: ["a"] },
    route: { req: ["a", "chain", "recipient", "outToken", "minRate"], opt: ["outDecimals"] },
    lzRoute: { req: ["chain", "recipient", "minRate", "fee"] },
    ccipRoute: { req: ["a", "chain", "recipient", "fee"] },
    borrowLtv: { req: ["a", "ltv"] },
    payerLimit: { req: ["a", "limit"] },
    priors: { req: [], opt: ["id"] },
  };
  const rule = need[kind];
  if (v === undefined) {
    if (rule.req.length > 0) fail(`${what} is needed for this adapter: ${rule.req.join(", ")}`);
    return undefined;
  }
  const o = obj(v, what, rule.req, rule.opt ?? []);
  const out: RequestMarket = {};
  for (const k of MARKET_FIELDS) {
    if (!(k in o)) continue;
    const at = `${what}.${k}`;
    const t = (s: unknown) => token(s, at);
    const a = (s: unknown) => addr(s, at);
    const isTokenField = (["asset", "pair", "direction", "transfer", "token", "route", "ccipRoute"] as RequestMarketKind[]).includes(kind) && k === "a";
    let val: string;
    if (isTokenField) val = t(o[k]);
    else if (k === "a" && (kind === "pool" || kind === "address" || kind === "payerLimit")) val = a(o[k]);
    else if (k === "a" && (kind === "id32" || kind === "borrowLtv")) {
      val = str(o[k], at, 66);
      if (!/^0x[0-9a-fA-F]{64}$/.test(val)) fail(`${at} must be 0x followed by 64 hex characters`);
      val = val.toLowerCase();
    } else if (k === "b") val = t(o[k]);
    else if (k === "recipient") val = a(o[k]);
    else if (k === "outToken") val = a(o[k]);
    else if (k === "chain" || k === "id" || k === "outDecimals") {
      val = str(o[k], at, 20);
      if (!/^\d{1,20}$/.test(val)) fail(`${at} must be a whole number`);
    } else val = positive(o[k], at);
    out[k] = val;
  }
  return out;
}

function cap(v: unknown, what: string): RequestCap {
  const o = obj(v, what, ["token", "amount", "days"]);
  return { token: token(o.token, `${what}.token`), amount: positive(o.amount, `${what}.amount`), days: int(o.days, `${what}.days`, 1, 9999) };
}
function floor(v: unknown, what: string): RequestFloor {
  const o = obj(v, what, ["sell", "buy", "price"]);
  const f = { sell: token(o.sell, `${what}.sell`), buy: token(o.buy, `${what}.buy`), price: positive(o.price, `${what}.price`) };
  if (f.sell === f.buy) fail(`${what} sells and buys the same token`);
  return f;
}
function list<T>(v: unknown, what: string, max: number, each: (x: unknown, at: string) => T, min = 0): T[] {
  if (!Array.isArray(v) || v.length < min || v.length > max) fail(`${what} must be a list of ${min} to ${max}`);
  return (v as unknown[]).map((x, i) => each(x, `${what}[${i}]`));
}
function adapterOf(v: unknown, what: string, kinds?: readonly RequestMarketKind[]): { adapter: Address; kind: RequestMarketKind } {
  const adapter = addr(v, what);
  const key = requestAdapterKey(adapter);
  if (!key) fail(`${what} is not an adapter a request can name`);
  const kind = REQUEST_ADAPTERS[key!];
  if (kinds && !kinds.includes(kind)) fail(`${what} (${key}) is plugged in from the vault screen after the vault exists, not at creation`);
  return { adapter, kind };
}

/** Checks every field of a request and returns it in canonical form; throws on anything else. */
export function checkRequest(v: unknown): MortiseRequest {
  const base = obj(v, "the request", ["v", "kind"], ["chainId", "agent", "owner", "issuedAt", "lease", "plug", "bellwether", "signer", "note", "vault", "actor", "plugs"]);
  if (base.v !== REQUEST_VERSION) fail(`version ${String(base.v)} is not ${REQUEST_VERSION}`);
  if (base.kind === "vault") {
    const o = obj(v, "the request", ["v", "kind", "chainId", "agent", "owner", "issuedAt", "lease", "plug", "bellwether", "signer", "note"]);
    const lease = obj(o.lease, "lease", ["step", "ahead", "secret"]);
    const step = int(lease.step, "lease.step", 0, Number.MAX_SAFE_INTEGER);
    const ahead = int(lease.ahead, "lease.ahead", 0, Number.MAX_SAFE_INTEGER);
    if (!(REQUEST_LEASE_STEPS as readonly number[]).includes(step)) fail(`lease.step must be one of ${REQUEST_LEASE_STEPS.join(", ")} seconds`);
    if (!(REQUEST_LEASE_LEADS as readonly number[]).includes(ahead) || ahead < step) fail(`lease.ahead must be one of ${REQUEST_LEASE_LEADS.join(", ")} seconds, and not below lease.step`);
    const secret = str(lease.secret, "lease.secret", 66);
    if (!/^0x[0-9a-fA-F]{64}$/.test(secret)) fail("lease.secret must be 0x followed by 64 hex characters");
    const p = obj(o.plug, "plug", ["adapter", "cap"], ["market"]);
    const { adapter, kind } = adapterOf(p.adapter, "plug.adapter", REQUEST_VAULT_MARKETS);
    const m = market(kind, p.market, "plug.market");
    const plug: VaultRequest["plug"] = { adapter, ...(m ? { market: m } : {}), cap: cap(p.cap, "plug.cap") };
    if (o.bellwether !== 0 && o.bellwether !== 1 && o.bellwether !== 2) fail("bellwether must be 0, 1 or 2");
    if (o.owner !== null && addr(o.owner, "owner") === addr(o.agent, "agent")) fail("owner is the agent's own key; the owner's wallet holds the root, never the agent");
    if (typeof o.signer !== "boolean") fail("signer must be true or false");
    return {
      v: 1,
      kind: "vault",
      chainId: chain(o.chainId),
      agent: addr(o.agent, "agent"),
      owner: o.owner === null ? null : addr(o.owner, "owner"),
      issuedAt: int(o.issuedAt, "issuedAt", 0, Number.MAX_SAFE_INTEGER),
      lease: { step, ahead, secret: secret.toLowerCase() as Hex },
      plug,
      bellwether: o.bellwether as 0 | 1 | 2,
      signer: o.signer as boolean,
      note: str(o.note, "note", 280),
    };
  }
  if (base.kind === "change") {
    const o = obj(v, "the request", ["v", "kind", "chainId", "vault", "actor", "issuedAt", "plugs", "note"]);
    const plugs = list(o.plugs, "plugs", 4, (x, at) => {
      const p = obj(x, at, ["adapter", "caps", "floors"], ["market"]);
      const { adapter, kind } = adapterOf(p.adapter, `${at}.adapter`);
      const m = market(kind, p.market, `${at}.market`);
      return { adapter, ...(m ? { market: m } : {}), caps: list(p.caps, `${at}.caps`, 4, cap), floors: list(p.floors, `${at}.floors`, 2, floor) };
    }, 1);
    const adapters = plugs.map((p) => p.adapter);
    if (new Set(adapters).size !== adapters.length) fail("plugs name the same adapter twice; put its markets, caps and floors in one");
    // A cap belongs to the agent and the token, a floor to the pair: a second one would replace the first unseen.
    const capTokens = plugs.flatMap((p) => p.caps.map((c) => c.token.toLowerCase()));
    if (new Set(capTokens).size !== capTokens.length) fail("two caps name the same token; give each token one cap");
    const pairs = plugs.flatMap((p) => p.floors.map((f) => `${f.sell}>${f.buy}`.toLowerCase()));
    if (new Set(pairs).size !== pairs.length) fail("two floors name the same pair in the same direction; give each one floor");
    return {
      v: 1,
      kind: "change",
      chainId: chain(o.chainId),
      vault: addr(o.vault, "vault"),
      actor: addr(o.actor, "actor"),
      issuedAt: int(o.issuedAt, "issuedAt", 0, Number.MAX_SAFE_INTEGER),
      plugs,
      note: str(o.note, "note", 280),
    };
  }
  return fail(`kind must be "vault" or "change"`);
}

function chain(v: unknown): number {
  if (v !== 4663) fail("chainId must be 4663, Robinhood Chain");
  return 4663;
}

/** JSON with keys in sorted order at every level, so a request has one text to sign. */
function canonical(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(canonical).join(",")}]`;
  if (v !== null && typeof v === "object") {
    const o = v as Record<string, unknown>;
    return `{${Object.keys(o)
      .filter((k) => o[k] !== undefined)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${canonical(o[k])}`)
      .join(",")}}`;
  }
  return JSON.stringify(v);
}

/** The text the agent's key signs (EIP-191) for a request. */
export function requestMessage(r: MortiseRequest): string {
  return `Mortise request v${REQUEST_VERSION}\n${canonical(checkRequest(r))}`;
}

/** Signs a request with the agent's key. */
export async function signRequest(account: { signMessage(a: { message: string }): Promise<Hex> }, r: MortiseRequest): Promise<{ request: MortiseRequest; signature: Hex }> {
  const request = checkRequest(r);
  return { request, signature: await account.signMessage({ message: requestMessage(request) }) };
}

const b64url = (s: string) => {
  const bytes = new TextEncoder().encode(s);
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};
const fromB64url = (s: string) => {
  if (!/^[A-Za-z0-9_-]*$/.test(s)) fail("the link's data is not base64url");
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4));
  return new TextDecoder("utf-8", { fatal: true }).decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
};

/** The app link that opens a signed request: the create screen for a vault, the request screen for changes. */
export function requestLink(signed: { request: MortiseRequest; signature: Hex }, app = REQUEST_APP): string {
  const data = b64url(canonical({ request: checkRequest(signed.request), signature: signed.signature }));
  const path = signed.request.kind === "vault" ? "/create/" : `/request/?v=${signed.request.vault}`;
  return `${app.replace(/\/+$/, "")}${path}#r=${data}`;
}

/** The longest link fragment read: far above any request the checks allow. */
const MAX_FRAGMENT = 16_384;

/**
 * Reads a request from a link fragment ("#r=…" or "r=…"): checks every field, its age against `now` (seconds), and
 * returns it with the address that signed it. Whether that signer may make the request is the reader's check: for a
 * vault, the request's agent; for changes, the actor or its lease's operator.
 */
export async function readRequest(fragment: string, now: number): Promise<{ request: MortiseRequest; signer: Address }> {
  const f = fragment.replace(/^#/, "");
  if (f.length > MAX_FRAGMENT) fail("the link is too long");
  const m = /^r=([A-Za-z0-9_-]+)$/.exec(f);
  if (!m) fail("the link carries no request");
  let parsed: unknown;
  try {
    parsed = JSON.parse(fromB64url(m![1]!));
  } catch (e) {
    if (e instanceof Error && e.message.startsWith("invalid request")) throw e;
    fail("the link's data is not a request");
  }
  const o = obj(parsed, "the link", ["request", "signature"]);
  const request = checkRequest(o.request);
  const signature = str(o.signature, "signature", 132);
  if (!/^0x[0-9a-fA-F]{130}$/.test(signature)) fail("signature must be 65 bytes of hex");
  if (request.issuedAt > now + CLOCK_SKEW) fail("it was made in the future; check the clock of the agent's machine");
  if (now - request.issuedAt > REQUEST_MAX_AGE) fail(`it is older than ${REQUEST_MAX_AGE / 86_400} days; ask the agent for a new one`);
  const signer = await recoverMessageAddress({ message: requestMessage(request), signature: signature as Hex });
  return { request, signer };
}

/** A request the agent made and is still waiting on: its secret, when it was signed, and the owner's wallet if named. */
export interface PendingVaultRequest {
  secret: Hex;
  issuedAt: number;
  owner: Address | null;
}

/** How long after its request a vault may be found: the link's life, and a day for its transaction to land. */
export const REQUEST_FIND_WINDOW = REQUEST_MAX_AGE + 86_400;
const FIND_EARLY = 3_600;

/**
 * Vaults made for `agent` from its requests: a lease made for the agent's key whose number is
 * requestLeaseNumber(secret, vault), created inside the request's window, named by the vault's Gate and not ended,
 * in a vault that exists. When a request names the owner's wallet, the vault's root must be that wallet alone, as the
 * app makes it: a root that adds another key is not the owner's.
 */
export async function findRequestVaults(client: PublicClient, agent: Address, pending: PendingVaultRequest[]) {
  const found: { vault: Address; lease: Address; rootWallets: Address[]; threshold: number; createdAt: number; transactionHash: Hex }[] = [];
  if (pending.length === 0) return found;
  for (const l of await leasesOfOperator(client, agent)) {
    const p = pending.find((x) => requestLeaseNumber(x.secret, l.vault) === l.number);
    if (!p) continue;
    const at = Number((await client.getBlock({ blockNumber: l.blockNumber })).timestamp);
    if (at < p.issuedAt - FIND_EARLY || at > p.issuedAt + REQUEST_FIND_WINDOW) continue;
    // A vault one of Mortise's factories made: any other contract can install the lock and the Gate on itself and
    // write whatever root it likes.
    const made = await Promise.all(
      [mortise.factory, mortise.quantumFactory, mortise.lockV2Factory].map((factory) => client.readContract({ address: factory, abi: factoryAbi, functionName: "isVault", args: [l.vault] })),
    );
    if (!made.some(Boolean)) continue;
    const st = await leaseStatus(client, l.lease);
    if (st.ended || !st.named) continue;
    const vs = await vaultStatus(client, l.vault);
    if (!vs.exists) continue;
    const members = vs.root.members;
    const rootWallets = members.flatMap((m) => (m.type === "ecdsa" ? [getAddress(m.signer)] : []));
    if (p.owner && !(members.length === 1 && rootWallets.length === 1 && rootWallets[0] === getAddress(p.owner))) continue;
    found.push({ vault: getAddress(l.vault), lease: getAddress(l.lease), rootWallets, threshold: vs.root.threshold, createdAt: at, transactionHash: l.transactionHash });
  }
  return found;
}
