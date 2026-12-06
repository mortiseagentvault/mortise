import { keccak_256 } from "@noble/hashes/sha3";
import { bytesToHex, decodeEventLog, getAbiItem, getAddress, hexToBytes, keccak256, toHex, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { restoreCounterAbi } from "./abis.ts";
import { mortise, restoreCounterDeployBlock } from "./addresses.ts";
import { restoreChainSeed, restoreCounterKey } from "./hss.ts";

/** Values in a phrase's restore chain: the most restores one phrase can number. */
export const RESTORE_CHAIN_LENGTH = 65_536;

const STEP_TAG = keccak_256(new TextEncoder().encode("mortise/restore/step/v1"));

/**
 * Where the restores of one backup phrase are counted. Public: it holds no secret, and anything that checks whether a
 * record still signs needs only this.
 */
export interface RestoreCounter {
  /** The MortiseRestoreCounter contract. */
  counter: Address;
  /** The last value of the phrase's chain: the phrase's id in the contract. */
  anchor: Hex;
  /** The phrase's legacy counter account (restoreCounterKey), whose transactions numbered restores in SDK 0.3. */
  legacy: Address;
  /** A block at or before the contract's deployment, where the search for its first restore of the phrase starts. */
  fromBlock: bigint;
}

/** A phrase's restore chain: its public counter and the values only the phrase's holder can reveal. */
export interface RestoreChain extends RestoreCounter {
  /** The value that numbers restore `count` (1 for the first): the next value down the chain after count - 1. */
  valueFor(count: number): Hex;
}

/**
 * The restore chain of a backup phrase on `chainId`, for the live MortiseRestoreCounter unless `counter` is given.
 * Value 0 is the chain's seed, each next value is the contract's stepHash of the one before, and value
 * RESTORE_CHAIN_LENGTH is the anchor. Restore n reveals value RESTORE_CHAIN_LENGTH - n. Takes about a tenth of a second.
 */
export function restoreChain(phrase: string, o: { chainId: number; counter?: Address; fromBlock?: bigint }): RestoreChain {
  const counter = getAddress(o.counter ?? mortise.restoreCounter);
  const prefix = new Uint8Array(96);
  prefix.set(STEP_TAG, 0);
  prefix.set(hexToBytes(`0x${BigInt(o.chainId).toString(16).padStart(64, "0")}`), 32);
  prefix.set(hexToBytes(counter), 76);
  const values = new Uint8Array((RESTORE_CHAIN_LENGTH + 1) * 32);
  values.set(restoreChainSeed(phrase), 0);
  const buf = new Uint8Array(128);
  buf.set(prefix, 0);
  for (let i = 1; i <= RESTORE_CHAIN_LENGTH; i++) {
    buf.set(values.subarray((i - 1) * 32, i * 32), 96);
    values.set(keccak_256(buf), i * 32);
  }
  const at = (i: number) => bytesToHex(values.subarray(i * 32, (i + 1) * 32));
  return {
    counter,
    anchor: at(RESTORE_CHAIN_LENGTH),
    legacy: privateKeyToAccount(restoreCounterKey(phrase)).address,
    fromBlock: o.fromBlock ?? (counter === getAddress(mortise.restoreCounter) ? restoreCounterDeployBlock : 0n),
    valueFor(count: number) {
      if (!Number.isInteger(count) || count < 1 || count > RESTORE_CHAIN_LENGTH) throw new Error("this phrase has no restore numbers left");
      return at(RESTORE_CHAIN_LENGTH - count);
    },
  };
}

/** The phrase's restore chain on the client's chain, for the live MortiseRestoreCounter. */
export async function restoreChainFor(client: PublicClient, phrase: string): Promise<RestoreChain> {
  return restoreChain(phrase, { chainId: await client.getChainId() });
}

/** The public part of a restore chain, for passing where no value is revealed. */
export function restoreCounterOf(chain: RestoreChain): RestoreCounter {
  return { counter: chain.counter, anchor: chain.anchor, legacy: chain.legacy, fromBlock: chain.fromBlock };
}

const NUMBERED = getAbiItem({ abi: restoreCounterAbi, name: "Numbered" });

/**
 * How many restores of a phrase were numbered at one block: `count` through MortiseRestoreCounter and `legacy`, the
 * legacy account's transaction count (SDK 0.3's numbering). Both are read at a recent block, so any RPC serves them.
 */
export interface RestoreState {
  count: number;
  legacy: number;
}

/** The phrase's restore state at `blockNumber`, or at the latest block. */
export async function restoreState(client: PublicClient, r: RestoreCounter, blockNumber?: bigint): Promise<RestoreState> {
  const block = blockNumber ?? (await client.getBlockNumber({ cacheTime: 0 }));
  const [[count], legacy] = await Promise.all([
    client.readContract({ address: r.counter, abi: restoreCounterAbi, functionName: "counterOf", args: [r.anchor], blockNumber: block }),
    client.getTransactionCount({ address: r.legacy, blockNumber: block }),
  ]);
  return { count: Number(count), legacy };
}

/**
 * What a new key's index record keeps of the phrase's restores (pass it to initIndex), so that any later restore of
 * the phrase retires the record.
 */
export async function restoreStart(client: PublicClient, r: RestoreCounter): Promise<{ generation: number; count: number }> {
  const s = await restoreState(client, r);
  return { generation: s.legacy, count: s.count };
}

/** The block of a phrase's first restore through the contract, and the legacy account's transaction count there. */
interface FirstRestore {
  block: bigint;
  legacyCount: number;
}

// Kept once the first restore's block is safe: from then on it can never change.
const firstRestores = new Map<string, FirstRestore>();
const keyOf = (chainId: number, r: RestoreCounter) => `${chainId}:${r.counter.toLowerCase()}:${r.anchor.toLowerCase()}`;

async function remember(client: PublicClient, r: RestoreCounter, first: FirstRestore): Promise<void> {
  try {
    const safe = await client.getBlock({ blockTag: "safe" });
    if (first.block <= safe.number) firstRestores.set(keyOf(await client.getChainId(), r), first);
  } catch {
    // A node without the safe tag: nothing is kept, and the next read looks again.
  }
}

const NOTHING_SENT = "Nothing was sent";

/**
 * The legacy account's transaction count at `block`, which may be old: an RPC without that state is named as such.
 * `sent` says what was sent before this read.
 */
async function legacyCountAt(client: PublicClient, r: RestoreCounter, block: bigint, sent: string): Promise<number> {
  try {
    return await client.getTransactionCount({ address: r.legacy, blockNumber: block });
  } catch (err) {
    throw Object.assign(
      new Error(
        `numbering a later restore of this phrase reads the state of block ${block}, where its first restore was numbered, and this RPC does not serve it; use an RPC that keeps old state (an archive node, such as Alchemy's). ${sent}`,
      ),
      { cause: err },
    );
  }
}

async function firstRestore(client: PublicClient, r: RestoreCounter, upTo: bigint, sent = NOTHING_SENT): Promise<FirstRestore> {
  const known = firstRestores.get(keyOf(await client.getChainId(), r));
  if (known !== undefined && known.block <= upTo) return known;
  let step = 500_000n;
  for (let start = r.fromBlock; start <= upTo; ) {
    const end = start + step - 1n > upTo ? upTo : start + step - 1n;
    let logs;
    try {
      logs = await client.getLogs({ address: r.counter, event: NUMBERED, args: { anchor: r.anchor }, fromBlock: start, toBlock: end });
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
      continue;
    }
    for (const log of logs) {
      if (log.args.count === 1n && log.blockNumber !== null) {
        const first = { block: log.blockNumber, legacyCount: await legacyCountAt(client, r, log.blockNumber, sent) };
        await remember(client, r, first);
        return first;
      }
    }
    start = end + 1n;
  }
  throw new Error("the restore counter has a count for this phrase but no first restore was found from fromBlock; check fromBlock and the RPC");
}

type Wallet = WalletClient<Transport, Chain, Account>;

/**
 * Retires every record SDK 0.3 keeps of the phrase: one transaction from the phrase's legacy counter account raises the
 * count those records check, so they stop signing. `funder` sends the account the gas it lacks. It moves no funds, and
 * once the phrase has a restore through the contract it changes nothing SDK 0.4 reads.
 */
export async function retireLegacyRecords(client: PublicClient, funder: Wallet, phrase: string): Promise<Hex> {
  const legacy = privateKeyToAccount(restoreCounterKey(phrase));
  const address = legacy.address;
  // Random data, so the transaction never repeats one sent before.
  const data = keccak256(toHex(`mortise legacy retire ${Date.now()} ${Math.random()}`));
  const [estimate, fees, have] = await Promise.all([
    client.estimateGas({ account: address, to: address, value: 0n, data }),
    client.estimateFeesPerGas(),
    client.getBalance({ address }),
  ]);
  // A margin over the estimate, whose L1 part follows the L1 price until the transaction is included.
  const gas = (estimate * 3n) / 2n;
  const need = gas * fees.maxFeePerGas;
  if (have < need) {
    const fund = await funder.sendTransaction({ to: address, value: need - have });
    if ((await client.waitForTransactionReceipt({ hash: fund })).status !== "success") throw new Error(`funding the legacy counter reverted in ${fund}`);
  }
  // Signed by the legacy key, sent through the funder's transport.
  const hash = await funder.sendTransaction({ account: legacy, to: address, value: 0n, data, gas, maxFeePerGas: fees.maxFeePerGas, maxPriorityFeePerGas: fees.maxPriorityFeePerGas });
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error(`the legacy counter's transaction reverted in ${hash}`);
  return hash;
}

/** Refuses, before anything is sent, a sender without the ETH for numberPhraseRestore's three transactions. */
async function assertRestoreFunds(client: PublicClient, sender: Wallet, chain: RestoreChain, count: bigint): Promise<void> {
  const from = sender.account.address;
  // The same size as retireLegacyRecords' data, so the estimate covers the same L1 part.
  const data = keccak256(toHex("mortise legacy retire estimate"));
  const [retireGas, fundGas, numberGas, fees, legacyHave, have] = await Promise.all([
    client.estimateGas({ account: chain.legacy, to: chain.legacy, value: 0n, data }),
    client.estimateGas({ account: from, to: chain.legacy, value: 0n }),
    client.estimateContractGas({ account: sender.account, address: chain.counter, abi: restoreCounterAbi, functionName: "numberRestore", args: [chain.anchor, chain.valueFor(Number(count) + 1)], blockTag: "latest" }),
    client.estimateFeesPerGas(),
    client.getBalance({ address: chain.legacy }),
    client.getBalance({ address: from }),
  ]).catch((err: unknown) => {
    // Such as another restore of the phrase taking the next value meanwhile.
    throw Object.assign(new Error(`could not price the restore's transactions; try again. ${NOTHING_SENT}`), { cause: err });
  });
  // Two retires, each funded to retireLegacyRecords' margin, and the sender's own transactions with the same margin.
  const retires = 2n * ((retireGas * 3n) / 2n) * fees.maxFeePerGas;
  const need = (retires > legacyHave ? retires - legacyHave : 0n) + ((2n * fundGas + numberGas) * 3n * fees.maxFeePerGas) / 2n;
  if (have < need) {
    throw new Error(`${from} holds ${have} wei; numbering a restore takes up to ${need} wei (two transactions retiring SDK 0.3's records and the restore counter's). ${NOTHING_SENT}`);
  }
}

/** A restore numbered through the restore counter: its number, the counter's count after it, and its block. */
export interface NumberedRestore {
  number: number;
  count: number;
  block: bigint;
}

/**
 * Numbers a restore of the phrase through the restore counter, sent by `sender` (any account with a little ETH). The
 * number is the legacy account's count at the phrase's first restore through the contract, plus the restores before
 * this one: above every restore SDK 0.3 numbered, and different for every restore, even when two run at once (the one
 * that loses reads the counter again and reveals the next value). Read the contract's next index for restoreIndex at
 * `block`. Use numberPhraseRestore, which also retires SDK 0.3's records.
 */
export async function numberRestoreWith(client: PublicClient, sender: Wallet, chain: RestoreChain): Promise<NumberedRestore> {
  return numberWith(client, sender, chain, {});
}

/**
 * numberRestoreWith, given what is already known: `known` is the phrase's first restore when the caller has read it,
 * and `sent` says what the caller sent before this call, for the error when the first restore cannot be read.
 */
async function numberWith(client: PublicClient, sender: Wallet, chain: RestoreChain, o: { known?: FirstRestore; sent?: string }): Promise<NumberedRestore> {
  let known = o.known;
  let sent = o.sent;
  for (let attempt = 0; attempt < 5; attempt++) {
    const [count] = await client.readContract({ address: chain.counter, abi: restoreCounterAbi, functionName: "counterOf", args: [chain.anchor], blockTag: "latest" });
    // A later restore needs the first one's legacy count: read once, before this restore is sent, so an RPC without
    // old state costs nothing and the number never needs a read after the restore is spent.
    let first: FirstRestore | undefined;
    if (count > 0n) first = known ??= await firstRestore(client, chain, await client.getBlockNumber({ cacheTime: 0 }), sent);
    const value = chain.valueFor(Number(count) + 1);
    let hash: Hex;
    try {
      const { request } = await client.simulateContract({ account: sender.account, address: chain.counter, abi: restoreCounterAbi, functionName: "numberRestore", args: [chain.anchor, value] });
      // Gas from the latest block, where the count was read: a node that estimates on pending transactions would
      // refuse a value another restore has only sent, and this restore would stop instead of racing it on chain.
      // The margin covers the L1 part, which follows the L1 price until the transaction is included.
      const gas = await client.estimateContractGas({ account: sender.account, address: chain.counter, abi: restoreCounterAbi, functionName: "numberRestore", args: [chain.anchor, value], blockTag: "latest" });
      hash = await sender.writeContract({ ...request, gas: (gas * 3n) / 2n });
    } catch (err) {
      // Refused because another restore took this value first: the count moved, so read it again.
      const [now] = await client.readContract({ address: chain.counter, abi: restoreCounterAbi, functionName: "counterOf", args: [chain.anchor], blockTag: "latest" });
      if (now > count) continue;
      throw sent ? Object.assign(new Error(`${sent}. Then numbering stopped: ${err instanceof Error ? err.message.split("\n")[0] : String(err)}`), { cause: err }) : err;
    }
    const receipt = await client.waitForTransactionReceipt({ hash });
    if (receipt.status !== "success") {
      sent = `${o.sent ? `${o.sent}. ` : ""}This restore's transaction ${hash} reverted, and no restore was numbered`;
      continue;
    }
    for (const log of receipt.logs) {
      if (log.address.toLowerCase() !== chain.counter.toLowerCase()) continue;
      const ev = decodeEventLog({ abi: restoreCounterAbi, data: log.data, topics: log.topics });
      if (ev.eventName !== "Numbered" || ev.args.anchor.toLowerCase() !== chain.anchor.toLowerCase()) continue;
      const n = Number(ev.args.count);
      // The contract takes a value only as the next one down the chain, so the count is always the one read above.
      if (n !== Number(count) + 1) throw new Error(`the restore counter numbered count ${n} for value ${Number(count) + 1} in ${hash}`);
      if (n === 1) {
        // A recent block, which any RPC serves.
        first = { block: receipt.blockNumber, legacyCount: await client.getTransactionCount({ address: chain.legacy, blockNumber: receipt.blockNumber }) };
        await remember(client, chain, first);
      }
      return { number: first!.legacyCount + n - 1, count: n, block: receipt.blockNumber };
    }
    throw new Error("the restore counter accepted the value but logged no restore");
  }
  throw new Error(`could not number this restore: other restores of this phrase keep taking each value first${sent ? `. ${sent}` : ""}`);
}

/**
 * Numbers a restore of the phrase: retires SDK 0.3's records of it (retireLegacyRecords), numbers the restore through
 * the restore counter (numberRestoreWith), then retires SDK 0.3's records once more, for an outdated device that
 * restored in between. `sender` pays all three. Start the restored record with
 * restoreIndex(store, contract, the contract's next index at `block`, `number`, `count`). `retiredAfter` is undefined
 * when the last transaction failed: the restore stands, and an outdated SDK 0.3 device that restored meanwhile may
 * still sign. `counter` and `fromBlock` are for another MortiseRestoreCounter than the live one, as restoreChain takes
 * them.
 */
export async function numberPhraseRestore(
  client: PublicClient,
  sender: Wallet,
  phrase: string,
  o: { counter?: Address; fromBlock?: bigint } = {},
): Promise<NumberedRestore & { chain: RestoreChain; retiredAfter: Hex | undefined }> {
  const chain = restoreChain(phrase, { chainId: await client.getChainId(), ...o });
  // Before anything is sent: a later restore reads the first restore's legacy count, which needs that block's state.
  const [count] = await client.readContract({ address: chain.counter, abi: restoreCounterAbi, functionName: "counterOf", args: [chain.anchor], blockTag: "latest" });
  const known = count > 0n ? await firstRestore(client, chain, await client.getBlockNumber({ cacheTime: 0 })) : undefined;
  // The sender pays for all three before the first is sent: a run that stopped after retiring SDK 0.3's records would
  // leave them unable to sign with no restore made.
  await assertRestoreFunds(client, sender, chain, count);
  await retireLegacyRecords(client, sender, phrase);
  const numbered = await numberWith(client, sender, chain, { known, sent: "The transaction retiring SDK 0.3's records was sent, but no restore was numbered" });
  const retiredAfter = await retireLegacyRecords(client, sender, phrase).catch(() => undefined);
  return { ...numbered, chain, retiredAfter };
}
