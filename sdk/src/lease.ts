import { hkdf } from "@noble/hashes/hkdf";
import { sha256 } from "@noble/hashes/sha2";
import { keccak_256 } from "@noble/hashes/sha3";
import {
  bytesToHex,
  encodeAbiParameters,
  encodeFunctionData,
  getAddress,
  hexToBytes,
  keccak256,
  toBytes,
  zeroHash,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { agentLeaseV2Abi as agentLeaseAbi, agentLeaseFactoryV2Abi as agentLeaseFactoryAbi, gateAbi } from "./abis.ts";
import { mortise, leaseFactoryDeployBlock, leaseFactoryV2DeployBlock } from "./addresses.ts";
import type { Call } from "./userop.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

/** The shortest and longest time one renewal value adds, and the longest a lease may run ahead (the contract's). */
export const LEASE_MIN_STEP = 3_600n;
export const LEASE_MAX_STEP = 7n * 86_400n;
export const LEASE_MAX_LEAD = 30n * 86_400n;
/** A lease's chain holds enough values for this long of renewals; then the owner makes a lease with a new number. */
export const LEASE_CHAIN_SPAN = 730n * 86_400n;

const RENEW_TAG = hexToBytes(keccak256(toBytes("mortise/lease/renew/v1")));
const KILL_TAG = keccak256(toBytes("mortise/lease/kill/v1"));
const enc = (s: string) => new TextEncoder().encode(s);

/** A new random lease secret. Keep it like a private key: whoever holds it can renew and kill the owner's leases. */
export function generateLeaseSecret(): Hex {
  return bytesToHex(crypto.getRandomValues(new Uint8Array(32)));
}

/** What a lease is: the vault it acts in, the operator's key, its number, and how renewals run. */
export interface LeaseTerms {
  vault: Address;
  /** The ordinary key that acts through the lease. */
  operator: Address;
  /** For the same vault and operator, two leases of one number are never named at once (nextLeaseNumber, leaseSetup). */
  number: bigint;
  /** Seconds each renewal value adds: 1 hour to 7 days. */
  step: bigint;
  /** The lease never runs further than this past the time it was last renewed: `step` to 30 days. */
  maxAhead: bigint;
  /** Whether the lease has a kill value, which anyone the owner gives it to can send to end the lease at once. */
  kill: boolean;
}

/** A lease's hash chain, from the owner's secret. Only `killValue` and the values from `links` are ever revealed. */
export interface LeaseChain {
  terms: LeaseTerms;
  chainId: number;
  factory: Address;
  gate: Address;
  /** keccak256(abi.encode(factory, gate, vault, operator, number, step, maxAhead)), as the lease stores it. */
  termsHash: Hex;
  /** The value the lease starts from. */
  anchor: Hex;
  /** The lease's KILL: the hash of the kill value, or zero without one. */
  killHash: Hex;
  /** The value that ends the lease for good, when it has one. */
  killValue: Hex | undefined;
  /** How many renewal values the chain holds. */
  length: number;
  /** How many values were revealed when the lease's tip is `tip`; undefined when `tip` is not on this chain. */
  revealed(tip: Hex): number | undefined;
  /** The next `count` values to reveal after `tip`, in the order the lease takes them. */
  links(tip: Hex, count: number): Hex[];
}

function checkTerms(t: LeaseTerms) {
  if (t.step < LEASE_MIN_STEP || t.step > LEASE_MAX_STEP) throw new Error("a lease's step must be 1 hour to 7 days");
  if (t.maxAhead < t.step || t.maxAhead > LEASE_MAX_LEAD) throw new Error("a lease's maxAhead must be from its step to 30 days");
  if (t.number < 0n) throw new Error("a lease number cannot be negative");
}

/** Where a Mortise lease factory's LeaseCreated events start; 0 for any other factory. */
function factoryBlock(factory: Address): bigint {
  if (getAddress(factory) === getAddress(mortise.agentLeasesV2)) return leaseFactoryV2DeployBlock;
  if (getAddress(factory) === getAddress(mortise.agentLeases)) return leaseFactoryDeployBlock;
  return 0n;
}

/** The TERMS hash a lease of these terms made by `factory` stores. */
function termsHashOf(factory: Address, gate: Address, vault: Address, operator: Address, number: bigint, step: bigint, maxAhead: bigint): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint64" }, { type: "uint64" }],
      [factory, gate, vault, operator, number, step, maxAhead],
    ),
  );
}

/**
 * The hash chain of a lease, derived from the owner's secret (generateLeaseSecret or leaseSecretFromPhrase) and every
 * one of the lease's terms, so no two leases share a value. Value 0 is the chain's seed, each next value is the
 * contract's renewHash of the one before, and the last is the anchor; renewals reveal them from the anchor down. The
 * chain's length follows from the step (LEASE_CHAIN_SPAN), so the same secret and terms always give the same lease.
 * The factory is MortiseAgentLeaseFactoryV2 unless `o.factory` names another (the first factory, for its leases).
 */
export function leaseChain(secret: Hex, terms: LeaseTerms, o: { chainId: number; factory?: Address; gate?: Address }): LeaseChain {
  checkTerms(terms);
  const key = hexToBytes(secret);
  if (key.length !== 32) throw new Error("the lease secret must be 32 bytes");
  const factory = getAddress(o.factory ?? mortise.agentLeasesV2);
  const gateAddress = getAddress(o.gate ?? mortise.gate);
  const vault = getAddress(terms.vault);
  const operator = getAddress(terms.operator);
  const termsHash = termsHashOf(factory, gateAddress, vault, operator, terms.number, terms.step, terms.maxAhead);
  const info = hexToBytes(
    encodeAbiParameters([{ type: "uint256" }, { type: "bytes32" }, { type: "bool" }], [BigInt(o.chainId), termsHash, terms.kill]),
  );
  const derive = (label: string) => hkdf(sha256, key, enc("mortise"), new Uint8Array([...enc(label), ...info]), 32);
  const chainId = hexToBytes(`0x${BigInt(o.chainId).toString(16).padStart(64, "0")}`);
  let killValue: Hex | undefined;
  let killHash: Hex = zeroHash;
  if (terms.kill) {
    killValue = bytesToHex(derive("mortise/lease/kill/v1"));
    killHash = keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }, { type: "bytes32" }, { type: "bytes32" }], [KILL_TAG, BigInt(o.chainId), termsHash, killValue]));
  }
  const length = Number((LEASE_CHAIN_SPAN + terms.step - 1n) / terms.step);
  const values = new Uint8Array((length + 1) * 32);
  values.set(derive("mortise/lease/chain/v1"), 0);
  const buf = new Uint8Array(160);
  buf.set(RENEW_TAG, 0);
  buf.set(chainId, 32);
  buf.set(hexToBytes(termsHash), 64);
  buf.set(hexToBytes(killHash), 96);
  for (let i = 1; i <= length; i++) {
    buf.set(values.subarray((i - 1) * 32, i * 32), 128);
    values.set(keccak_256(buf), i * 32);
  }
  const at = (i: number) => bytesToHex(values.subarray(i * 32, (i + 1) * 32));
  const index = new Map<string, number>();
  for (let i = 0; i <= length; i++) index.set(at(i), i);
  const revealed = (tip: Hex) => {
    const i = index.get(tip.toLowerCase());
    return i === undefined ? undefined : length - i;
  };
  const chain: LeaseChain = {
    terms: { ...terms, vault, operator },
    chainId: o.chainId,
    factory,
    gate: gateAddress,
    termsHash,
    anchor: at(length),
    killHash,
    killValue,
    length,
    revealed,
    links(tip: Hex, count: number) {
      const done = revealed(tip);
      if (done === undefined) throw new Error("the lease's tip is not on this chain: another secret or other terms made it");
      if (!Number.isInteger(count) || count < 1) throw new Error("give at least one value to reveal");
      if (done + count > length) throw new Error(`this lease's chain has ${length - done} values left; make a lease with a new number`);
      return Array.from({ length: count }, (_, k) => at(length - done - 1 - k));
    },
  };
  // Kept out of logs and JSON: whoever sees the kill value can end the lease.
  Object.defineProperty(chain, "killValue", { enumerable: false });
  return chain;
}

/** The lease's chain on the client's chain, for the V2 factory (or `o.factory`) and the live Gate. */
export async function leaseChainFor(client: PublicClient, secret: Hex, terms: LeaseTerms, o: { factory?: Address } = {}): Promise<LeaseChain> {
  return leaseChain(secret, terms, { chainId: await client.getChainId(), factory: o.factory });
}

const createArgs = (c: LeaseChain) => [c.terms.vault, c.terms.operator, c.terms.number, c.terms.step, c.terms.maxAhead, c.anchor, c.killHash] as const;

/** The lease's address, from the factory (the address depends on every term, the anchor and the kill hash). */
export function predictLease(client: PublicClient, c: LeaseChain): Promise<Address> {
  return client.readContract({ address: c.factory, abi: agentLeaseFactoryAbi, functionName: "predict", args: createArgs(c) });
}

/** Scans the factory's LeaseCreated events in chunks the RPC accepts. */
async function leaseLogs(client: PublicClient, factory: Address, args: { lease?: Address; vault?: Address; operator?: Address }, fromBlock: bigint) {
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const event = agentLeaseFactoryAbi.find((x) => x.type === "event" && x.name === "LeaseCreated")!;
  const out = [];
  let step = 500_000n;
  for (let start = fromBlock; start <= head; ) {
    const end = start + step - 1n > head ? head : start + step - 1n;
    try {
      out.push(...(await client.getLogs({ address: factory, event, args, fromBlock: start, toBlock: end })));
      start = end + 1n;
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
    }
  }
  return out;
}

/**
 * Whether a Mortise lease factory (or `o.factory`) created the lease at `lease`: a contract that only looks like one is
 * not. Without `o.factory`, both factories count.
 */
export async function isMortiseLease(client: PublicClient, lease: Address, o: { factory?: Address; fromBlock?: bigint } = {}): Promise<boolean> {
  for (const factory of o.factory ? [o.factory] : [mortise.agentLeasesV2, mortise.agentLeases]) {
    if ((await leaseLogs(client, factory, { lease }, o.fromBlock ?? factoryBlock(factory))).length > 0) return true;
  }
  return false;
}

/** The leases a Mortise lease factory (the V2 one by default) made for `operator`, oldest first. */
export async function leasesOfOperator(client: PublicClient, operator: Address, o: { factory?: Address; fromBlock?: bigint } = {}) {
  const factory = o.factory ?? mortise.agentLeasesV2;
  const logs = await leaseLogs(client, factory, { operator }, o.fromBlock ?? factoryBlock(factory));
  return logs.map((l) => ({ lease: l.args.lease!, vault: l.args.vault!, number: l.args.number!, blockNumber: l.blockNumber, transactionHash: l.transactionHash }));
}

/**
 * The lowest lease number (1 or more) that no lease of this vault and operator uses. Anyone may create a lease, so the
 * first free number is taken rather than one above the highest: a lease with a huge number cannot push it out of reach.
 */
export async function nextLeaseNumber(client: PublicClient, vault: Address, operator: Address, o: { factory?: Address; fromBlock?: bigint } = {}): Promise<bigint> {
  const factory = o.factory ?? mortise.agentLeasesV2;
  const logs = await leaseLogs(client, factory, { vault, operator }, o.fromBlock ?? factoryBlock(factory));
  const used = new Set(logs.map((l) => l.args.number).filter((n): n is bigint => n !== undefined));
  let next = 1n;
  while (used.has(next)) next++;
  return next;
}

/**
 * The calls that create the lease and name it as the vault's agent until `until` (a unix time), for the vault's own
 * root operation; add the lease's adapters and caps with gate.setAdapterAccess and gate.setCap (or agentCalls), the
 * lease being the actor. Refuses a number that another lease of this vault and operator holds while the Gate names
 * it, so two leases of one number are never both in use, and a lease of these terms that has already ended. The
 * lease starts expired: it acts only after its first renewal.
 */
export async function leaseSetup(client: PublicClient, c: LeaseChain, until: bigint, o: { fromBlock?: bigint } = {}): Promise<{ lease: Address; calls: Call[] }> {
  const lease = await predictLease(client, c);
  const code = await client.getCode({ address: lease });
  if (code && code !== "0x" && (await client.readContract({ address: lease, abi: agentLeaseAbi, functionName: "ended" }))) {
    throw new Error(`the lease at ${lease} has ended and never runs again; take nextLeaseNumber for a new one`);
  }
  const used = await leaseLogs(client, c.factory, { vault: c.terms.vault, operator: c.terms.operator }, o.fromBlock ?? factoryBlock(c.factory));
  for (const l of used) {
    if (l.args.number !== c.terms.number || !l.args.lease || l.args.lease.toLowerCase() === lease.toLowerCase()) continue;
    const named = await client.readContract({ address: c.gate, abi: gateAbi, functionName: "isAgent", args: [c.terms.vault, l.args.lease] });
    if (named) throw new Error(`lease number ${c.terms.number} is held by ${l.args.lease}, which the Gate names; take nextLeaseNumber`);
  }
  if (until === 0n) throw new Error("until 0 removes the agent; give the time the Gate should stop naming the lease");
  return {
    lease,
    calls: [
      { to: c.factory, value: 0n, data: encodeFunctionData({ abi: agentLeaseFactoryAbi, functionName: "create", args: createArgs(c) }) },
      { to: c.gate, value: 0n, data: encodeFunctionData({ abi: gateAbi, functionName: "setAgent", args: [lease, until] }) },
    ],
  };
}

/** Checks that the lease at `lease` is the one this chain describes, before anything of the chain is revealed to it. */
export async function checkLease(client: PublicClient, lease: Address, c: LeaseChain): Promise<void> {
  const r = (functionName: "TERMS" | "KILL" | "VAULT" | "OPERATOR" | "GATE") => client.readContract({ address: lease, abi: agentLeaseAbi, functionName });
  const [terms, kill, vault, operator, gateOf] = await Promise.all([r("TERMS"), r("KILL"), r("VAULT"), r("OPERATOR"), r("GATE")]);
  if (terms !== c.termsHash || kill !== c.killHash || getAddress(vault) !== c.terms.vault || getAddress(operator) !== c.terms.operator || getAddress(gateOf) !== c.gate) {
    // The same terms under the other Mortise factory: the chain was made for the wrong factory.
    const other = [mortise.agentLeasesV2, mortise.agentLeases].find((f) => getAddress(f) !== c.factory);
    if (other && terms === termsHashOf(getAddress(other), c.gate, c.terms.vault, c.terms.operator, c.terms.number, c.terms.step, c.terms.maxAhead)) {
      throw new Error(`the lease at ${lease} was made by ${getAddress(other)}; make its chain with leaseChain(secret, terms, { chainId, factory: "${getAddress(other)}" })`);
    }
    throw new Error(`the lease at ${lease} has other terms than this chain`);
  }
}

/**
 * The values a renewal of `count` steps reveals now, read from the lease's tip. Send them at once with renewLease, from
 * the owner's own account: the lease takes a revealed value from any sender, and every lease the SDK sets up carries a
 * kill value.
 */
export async function leaseLinks(client: PublicClient, lease: Address, c: LeaseChain, count = 1): Promise<Hex[]> {
  await checkLease(client, lease, c);
  const tip = await client.readContract({ address: lease, abi: agentLeaseAbi, functionName: "tip", blockTag: "latest" });
  return c.links(tip, count);
}

/**
 * Sends a renewal with values from leaseLinks (any account may send it; the values are all it needs, so keep them to
 * yourself until they are sent). Values the lease already took are skipped by the contract. Returns the transaction
 * hash and the new end of the lease.
 */
export async function renewLease(client: PublicClient, wallet: Wallet, lease: Address, links: Hex[]): Promise<{ hash: Hex; leaseUntil: bigint }> {
  const { request } = await client.simulateContract({ account: wallet.account, address: lease, abi: agentLeaseAbi, functionName: "renew", args: [links] });
  const hash = await wallet.writeContract(request);
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`the renewal reverted in ${hash}`);
  return { hash, leaseUntil: await client.readContract({ address: lease, abi: agentLeaseAbi, functionName: "leaseUntil", blockNumber: receipt.blockNumber }) };
}

/** Ends the lease for good with its kill value (any account may send it). */
export async function killLease(client: PublicClient, wallet: Wallet, lease: Address, c: LeaseChain): Promise<Hex> {
  if (!c.killValue) {
    throw new Error(
      c.terms.kill
        ? "this chain object has lost its kill value (spreading or cloning a chain drops it); make the chain again with leaseChain"
        : "this lease has no kill value; end it from the vault (leaseEnd) or remove it from the Gate",
    );
  }
  await checkLease(client, lease, c);
  const { request } = await client.simulateContract({ account: wallet.account, address: lease, abi: agentLeaseAbi, functionName: "kill", args: [c.killValue] });
  const hash = await wallet.writeContract(request);
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error(`the kill reverted in ${hash}`);
  return hash;
}

/** The vault's call that ends the lease for good. Under a timelock it waits for the delay; gate.setAgent(lease, 0) does not. */
export const leaseEnd = (lease: Address): Call => ({ to: lease, value: 0n, data: encodeFunctionData({ abi: agentLeaseAbi, functionName: "end" }) });

/**
 * A lease's state, and whether its operator can act through it now (the lease and the Gate both decide). `version` is
 * the factory whose terms hash the contract reports: 2 for MortiseAgentLeaseFactoryV2, 1 for the first factory,
 * undefined for neither. It is read from the contract itself, so check isMortiseLease before trusting it. To remove a
 * lease with everything it reaches, use agentCutOff.
 */
export async function leaseStatus(client: PublicClient, lease: Address, c?: LeaseChain) {
  const block = await client.getBlock({ blockTag: "latest" });
  const r = <F extends "VAULT" | "OPERATOR" | "NUMBER" | "STEP" | "MAX_AHEAD" | "KILL" | "tip" | "leaseUntil" | "ended" | "GATE">(functionName: F) =>
    client.readContract({ address: lease, abi: agentLeaseAbi, functionName, blockNumber: block.number });
  const [vault, operator, number, step, maxAhead, kill, tip, leaseUntil, ended, gateOf] = await Promise.all([
    r("VAULT"),
    r("OPERATOR"),
    r("NUMBER"),
    r("STEP"),
    r("MAX_AHEAD"),
    r("KILL"),
    r("tip"),
    r("leaseUntil"),
    r("ended"),
    r("GATE"),
  ]);
  const g = { address: gateOf, abi: gateAbi, blockNumber: block.number } as const;
  const [named, agentUntil, paused] = await Promise.all([
    client.readContract({ ...g, functionName: "isAgent", args: [vault, lease] }),
    client.readContract({ ...g, functionName: "agentUntil", args: [vault, lease] }),
    client.readContract({ ...g, functionName: "isPaused", args: [vault] }),
  ]);
  const terms = await client.readContract({ address: lease, abi: agentLeaseAbi, functionName: "TERMS", blockNumber: block.number });
  const made = (factory: Address) => terms === termsHashOf(factory, gateOf, vault, operator, number, step, maxAhead);
  const version = made(mortise.agentLeasesV2) ? 2 : made(mortise.agentLeases) ? 1 : undefined;
  const live = !ended && block.timestamp < leaseUntil;
  const revealed = c?.revealed(tip);
  return {
    lease,
    version,
    vault,
    operator,
    number,
    step,
    maxAhead,
    hasKill: kill !== zeroHash,
    tip,
    leaseUntil,
    ended,
    live,
    named,
    agentUntil,
    paused,
    canAct: live && named && !paused,
    now: block.timestamp,
    renewalsLeft: revealed === undefined || !c ? undefined : c.length - revealed,
  };
}
