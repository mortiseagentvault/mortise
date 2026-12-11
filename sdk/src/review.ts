import { decodeAbiParameters, encodeFunctionData, getAddress, isAddressEqual, type AbiParameter, type Address, type Hex, type PublicClient } from "viem";
import { agentLeaseV2Abi, automationAbi, compoundAbi, gateAbi, rebalanceAbi } from "./abis.ts";
import { deployBlock, mortise, retiredAdapters } from "./addresses.ts";
import { isMortiseLease } from "./lease.ts";
import type { Call } from "./userop.ts";

/**
 * Checks of a vault's settings that the contracts allow but an owner should know about, and the calls that tighten
 * them. Every call here only takes access away, so under the timelock it runs at once.
 */

const gateCall = (data: Hex): Call => ({ to: mortise.gate, value: 0n, data });

/** Reads Gate events of one kind in chunks the RPC accepts. */
async function gateLogs<N extends "AdapterAccessSet" | "ModuleSet">(client: PublicClient, name: N, args: Record<string, Address>, fromBlock: bigint) {
  const event = gateAbi.find((x) => x.type === "event" && x.name === name) as Extract<(typeof gateAbi)[number], { type: "event"; name: N }>;
  const head = await client.getBlockNumber({ cacheTime: 0 });
  const out = [];
  let step = 500_000n;
  for (let start = fromBlock; start <= head; ) {
    const end = start + step - 1n > head ? head : start + step - 1n;
    try {
      out.push(...(await client.getLogs({ address: mortise.gate, event, args: args as never, fromBlock: start, toBlock: end })));
      start = end + 1n;
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
    }
  }
  return { logs: out, head };
}

/** Time the owner keeps, by default, to notice a recovery request and schedule cancelRecovery: one day. */
export const RECOVERY_NOTICE = 86_400n;

/**
 * Whether the owner can still stop a guardian recovery: under the timelock, the owner's cancelRecovery is scheduled
 * and waits the timelock's delay, so the recovery delay must cover that delay plus `notice`, the time the owner needs
 * to see the request and schedule the cancel (RECOVERY_NOTICE by default). Returns why the pair is unsafe, or undefined.
 */
export function recoveryDelayRisk(recoveryDelay: bigint, timelockDelay: bigint, notice = RECOVERY_NOTICE): string | undefined {
  if (timelockDelay === 0n || recoveryDelay === 0n || recoveryDelay >= timelockDelay + notice) return undefined;
  return `the recovery delay (${recoveryDelay} s) is shorter than the timelock's delay (${timelockDelay} s) plus ${notice} s to notice a request and schedule cancelRecovery; set a recovery delay of at least ${timelockDelay + notice} s`;
}

/** Throws when a recovery delay would not outlast the vault's timelock delay with room to act (see recoveryDelayRisk). */
export function checkRecoveryDelay(recoveryDelay: bigint, timelockDelay: bigint, notice = RECOVERY_NOTICE): void {
  const risk = recoveryDelayRisk(recoveryDelay, timelockDelay, notice);
  if (risk) throw new Error(risk);
}

/**
 * What a cap change does to the amount used in the current window. Gate.setCap with another period starts a fresh
 * window, so an actor that spent its limit can spend a whole new limit at once, even when the new cap is smaller.
 * Returns a warning for that case, or undefined; to tighten a cap, lower the limit and keep the period.
 */
export function capChangeWarning(current: { limit: bigint; used: bigint; period: bigint }, next: { limit: bigint; period: bigint }): string | undefined {
  if (current.period === 0n || current.period === next.period || current.used === 0n) return undefined;
  return `changing the period from ${current.period} s to ${next.period} s resets the ${current.used} already used in this window, so the actor may spend up to ${next.limit} again at once; to tighten, lower the limit and keep the period`;
}

/**
 * Actors of `vault` that may still use a retired adapter (retiredAdapters: the Sushi adapter and the first 1inch
 * adapter), with the calls that take that access away.
 */
export async function retiredAccess(client: PublicClient, vault: Address, o: { fromBlock?: bigint } = {}) {
  const found: { actor: Address; adapter: Address; name: keyof typeof retiredAdapters }[] = [];
  for (const [name, adapter] of Object.entries(retiredAdapters) as [keyof typeof retiredAdapters, Address][]) {
    const { logs, head } = await gateLogs(client, "AdapterAccessSet", { vault, adapter }, o.fromBlock ?? deployBlock);
    const actors = new Map<string, Address>();
    for (const l of logs) if (l.args.actor) actors.set(l.args.actor.toLowerCase(), getAddress(l.args.actor));
    for (const actor of actors.values()) {
      const can = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, actor, adapter], blockNumber: head });
      if (can) found.push({ actor, adapter: getAddress(adapter), name });
    }
  }
  const calls = found.map((f) => gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [f.actor, f.adapter, false] })));
  return { access: found, calls };
}

const taskList = (abi: readonly unknown[], fn: string) => {
  const item = (abi as { type: string; name?: string; inputs?: AbiParameter[] }[]).find((x) => x.type === "function" && x.name === fn)!;
  return item.inputs!.slice(0, 1);
};

const dcaPlan: AbiParameter[] = [
  {
    type: "tuple",
    components: [
      { name: "action", type: "tuple", components: [{ name: "adapter", type: "address" }, { name: "data", type: "bytes" }] },
      { name: "keeper", type: "address" },
      { name: "interval", type: "uint64" },
      { name: "nextAt", type: "uint64" },
      { name: "runsLeft", type: "uint32" },
    ],
  },
];

/** Whether `agent` is a lease of MortiseAgentLeaseFactoryV2 that acts for `vault`. */
async function isLeaseV2Of(client: PublicClient, agent: Address, vault: Address): Promise<boolean> {
  if (!(await isMortiseLease(client, agent, { factory: mortise.agentLeasesV2 }))) return false;
  const v = await client.readContract({ address: agent, abi: agentLeaseV2Abi, functionName: "VAULT" });
  return isAddressEqual(v, vault);
}

/** The keepers a catalog module's state names, or undefined for a module the SDK cannot read. */
function keepersOf(module: Address, state: Hex): Address[] | undefined {
  if (state === "0x") return [];
  const list = (params: readonly AbiParameter[]) => (decodeAbiParameters(params, state)[0] as { keeper: Address }[]).map((x) => x.keeper);
  if (isAddressEqual(module, mortise.automation)) return list(taskList(automationAbi, "encodeTasks"));
  if (isAddressEqual(module, mortise.compound)) return list(taskList(compoundAbi, "encodePositions"));
  if (isAddressEqual(module, mortise.rebalance)) return list(taskList(rebalanceAbi, "encodePairs"));
  if (isAddressEqual(module, mortise.dca)) return [(decodeAbiParameters(dcaPlan, state)[0] as { keeper: Address }).keeper];
  return undefined;
}

/**
 * Every call that cuts `agent` off from `vault` at once: removes it as an agent, takes away its adapter access and
 * open floor, and turns off each module it keeps. Module triggers are authorised by the module's own keeper list, so
 * turning the module off is what ends a keeper's runs; a MortiseAgentLeaseV2 of this vault checks the Gate's agent
 * list on every trigger, so its modules stay on. Turning a module off drops its tasks; setting it up again without
 * this keeper is a widening step, scheduled under the timelock. `unread` lists enabled modules whose state the SDK
 * cannot read: check their keepers yourself.
 */
export async function agentCutOff(client: PublicClient, vault: Address, agent: Address, o: { fromBlock?: bigint } = {}) {
  const from = o.fromBlock ?? deployBlock;
  const calls: Call[] = [];
  const [named, until, openFloor] = await Promise.all([
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, agent] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "agentUntil", args: [vault, agent] }),
    client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "hasOpenFloor", args: [vault, agent] }),
  ]);
  if (named || until !== 0n) calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAgent", args: [agent, 0n] })));
  const access = await gateLogs(client, "AdapterAccessSet", { vault, actor: agent }, from);
  const adapters = new Map<string, Address>();
  for (const l of access.logs) if (l.args.adapter) adapters.set(l.args.adapter.toLowerCase(), getAddress(l.args.adapter));
  const removed: Address[] = [];
  for (const adapter of adapters.values()) {
    if (await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "canUse", args: [vault, agent, adapter], blockNumber: access.head })) {
      calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setAdapterAccess", args: [agent, adapter, false] })));
      removed.push(adapter);
    }
  }
  if (openFloor) calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setOpenFloor", args: [agent, false] })));
  // A V2 lease of this vault triggers only while the Gate names it, so removing it as an agent already ends its runs.
  if (await isLeaseV2Of(client, agent, vault)) return { calls, adapters: removed, modulesOff: [] as Address[], unread: [] as Address[] };
  const set = await gateLogs(client, "ModuleSet", { vault }, from);
  const modules = new Map<string, Address>();
  for (const l of set.logs) if (l.args.module) modules.set(l.args.module.toLowerCase(), getAddress(l.args.module));
  const turnedOff: Address[] = [];
  const unread: Address[] = [];
  for (const module of modules.values()) {
    const on = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isModule", args: [vault, module], blockNumber: set.head });
    if (!on) continue;
    const state = await client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "moduleState", args: [vault, module], blockNumber: set.head });
    const keepers = keepersOf(module, state);
    if (!keepers) {
      unread.push(module);
      continue;
    }
    if (keepers.some((k) => isAddressEqual(k, agent))) {
      calls.push(gateCall(encodeFunctionData({ abi: gateAbi, functionName: "setModule", args: [module, false, "0x"] })));
      turnedOff.push(module);
    }
  }
  return { calls, adapters: removed, modulesOff: turnedOff, unread };
}
