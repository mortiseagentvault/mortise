import { decodeEventLog, getAddress, keccak256, toHex, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";
import { quantumAgentAbi, quantumAgentFactoryAbi, quantumLockAbi } from "./abis.ts";
import { mortise, quantumDeployBlock } from "./addresses.ts";
import { HSS, type HssSigner } from "./hss.ts";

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
   * The phrase's restore counter nonce when this record started (0 when absent). A restore anywhere moves the
   * counter past it, and the record stops signing: only the latest restore of a phrase signs.
   */
  generation?: number;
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
 * from a phrase, pass the restore counter's current nonce as `generation` (restoreGeneration), so a later restore
 * elsewhere retires this record.
 */
export async function initIndex(store: HssIndexStore, o: { next?: number; contract?: Address; generation?: number } = {}): Promise<void> {
  const next = o.next ?? 0;
  if (!Number.isInteger(next) || next < 0 || next > HSS.capacity) throw new Error("bad start index");
  const generation = o.generation ?? 0;
  if (!Number.isInteger(generation) || generation < 0) throw new Error("bad generation");
  await store.update(async (r) => {
    if (r) throw new Error("this key already has an index record");
    return { record: { next, base: next, generation, ...(o.contract ? { contract: o.contract } : {}) }, result: undefined };
  });
}

/** The restore counter's nonce on chain (at `blockNumber`, or the latest block): how many restores were numbered. */
export async function restoreGeneration(client: PublicClient, counter: Address, blockNumber?: bigint): Promise<number> {
  return client.getTransactionCount(blockNumber === undefined ? { address: counter, blockTag: "latest" } : { address: counter, blockNumber });
}

/** The latest block number, never cached, for reading a contract's next index and the restore counter together. */
export async function headBlock(client: PublicClient): Promise<bigint> {
  return client.getBlockNumber({ cacheTime: 0 });
}

/** ETH the restore counter needs for one numberRestore transaction, with a margin; the funder sends the shortfall. */
export async function restoreFunding(client: PublicClient, counter: Address): Promise<bigint> {
  const data = keccak256(toHex("mortise restore estimate"));
  const [gas, fees] = await Promise.all([client.estimateGas({ account: counter, to: counter, value: 0n, data }), client.estimateFeesPerGas()]);
  return (gas * fees.maxFeePerGas * 2n);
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
  o: { rotation?: boolean; generation?: (blockNumber?: bigint) => Promise<number>; head?: () => Promise<bigint> } = {},
): Promise<number> {
  return store.update(async (r) => {
    if (!r) throw new Error("no index record for this key: start it with initIndex (a new key) or restoreIndex (a restore)");
    if (r.contract && r.contract.toLowerCase() !== contract.toLowerCase()) {
      throw new Error(`this HSS key signs for ${r.contract}; one key never signs for two contracts`);
    }
    const block = o.head ? await o.head() : undefined;
    if (o.generation) {
      const now = await o.generation(block);
      if (now > (r.generation ?? 0)) {
        throw new Error("the phrase was restored on another device after this record started, so this record no longer signs; restore here to sign again");
      }
    }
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
    return { record: { next: index + 1, base: r.base, contract, ...(r.generation !== undefined ? { generation: r.generation } : {}) }, result: index };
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
  o: { rotation?: boolean; generation?: (blockNumber?: bigint) => Promise<number>; head?: () => Promise<bigint> } = {},
): Promise<{ index: number; signature: Uint8Array }> {
  const index = await reserveIndex(store, contract, chainNext, o);
  return { index, signature: signer.sign(index, message) };
}

type Wallet = WalletClient<Transport, Chain, Account>;

/**
 * Numbers a restore of a backup phrase: sends one transaction from the phrase's restore counter (restoreCounterKey)
 * and returns its nonce. Every restore gets a different number, even when two run at once: the one whose transaction
 * lost its nonce tries the next. The account needs a little ETH for gas.
 */
export async function numberRestore(client: PublicClient, counter: Wallet): Promise<number> {
  return (await numberRestoreAt(client, counter)).number;
}

/**
 * numberRestore, also giving the block that holds the restore's transaction: read the contract's next index for
 * restoreIndex at that block (lockKeyOf or quantumAgentStatus with `blockNumber`), so a node behind it cannot give
 * an index from before the restore.
 */
export async function numberRestoreAt(client: PublicClient, counter: Wallet): Promise<{ number: number; block: bigint }> {
  for (let attempt = 0; attempt < 5; attempt++) {
    const nonce = await client.getTransactionCount({ address: counter.account.address, blockTag: "pending" });
    // Random data, so two restores never send the same transaction.
    const data = keccak256(toHex(`${Date.now()}-${Math.random()}-${nonce}`));
    const hash = await counter.sendTransaction({ to: counter.account.address, value: 0n, data, nonce });
    let replaced = false;
    const receipt = await client.waitForTransactionReceipt({ hash, onReplaced: () => (replaced = true) });
    if (!replaced && receipt.transactionHash === hash && receipt.status === "success") return { number: nonce, block: receipt.blockNumber };
  }
  throw new Error("could not number this restore: the restore counter's transactions keep being replaced");
}

/**
 * Starts the record of a key restored from its phrase: restore number `restoreNumber` (numberRestore) starts
 * HSS_LEAD × (restoreNumber + 1) above the contract's next index, past anything an earlier device or restore may
 * have signed and not yet put on chain. Read `contractNext` after the restore was numbered, not before. The record
 * takes the counter's new nonce as its generation, which retires every record started before this restore. A
 * record already on this device is replaced only when the restore starts at or past everything it handed out.
 */
export async function restoreIndex(store: HssIndexStore, contract: Address, contractNext: number, restoreNumber: number): Promise<number> {
  const base = contractNext + HSS_LEAD * (restoreNumber + 1);
  if (base >= HSS.capacity - HSS.reserved) throw new Error("this key has too few indices left to restore; rotate to a new key");
  await store.update(async (r) => {
    if (r && r.next > base) throw new Error(`this device's record of the key is at ${r.next}, past the restore's start ${base}`);
    if (r?.contract && r.contract.toLowerCase() !== contract.toLowerCase()) throw new Error(`this HSS key signs for ${r.contract}; one key never signs for two contracts`);
    return { record: { next: base, base, contract, generation: restoreNumber + 1 }, result: undefined };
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
 * Every contract that ever held this HSS key, from the quantum lock's RootSet events and the agent factory's and
 * agents' events. Empty means the key was never installed anywhere, so it may be used for a new contract.
 */
export async function hssKeyHolders(client: PublicClient, quantumId: Hex, o: { fromBlock?: bigint; step?: bigint } = {}): Promise<Address[]> {
  const id = quantumId.toLowerCase();
  const latest = await client.getBlockNumber();
  const from = o.fromBlock ?? quantumDeployBlock;
  const holders = new Set<string>();
  const agents: Address[] = [];
  const scan = async (address: Address | Address[], abi: typeof quantumLockAbi | typeof quantumAgentFactoryAbi | typeof quantumAgentAbi, eventName: string) => {
    let step = o.step ?? 500_000n;
    for (let start = from; start <= latest; ) {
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
          if (ev.eventName !== eventName) continue;
          if (eventName === "AgentCreated") agents.push(ev.args.agent as Address);
          if (String(ev.args.quantumId).toLowerCase() === id) holders.add(String(eventName === "RootSet" ? ev.args.account : eventName === "AgentCreated" ? ev.args.agent : log.address).toLowerCase());
        } catch {
          // Other events of the same contract.
        }
      }
      start = end + 1n;
    }
  };
  await scan(mortise.quantumLock, quantumLockAbi, "RootSet");
  await scan(mortise.quantumAgents, quantumAgentFactoryAbi, "AgentCreated");
  // A few agents per query: gateways limit the addresses of one log query.
  for (let i = 0; i < agents.length; i += 10) await scan(agents.slice(i, i + 10), quantumAgentAbi, "KeyRotated");
  return [...holders].map((a) => getAddress(a));
}
