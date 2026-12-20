import { encodeFunctionData, getAddress, isAddressEqual, parseAbi, zeroAddress, type Address, type Hex, type PublicClient } from "viem";
import { accountAbi, gateAbi, subVaultsAbi } from "./abis.ts";
import { actions, markets, type Action } from "./actions.ts";
import { mortise } from "./addresses.ts";
import { callArgs, callSpec, type CallSpec, type CallStep } from "./callAdapter.ts";
import { gate, subVaults } from "./calls.ts";
import { revertData } from "./errors.ts";
import { MODULE_TYPE, type Call } from "./userop.ts";

/**
 * Creator fees of Pons v3 launches. The factory keeps one creator fee recipient per launch; each fee sweep credits the
 * recipient in the fee escrow, which pays a whole credit per asset with claim() (ETH) or claimToken(token). A vault
 * that is the recipient lets a keeper claim through a call adapter whose list is ponsClaimSpecs: the claims and nothing
 * else, so moving the recipient and the buyback switch stay on the vault's root path.
 */
export const ponsV3 = {
  factory: "0x134216dE473810945cD63d6c874e7a5c42E64ced",
  feeEscrow: "0xBb7CfC31ce0f041D8C63C6A21d8C1076e29EE95C",
} as const satisfies Record<string, Address>;

// getLaunchedToken returns 15 static words; wider types decode the same as the factory's own.
export const ponsV3FactoryAbi = parseAbi([
  "struct Launch { address token; address curve; address deployer; address creatorFeeRecipient; address pairToken; uint256 graduationThreshold; uint256 poolFee; int256 tickSpacing; uint256 creatorTaxBps; bool buybackEnabled; uint256 phase; uint256 sweptQuote; uint256 sweptTokens; uint256 sweptAt; bool exists; }",
  "function getLaunchedToken(address token) view returns (Launch)",
  "function hookOf(address token) view returns (address)",
  "function transferCreatorFeeRecipient(address token, address newRecipient)",
  "function setBuybackEnabled(address token, bool enabled)",
]);

export const ponsFeeEscrowAbi = parseAbi([
  "function claim() returns (uint256)",
  "function claimToken(address token) returns (uint256)",
  "function balanceOf(address recipient) view returns (uint256)",
  "function balanceOfToken(address recipient, address token) view returns (uint256)",
]);

export interface PonsLaunch {
  token: Address;
  /** The quote token; address zero for a launch quoted in ETH. */
  pairToken: Address;
  recipient: Address;
  hook: Address;
  buybackEnabled: boolean;
  poolFee: bigint;
  tickSpacing: bigint;
}

/** A launch as the Pons v3 factory lists it. Throws when the factory does not list `token`, and passes on any other error, such as the node not answering. */
export async function ponsLaunch(client: PublicClient, token: Address, blockNumber?: bigint): Promise<PonsLaunch> {
  const f = { address: ponsV3.factory, abi: ponsV3FactoryAbi } as const;
  const l = await client.readContract({ ...f, functionName: "getLaunchedToken", args: [token], blockNumber }).catch((e: unknown) => {
    const text = String((e as { shortMessage?: string }).shortMessage ?? (e as Error)?.message ?? e);
    if (revertData(e) !== undefined || /revert|returned no data/i.test(text)) return undefined;
    throw e;
  });
  if (!l?.exists) throw new Error(`${token} is not a Pons v3 launch`);
  const hook = await client.readContract({ ...f, functionName: "hookOf", args: [token], blockNumber });
  return { token: getAddress(token), pairToken: l.pairToken, recipient: l.creatorFeeRecipient, hook, buybackEnabled: l.buybackEnabled, poolFee: l.poolFee, tickSpacing: l.tickSpacing };
}

/** The assets a recipient of this launch can be credited, in the order of ponsClaimSpecs: ETH, the launch token, then an ERC-20 quote token. */
export function ponsAssets(launch: Pick<PonsLaunch, "token" | "pairToken">): Address[] {
  return isAddressEqual(launch.pairToken, zeroAddress) ? [zeroAddress, launch.token] : [zeroAddress, launch.token, launch.pairToken];
}

/** What the escrow holds for `recipient`, per asset. Credits are kept per recipient, across every launch it receives for. */
export async function ponsCredits(client: PublicClient, recipient: Address, assets: Address[], blockNumber?: bigint): Promise<{ asset: Address; amount: bigint }[]> {
  const e = { address: ponsV3.feeEscrow, abi: ponsFeeEscrowAbi } as const;
  return Promise.all(
    assets.map(async (asset) => ({
      asset,
      amount: isAddressEqual(asset, zeroAddress)
        ? await client.readContract({ ...e, functionName: "balanceOf", args: [recipient], blockNumber })
        : await client.readContract({ ...e, functionName: "balanceOfToken", args: [recipient, asset], blockNumber }),
    })),
  );
}

/** The recipient's call that points the launch's creator fees at `to`, such as a vault. A vault's root sends it the same way. */
export function ponsMoveFees(token: Address, to: Address): Call {
  return { to: ponsV3.factory, value: 0n, data: encodeFunctionData({ abi: ponsV3FactoryAbi, functionName: "transferCreatorFeeRecipient", args: [token, to] }) };
}

/** The recipient's call that turns the launch's Pons buyback on or off. */
export function ponsSetBuyback(token: Address, enabled: boolean): Call {
  return { to: ponsV3.factory, value: 0n, data: encodeFunctionData({ abi: ponsV3FactoryAbi, functionName: "setBuybackEnabled", args: [token, enabled] }) };
}

/**
 * The keeper's list for one launch: claim(), then claimToken(asset) with its argument fixed to the asset, for the
 * launch token and, for an ERC-20 quote, the quote token. Create it with createCallAdapter and turn every function on
 * with callAdapterSetup. The claims pay the vault only; nothing on the list sends anything out of it.
 */
export function ponsClaimSpecs(launch: Pick<PonsLaunch, "token" | "pairToken">): CallSpec[] {
  const [, ...tokens] = ponsAssets(launch);
  return [
    callSpec({ target: ponsV3.feeEscrow, signature: "claim()" }),
    ...tokens.map((t) => callSpec({ target: ponsV3.feeEscrow, signature: "claimToken(address)", rules: [{ arg: 0, check: "Equal", value: t }] })),
  ];
}

/**
 * The call steps that claim every credit above zero, for the list of ponsClaimSpecs (the escrow refuses a claim of
 * zero). An empty result means there is nothing to claim.
 */
export function ponsClaimSteps(launch: Pick<PonsLaunch, "token" | "pairToken">, credits: { asset: Address; amount: bigint }[]): CallStep[] {
  const assets = ponsAssets(launch);
  const steps: CallStep[] = [];
  assets.forEach((asset, spec) => {
    const c = credits.find((x) => isAddressEqual(x.asset, asset));
    if (!c || c.amount === 0n) return;
    steps.push({ spec, args: spec === 0 ? ("0x" as Hex) : callArgs("claimToken(address)", [asset]) });
  });
  return steps;
}

/**
 * Fee split: after each claim the keeper moves fixed shares of the fee to sub-vaults of the creator fee vault, through
 * the family transfer adapter. The vault's Gate lets the keeper reach linked sub-vaults only, up to a cap per asset and
 * period; the shares are the keeper's own setting, in basis points of the amount it splits.
 */
export const PONS_SPLIT_WHOLE = 10_000;
export const PONS_SPLIT_MAX_PARTS = 8;

export interface PonsSplitPart {
  to: Address;
  /** Basis points of each split amount; the parts add up to PONS_SPLIT_WHOLE. */
  bps: number;
}

/** Throws unless the parts are 1 to PONS_SPLIT_MAX_PARTS distinct addresses with whole, positive shares adding up to PONS_SPLIT_WHOLE. */
export function checkPonsSplit(parts: PonsSplitPart[]): void {
  if (parts.length === 0 || parts.length > PONS_SPLIT_MAX_PARTS) throw new Error(`a split has 1 to ${PONS_SPLIT_MAX_PARTS} parts`);
  let total = 0;
  parts.forEach((p, i) => {
    if (isAddressEqual(p.to, zeroAddress)) throw new Error(`part ${i} has no address`);
    if (!Number.isInteger(p.bps) || p.bps <= 0) throw new Error(`part ${i} needs a whole, positive share in basis points`);
    if (parts.findIndex((q) => isAddressEqual(q.to, p.to)) !== i) throw new Error(`${p.to} is in the split twice`);
    total += p.bps;
  });
  if (total !== PONS_SPLIT_WHOLE) throw new Error(`the shares add up to ${total} basis points, not ${PONS_SPLIT_WHOLE}`);
}

/** Each part's amount of `amount`, rounded down; the rounding remainder stays in the vault. */
export function ponsSplitAmounts(amount: bigint, parts: PonsSplitPart[]): bigint[] {
  checkPonsSplit(parts);
  return parts.map((p) => (amount * BigInt(p.bps)) / BigInt(PONS_SPLIT_WHOLE));
}

/** The next `count` sub-vault addresses of `vault` whose salt has not been used, from salt 1 up. */
export async function ponsSplitTargets(client: PublicClient, vault: Address, count: number): Promise<{ salt: bigint; address: Address }[]> {
  if (!Number.isInteger(count) || count < 1 || count > PONS_SPLIT_MAX_PARTS) throw new Error(`count is 1 to ${PONS_SPLIT_MAX_PARTS}`);
  const out: { salt: bigint; address: Address }[] = [];
  for (let salt = 1n; out.length < count; salt++) {
    if (salt > 1000n) throw new Error("no free sub-vault salt below 1000");
    const address = await client.readContract({ address: mortise.subVaults, abi: subVaultsAbi, functionName: "predictSubVault", args: [vault, salt] });
    if (!(await client.getCode({ address }))) out.push({ salt, address });
  }
  return out;
}

export interface PonsSplitSetup {
  vault: Address;
  /** The keeper's lease, as the Gate knows it. */
  actor: Address;
  launch: Pick<PonsLaunch, "token" | "pairToken">;
  /** Sub-vaults to create; existing linked sub-vaults are passed in `existing` instead. */
  create: number;
  existing?: Address[];
  /**
   * The cap per asset and period, in raw units; an asset left out gets no cap, so the keeper cannot move it. A cap is
   * per actor and asset across all adapters: it replaces one the keeper already has, so give the split a keeper of its
   * own (the claim keeper's lease, which moves nothing else).
   */
  caps: { asset: Address; limit: bigint }[];
  /** Seconds; 1 day by default. */
  period?: bigint;
}

/**
 * The calls of one root operation that set up a split: the sub-vault module (once), the new sub-vaults and their
 * links, the family transfer adapter for the keeper, its market for each capped asset, and the caps. Lock v2 reviews
 * every call here as a known change, so the vault stays locked.
 */
export async function ponsSplitSetup(client: PublicClient, s: PonsSplitSetup): Promise<{ children: Address[]; calls: Call[] }> {
  const assets = ponsAssets(s.launch);
  for (const c of s.caps) {
    if (!assets.some((a) => isAddressEqual(a, c.asset))) throw new Error(`${c.asset} is not an asset of this launch`);
    if (c.limit <= 0n || c.limit >= 2n ** 128n) throw new Error(`the cap of ${c.asset} is out of range`);
  }
  if (s.caps.length === 0) throw new Error("set a cap for at least one asset, or the keeper cannot move anything");
  const period = s.period ?? 86_400n;
  if (period <= 0n || period >= 2n ** 64n) throw new Error("period is out of range");
  const existing = s.existing ?? [];
  for (const child of existing) {
    const parent = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "liveParent", args: [child] });
    if (!isAddressEqual(parent, s.vault)) throw new Error(`${child} is not a linked sub-vault of ${s.vault}`);
  }
  if (existing.length + s.create < 1 || existing.length + s.create > PONS_SPLIT_MAX_PARTS) throw new Error(`a split has 1 to ${PONS_SPLIT_MAX_PARTS} sub-vaults`);
  const targets = s.create > 0 ? await ponsSplitTargets(client, s.vault, s.create) : [];
  const calls: Call[] = [];
  const installed = await client.readContract({ address: s.vault, abi: accountAbi, functionName: "isModuleInstalled", args: [MODULE_TYPE.executor, mortise.subVaults, "0x"] });
  if (!installed) {
    calls.push({ to: s.vault, value: 0n, data: encodeFunctionData({ abi: accountAbi, functionName: "installModule", args: [MODULE_TYPE.executor, mortise.subVaults, "0x"] }) });
  }
  for (const t of targets) calls.push(subVaults.create(s.vault, t.salt));
  for (const t of targets) calls.push(gate.acceptChild(t.address));
  calls.push(gate.setAdapterAccess(s.actor, mortise.familyTransfer, true));
  for (const c of s.caps) {
    calls.push(gate.setMarket(mortise.familyTransfer, markets.familyTransfer(c.asset), true));
    calls.push(gate.setCap(s.actor, c.asset, c.limit, period));
  }
  return { children: [...existing.map((a) => getAddress(a)), ...targets.map((t) => t.address)], calls };
}

export interface PonsSplitRun {
  vault: Address;
  /** The keeper as the Gate sees it: its lease, or its own key. */
  actor: Address;
  /** The launch's claim adapter (predictCallAdapter of ponsClaimSpecs). */
  adapter: Address;
  launch: Pick<PonsLaunch, "token" | "pairToken">;
  parts: PonsSplitPart[];
  /** The claims the vault turned on, by index in ponsClaimSpecs; all of them when left out. */
  enabled?: number[];
}

/**
 * One keeper run: claim every credit above zero, then move each part's share of what was claimed to its sub-vault.
 * An asset's split amount is its credit, or the cap left in the current window if that is less, and nothing for an
 * asset without a family market; the rest stays in the vault. Throws when the Gate would refuse the moves: the actor
 * without the family transfer adapter, or a part that is not a linked sub-vault. Returns the actions for one keeper call (an empty list when nothing waits), the claim steps in them and
 * the amounts per asset.
 */
export async function ponsSplitRun(client: PublicClient, r: PonsSplitRun): Promise<{ actions: Action[]; steps: CallStep[]; split: { asset: Address; claimed: bigint; split: bigint; amounts: bigint[] }[] }> {
  checkPonsSplit(r.parts);
  // Anything the Gate would refuse is checked first: one refusal would revert the claim with it.
  const g = { address: mortise.gate, abi: gateAbi } as const;
  if (!(await client.readContract({ ...g, functionName: "canUse", args: [r.vault, r.actor, mortise.familyTransfer] }))) {
    throw new Error(`${r.actor} may not use the family transfer adapter; the owner sets up the split first`);
  }
  for (const p of r.parts) {
    const parent = await client.readContract({ ...g, functionName: "liveParent", args: [p.to] });
    if (!isAddressEqual(parent, r.vault)) throw new Error(`${p.to} is not a linked sub-vault of ${r.vault}`);
  }
  const assets = ponsAssets(r.launch);
  const all = await ponsCredits(client, r.vault, assets);
  const credits = r.enabled ? all.filter((_, i) => r.enabled!.includes(i)) : all;
  const steps = ponsClaimSteps(r.launch, credits);
  if (steps.length === 0) return { actions: [], steps: [], split: [] };
  const open = await client.readContract({ ...g, functionName: "hasOpenMarkets", args: [r.vault, r.actor, mortise.familyTransfer] });
  const now = (await client.getBlock()).timestamp;
  const out: Action[] = [actions.call(r.adapter, steps)];
  const split: { asset: Address; claimed: bigint; split: bigint; amounts: bigint[] }[] = [];
  for (const c of credits) {
    if (c.amount === 0n) continue;
    // An asset whose family market the owner did not allow is claimed and kept in the vault.
    const market = open || (await client.readContract({ ...g, functionName: "isMarket", args: [r.vault, mortise.familyTransfer, markets.familyTransfer(c.asset)] }));
    const cap = await client.readContract({ ...g, functionName: "cap", args: [r.vault, r.actor, c.asset] });
    const fresh = cap.period === 0n || now >= cap.windowStart + cap.period;
    const used = fresh ? 0n : cap.used;
    const left = !market ? 0n : cap.limit > used ? cap.limit - used : 0n;
    const base = c.amount < left ? c.amount : left;
    const amounts = ponsSplitAmounts(base, r.parts);
    r.parts.forEach((p, i) => {
      if (amounts[i]! > 0n) out.push(actions.familyTransfer({ token: c.asset, to: p.to, amount: amounts[i]! }));
    });
    split.push({ asset: c.asset, claimed: c.amount, split: base, amounts });
  }
  return { actions: out, steps, split };
}
