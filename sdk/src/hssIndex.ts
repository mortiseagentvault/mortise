import { decodeEventLog, getAddress, type Address, type Hex, type PublicClient } from "viem";
import { cosignedAgentFactoryAbi, quantumAgentAbi, quantumAgentFactoryAbi, quantumLockAbi, quantumLockV2Abi } from "./abis.ts";
import { cosignedAgentsDeployBlock, lockV2DeployBlock, mortise, quantumDeployBlock } from "./addresses.ts";
import { HSS, type HssSigner } from "./hss.ts";
import type { RestoreState } from "./restore.ts";

/**
 * Most indices a signer may run ahead of the contract's own next index: operations signed and not yet on chain.
 * It bounds what a copied index file could ever sign twice, and is the room each restore keeps for itself.
 */
export const HSS_LEAD = 64;

/** What a store keeps for one HSS key. */
export interface HssIndexRecord {
  /** The lowest index never handed out. */
  next: number;
  /** The first index this store may use: 0 for a new key, the restore's start after a restore. */
  base: number;
  /** The one contract (lock vault or quantum agent) this key signs for, once known. */
  contract?: Address;
  /**
   * The phrase's restores when this record started: `count`, the restore counter's count (absent in records of SDK
   * 0.3), and `generation`, which with `count` 0 or absent is the legacy account's transaction count. A later restore
   * anywhere retires the record: only the latest restore of a phrase signs (recordRetired).
   */
  generation?: number;
  count?: number;
}

/**
 * Whether a later restore of the phrase retired this record. A record started after a restore through the restore
 * counter retires when the count rises; any other when the phrase has a restore through the counter or its legacy
 * account's count rises (as SDK 0.3 read it). Only recent state is read, and once the phrase has a restore through
 * the counter, its legacy account no longer retires anything.
 */
export function recordRetired(r: HssIndexRecord, now: RestoreState): boolean {
  if (r.count && r.count > 0) return now.count > r.count;
  return now.count > 0 || now.legacy > (r.generation ?? 0);
}

/**
 * Durable record of the indices an HSS key has handed out. `update` runs `fn` with exclusive access to the key's
 * record and must write what `fn` returns to stable storage (written, flushed and renamed into place) before it
 * resolves. A record is never copied to another device or restored from a backup: a copy could hand out an index
 * twice. See fileIndexStore in "@mortiseagentvault/sdk/node" for Node.
 */
export interface HssIndexStore {
  update<T>(fn: (record: HssIndexRecord | undefined) => Promise<{ record?: HssIndexRecord; result: T }>): Promise<T>;
}

/**
 * Starts the record of a key whose every signature so far is counted in `next` (0 for a key never used). For a key
 * from a phrase, pass what restoreStart gives (`generation` and `count`), so a later restore elsewhere retires this
 * record.
 */
export async function initIndex(store: HssIndexStore, o: { next?: number; contract?: Address; generation?: number; count?: number } = {}): Promise<void> {
  const next = o.next ?? 0;
  if (!Number.isInteger(next) || next < 0 || next > HSS.capacity) throw new Error("bad start index");
  const generation = o.generation ?? 0;
  if (!Number.isInteger(generation) || generation < 0) throw new Error("bad generation");
  if (o.count !== undefined && (!Number.isInteger(o.count) || o.count < 0)) throw new Error("bad restore count");
  await store.update(async (r) => {
    if (r) throw new Error("this key already has an index record");
    return { record: { next, base: next, generation, ...(o.count !== undefined ? { count: o.count } : {}), ...(o.contract ? { contract: o.contract } : {}) }, result: undefined };
  });
}

/** How reserveIndex learns of restores elsewhere: the phrase's restore state (restoreState) or, as SDK 0.3, a count. */
export interface RestoreCheck {
  /** The phrase's restore state at a block (restoreState); a record it retires stops signing (recordRetired). */
  restores?: (blockNumber?: bigint) => Promise<RestoreState>;
  /** SDK 0.3's rule: a record stops signing once this count rises above its generation. */
  generation?: (blockNumber?: bigint) => Promise<number>;
}

/** The latest block number, never cached, for reading a contract's next index and the restore counter together. */
export async function headBlock(client: PublicClient): Promise<bigint> {
  return client.getBlockNumber({ cacheTime: 0 });
}

/**
 * Hands out the next index for `contract`, after reading the contract's own next index inside the store's lock: never
 * one handed out before, never below the contract's, never more than HSS_LEAD ahead of where the contract or this
 * store's restore stands, and the last HSS.reserved indices only for a key rotation. The record is on disk before the
 * index is returned, so a crash after this can lose an index but never reuse one. With `head`, the contract's next
 * index and the restore counter are both read at one block, so a node behind the others cannot pair an old count
 * of restores with a newer next index.
 */
export async function reserveIndex(
  store: HssIndexStore,
  contract: Address,
  chainNext: (blockNumber?: bigint) => Promise<number>,
  o: RestoreCheck & { rotation?: boolean; head?: () => Promise<bigint> } = {},
): Promise<number> {
  return store.update(async (r) => {
    if (!r) throw new Error("no index record for this key: start it with initIndex (a new key) or restoreIndex (a restore)");
    if (r.contract && r.contract.toLowerCase() !== contract.toLowerCase()) {
      throw new Error(`this HSS key signs for ${r.contract}; one key never signs for two contracts`);
    }
    const block = o.head ? await o.head() : undefined;
    // The count is per phrase: a restore of any of its keys, on this device or another, retires every older record.
    const retired = "the phrase was restored after this record started (on this device or another, for this key or another key of the phrase), so this record no longer signs; restore here to sign again";
    if (o.restores && recordRetired(r, await o.restores(block))) throw new Error(retired);
    if (o.generation && (await o.generation(block)) > (r.generation ?? 0)) throw new Error(retired);
    const onChain = await chainNext(block);
    const index = Math.max(r.next, r.base, onChain);
    const floor = Math.max(onChain, r.base);
    if (index >= floor + HSS_LEAD) {
      throw new Error(
        `${index - floor} indices were handed out and are not on chain yet; wait for those operations, or, if they will never land, number a restore (restoreIndex) to continue past them`,
      );
    }
    if (index >= HSS.capacity) throw new Error("this HSS key is spent");
    if (index >= HSS.capacity - HSS.reserved && !o.rotation) {
      throw new Error("this HSS key has only its rotation indices left: rotate it (setQuantumKey or rotate) first");
    }
    return { record: { ...r, next: index + 1, contract }, result: index };
  });
}

/**
 * Gives back an index whose signature never left this process (for instance a call refused when simulated right
 * after signing, or a send stopped before broadcast), so it does not count against the lead. Only the latest index
 * handed out can be given back. Never call this for a signature an RPC, a bundler or anyone else may have seen.
 */
export async function releaseIndex(store: HssIndexStore, contract: Address, index: number): Promise<void> {
  await store.update(async (r) => {
    if (!r || r.next !== index + 1 || !r.contract || r.contract.toLowerCase() !== contract.toLowerCase() || index < r.base) return { result: undefined };
    return { record: { ...r, next: index }, result: undefined };
  });
}

/**
 * Reserves an index and signs `message` with it. Everything that can refuse the operation must run before this:
 * an index handed out is spent whether or not its signature is used.
 */
export async function signWithStore(
  signer: HssSigner,
  store: HssIndexStore,
  contract: Address,
  chainNext: (blockNumber?: bigint) => Promise<number>,
  message: Uint8Array,
  o: RestoreCheck & { rotation?: boolean; head?: () => Promise<bigint> } = {},
): Promise<{ index: number; signature: Uint8Array }> {
  const index = await reserveIndex(store, contract, chainNext, o);
  return { index, signature: signer.sign(index, message) };
}

/**
 * Starts the record of a key restored from its phrase: restore number `restoreNumber` (numberPhraseRestore) starts
 * HSS_LEAD × (restoreNumber + 1) above the contract's next index, past anything an earlier device or restore may
 * have signed and not yet put on chain. Read `contractNext` at the block that numbered the restore, not before. The
 * record keeps the restore counter's `count` after this restore, so every record started before it retires and the
 * next restore retires this one. A record already on this device is replaced only when the restore starts at or past
 * everything it handed out.
 */
export async function restoreIndex(store: HssIndexStore, contract: Address, contractNext: number, restoreNumber: number, count: number): Promise<number> {
  if (!Number.isInteger(count) || count < 1) throw new Error("a restore numbered through the restore counter has a count of 1 or more");
  if (!Number.isInteger(restoreNumber) || restoreNumber < 0) throw new Error("bad restore number");
  const base = contractNext + HSS_LEAD * (restoreNumber + 1);
  if (base >= HSS.capacity - HSS.reserved) throw new Error("this key has too few indices left to restore; rotate to a new key");
  await store.update(async (r) => {
    if (r && r.next > base) throw new Error(`this device's record of the key is at ${r.next}, past the restore's start ${base}`);
    if (r?.contract && r.contract.toLowerCase() !== contract.toLowerCase()) throw new Error(`this HSS key signs for ${r.contract}; one key never signs for two contracts`);
    return { record: { next: base, base, contract, generation: restoreNumber + 1, count }, result: undefined };
  });
  return base;
}

/** What restoreIndex would refuse on this device, checked before a restore is numbered (and its gas spent). */
export async function checkRestore(store: HssIndexStore, contract: Address): Promise<void> {
  await store.update(async (r) => {
    if (r?.contract && r.contract.toLowerCase() !== contract.toLowerCase()) throw new Error(`this HSS key signs for ${r.contract}; one key never signs for two contracts`);
    return { result: undefined };
  });
}

/**
 * Every contract that ever held this HSS key, from both quantum locks' RootSet events, Lock v2's KeysProposed events
 * (a proposed key already signed its proof of possession, even if the proposal was cancelled) and the agent
 * factories' and agents' events. Empty means the key was never used anywhere, so it may be used for a new contract.
 */
export async function hssKeyHolders(client: PublicClient, quantumId: Hex, o: { fromBlock?: bigint; step?: bigint } = {}): Promise<Address[]> {
  const id = quantumId.toLowerCase();
  // Never viem's cached head: a key proposed or installed in the block just mined must be found.
  const latest = await client.getBlockNumber({ cacheTime: 0 });
  const from = o.fromBlock ?? quantumDeployBlock;
  const holders = new Set<string>();
  const agents: Address[] = [];
  const scan = async (
    address: Address | Address[],
    abi: typeof quantumLockAbi | typeof quantumLockV2Abi | typeof quantumAgentFactoryAbi | typeof cosignedAgentFactoryAbi | typeof quantumAgentAbi,
    eventNames: string[],
    since = from,
  ) => {
    let step = o.step ?? 500_000n;
    for (let start = since > from ? since : from; start <= latest; ) {
      const end = start + step - 1n > latest ? latest : start + step - 1n;
      let logs;
      try {
        logs = await client.getLogs({ address, fromBlock: start, toBlock: end });
      } catch (err) {
        if (step <= 1_000n) throw err;
        step /= 4n;
        continue;
      }
      for (const log of logs) {
        try {
          const ev = decodeEventLog({ abi, data: log.data, topics: log.topics }) as { eventName: string; args: Record<string, unknown> };
          const name = ev.eventName;
          if (!eventNames.includes(name)) continue;
          if (name === "AgentCreated") agents.push(ev.args.agent as Address);
          // Lock v2 logs its keys as a PqKeys tuple; the other contracts log quantumId itself.
          const pq = ev.args.pq as { lmsId?: Hex } | undefined;
          const keyId = pq ? pq.lmsId : ev.args.quantumId;
          if (String(keyId).toLowerCase() === id) holders.add(String(name === "AgentCreated" ? ev.args.agent : ev.args.account ?? log.address).toLowerCase());
        } catch {
          // Other events of the same contract.
        }
      }
      start = end + 1n;
    }
  };
  await scan(mortise.quantumLock, quantumLockAbi, ["RootSet"]);
  await scan(mortise.lockV2, quantumLockV2Abi, ["RootSet", "KeysProposed"], lockV2DeployBlock);
  await scan(mortise.quantumAgents, quantumAgentFactoryAbi, ["AgentCreated"]);
  await scan(mortise.cosignedAgents, cosignedAgentFactoryAbi, ["AgentCreated"], cosignedAgentsDeployBlock);
  // A few agents per query: gateways limit the addresses of one log query. Both versions log KeyRotated alike.
  for (let i = 0; i < agents.length; i += 10) await scan(agents.slice(i, i + 10), quantumAgentAbi, ["KeyRotated"]);
  return [...holders].map((a) => getAddress(a));
}
