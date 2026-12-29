// Inputs of the request tools, and the signed links they return. The owner opens a link in the Mortise app, which
// shows what would be signed and asks the owner's wallet; nothing here signs for the vault.
import { z } from "zod";
import type { Account, Address } from "viem";
import {
  REQUEST_ADAPTERS,
  REQUEST_LEASE_LEADS,
  REQUEST_LEASE_STEPS,
  REQUEST_MAX_AGE,
  REQUEST_VAULT_MARKETS,
  checkRequest,
  mortise,
  requestLink,
  signRequest,
  type ChangeRequest,
  type MortiseRequest,
  type RequestAdapterKey,
  type RequestMarket,
  type RequestPlug,
  type VaultRequest,
} from "@mortiseagentvault/sdk";

// The names the other tools use: 1inch is "oneInch" there.
const nameOf = (k: RequestAdapterKey) => (k === "oneInchV2" ? "oneInch" : k);
const keys = Object.keys(REQUEST_ADAPTERS) as RequestAdapterKey[];
const byName = new Map(keys.map((k) => [nameOf(k), k]));
const vaultNames = keys.filter((k) => REQUEST_VAULT_MARKETS.includes(REQUEST_ADAPTERS[k])).map(nameOf);
const allNames = keys.map(nameOf);

export const adapterAddress = (name: string): Address => {
  const key = byName.get(name);
  if (!key) throw new Error(`"${name}" is not an adapter name; use one of ${allNames.join(", ")}`);
  return mortise[key];
};

const text = (max: number) => z.string().max(max);
const marketSchema = z
  .object({
    a: text(66).optional(),
    b: text(42).optional(),
    chain: text(20).optional(),
    recipient: text(42).optional(),
    outToken: text(42).optional(),
    minRate: text(67).optional(),
    outDecimals: text(20).optional(),
    fee: text(67).optional(),
    ltv: text(67).optional(),
    id: text(20).optional(),
    limit: text(67).optional(),
  })
  .strict()
  .describe(
    "The adapter's market, as the app's plug-in form takes it. Tokens are \"ETH\" or a token address. By adapter: pools and pairs of v2/v3 and Aero, Pons curves, ERC-4626, Beefy, Pendle and x402 sellers take a (an address); Uniswap v4, Pancake Infinity, Morpho Blue and Lista take a (a 32-byte id); aaveV3 and familyTransfer take a (a token); flap takes a and b (tokens); oneInch takes a (sold token) and b (bought token); transfer takes a (token) and recipient; x402Payer takes a (the seller's payTo) and limit (USDG per payment); morphoBorrow takes a (market id) and ltv (percent); priors takes id (an agent id to borrow on) or nothing to lend; across takes a, chain, recipient, outToken, minRate and optionally outDecimals; layerZeroOft takes chain (endpoint id), recipient, minRate and fee (ETH); ccip takes a, chain (selector), recipient and fee; weth, lighter and credit take none.",
  );
export const capSchema = z
  .object({
    token: text(42).describe('"ETH" or the token\'s address'),
    amount: text(67).describe("At most this much per period, in whole units such as 0.5 (not the smallest unit)"),
    days: z.number().int().min(1).max(9999).describe("The period in whole days"),
  })
  .strict();
export const floorSchema = z
  .object({
    sell: text(42).describe('"ETH" or the sold token\'s address'),
    buy: text(42).describe('"ETH" or the bought token\'s address'),
    price: text(67).describe("At least this much of the bought token for 1 of the sold token, such as 3000"),
  })
  .strict();

const STEP_NAMES = { "1h": 3_600, "6h": 21_600, "12h": 43_200, "1d": 86_400, "3d": 259_200, "7d": 604_800 } as const;
const LEAD_NAMES = { "1d": 86_400, "3d": 259_200, "7d": 604_800, "14d": 1_209_600, "30d": 2_592_000 } as const;
// Kept in step with the SDK's lists.
if (JSON.stringify(Object.values(STEP_NAMES)) !== JSON.stringify(REQUEST_LEASE_STEPS) || JSON.stringify(Object.values(LEAD_NAMES)) !== JSON.stringify(REQUEST_LEASE_LEADS)) {
  throw new Error("lease step names out of step with the SDK");
}

export const vaultRequestInput = {
  adapter: z.enum(vaultNames as [string, ...string[]]).describe("The adapter the agent may use from the start; more are added later with mortise_request_change"),
  market: marketSchema.optional(),
  cap: capSchema.describe("The agent's spending cap for one token, per period"),
  leaseStep: z.enum(Object.keys(STEP_NAMES) as [string, ...string[]]).describe("How much time one renewal of the agent's lease adds"),
  leaseAhead: z.enum(Object.keys(LEAD_NAMES) as [string, ...string[]]).describe("The furthest ahead the owner can renew the lease; not below leaseStep"),
  bellwether: z.union([z.literal(0), z.literal(1), z.literal(2)]).default(0).describe("0 stays out of Bellwether; 1 or 2 lets any wallet pause the vault once the quantum signal reaches that level"),
  signer: z.boolean().default(false).describe("Install the message signer, for apps that sign the vault in with ERC-1271"),
  note: text(280).default("").describe("One line for the owner: what the vault is for. Printable ASCII, at most 280 characters"),
  owner: z
    .string()
    .regex(/^0x[0-9a-fA-F]{40}$/)
    .optional()
    .describe("The owner's wallet address, if known: then only a vault whose root is this wallet is taken as this agent's. Ask the owner for it"),
};

export const plugSchema = z
  .object({
    adapter: z.enum(allNames as [string, ...string[]]),
    market: marketSchema.optional(),
    caps: z.array(capSchema).max(4).default([]),
    floors: z.array(floorSchema).max(2).default([]).describe("Price floors: one direction for a swap, both directions for a liquidity band"),
  })
  .strict();

type PlugInput = { adapter: string; market?: Record<string, string | undefined>; caps: { token: string; amount: string; days: number }[]; floors: { sell: string; buy: string; price: string }[] };

/** A tool's plug as a request's plug, before the checks. */
export const requestPlugOf = (p: PlugInput): RequestPlug => {
  const m = market(p.market);
  return { adapter: adapterAddress(p.adapter), ...(m ? { market: m } : {}), caps: p.caps, floors: p.floors };
};

/** Plugs checked by the same rules as a change request: formats, markets by adapter, no cap or floor twice. */
export function checkPlugs(vault: Address, actor: Address, plugs: PlugInput[]): RequestPlug[] {
  return (checkRequest({ v: 1, kind: "change", chainId: 4663, vault, actor, issuedAt: 0, plugs: plugs.map(requestPlugOf), note: "" }) as ChangeRequest).plugs;
}

export const changeRequestInput = {
  plugs: z
    .array(plugSchema)
    .min(1)
    .max(4)
    .describe("Each adapter at most once: its access for this agent, a market, caps and price floors"),
  note: text(280).default("").describe("One line for the owner: why the agent needs this. Printable ASCII, at most 280 characters"),
};

type Signer = Pick<Account, "address"> & { signMessage(a: { message: string }): Promise<`0x${string}`> };

const now = () => Math.floor(Date.now() / 1000);
const expiry = (r: MortiseRequest) => new Date((r.issuedAt + REQUEST_MAX_AGE) * 1000).toISOString();
const market = (m: Record<string, string | undefined> | undefined): RequestMarket | undefined =>
  m === undefined ? undefined : (Object.fromEntries(Object.entries(m).filter(([, v]) => v !== undefined)) as RequestMarket);

/** A signed vault request for this agent key, and its link. */
export async function vaultRequest(agent: Signer, input: { adapter: string; market?: Record<string, string | undefined>; cap: { token: string; amount: string; days: number }; leaseStep: string; leaseAhead: string; bellwether: 0 | 1 | 2; signer: boolean; note: string; owner?: string }, secret: `0x${string}`) {
  const m = market(input.market);
  const request: VaultRequest = checkRequest({
    v: 1,
    kind: "vault",
    chainId: 4663,
    agent: agent.address,
    owner: (input.owner ?? null) as Address | null,
    issuedAt: now(),
    lease: { step: STEP_NAMES[input.leaseStep as keyof typeof STEP_NAMES], ahead: LEAD_NAMES[input.leaseAhead as keyof typeof LEAD_NAMES], secret },
    plug: { adapter: adapterAddress(input.adapter), ...(m ? { market: m } : {}), cap: input.cap },
    bellwether: input.bellwether,
    signer: input.signer,
    note: input.note,
  }) as VaultRequest;
  const signed = await signRequest(agent, request);
  return { request: signed.request as VaultRequest, link: requestLink(signed), expiresAt: expiry(signed.request) };
}

/** A signed change request for this agent in its vault, and its link. */
export async function changeRequest(agent: Signer, vault: Address, actor: Address, input: { plugs: { adapter: string; market?: Record<string, string | undefined>; caps: { token: string; amount: string; days: number }[]; floors: { sell: string; buy: string; price: string }[] }[]; note: string }) {
  const request: ChangeRequest = checkRequest({
    v: 1,
    kind: "change",
    chainId: 4663,
    vault,
    actor,
    issuedAt: now(),
    plugs: input.plugs.map(requestPlugOf),
    note: input.note,
  }) as ChangeRequest;
  const signed = await signRequest(agent, request);
  return { request: signed.request as ChangeRequest, link: requestLink(signed), expiresAt: expiry(signed.request) };
}
