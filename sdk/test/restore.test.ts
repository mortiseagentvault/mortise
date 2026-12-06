// Restore numbering through MortiseRestoreCounter, and the move from the legacy counter account. Runs on a local
// anvil chain (no fork): the counter contract is the real build, and every number comes from real transactions.
import { test, after, before } from "node:test";
import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createPublicClient, createTestClient, createWalletClient, http, parseEther, type Address, type Hex, type HttpTransport, type PublicClient, type TestClient } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  HSS_LEAD,
  generateQuantumPhrase,
  initIndex,
  numberPhraseRestore,
  numberRestoreWith,
  retireLegacyRecords,
  reserveIndex,
  restoreChain,
  restoreCounterKey,
  restoreCounterOf,
  restoreCounterAbi,
  restoreStart,
  restoreState,
  restoreIndex,
  robinhood,
  RESTORE_CHAIN_LENGTH,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";

const dir = mkdtempSync(join(tmpdir(), "mortise-restore-"));
const someContract: Address = "0x00000000000000000000000000000000000000aa";
let anvil: ChildProcess;
let client: PublicClient;
let testClient: TestClient<"anvil">;
let transport: HttpTransport;
let counter: Address;
let deployBlock: bigint;
const senders = Array.from({ length: 3 }, () => privateKeyToAccount(generatePrivateKey()));

const wallet = (key: Hex) => createWalletClient({ account: privateKeyToAccount(key), chain: robinhood, transport });
const walletOf = (i: number) => createWalletClient({ account: senders[i]!, chain: robinhood, transport });

before(async () => {
  const port = 9600 + Math.floor(Math.random() * 300);
  // A block every second, so transactions sent together can land in one block and race.
  anvil = spawn("anvil", ["--port", String(port), "--chain-id", "4663", "--block-time", "1", "--accounts", "1"], { stdio: ["ignore", "pipe", "pipe"] });
  await new Promise<void>((resolve, reject) => {
    let log = "";
    const timer = setTimeout(() => reject(new Error(`anvil did not start: ${log}`)), 30_000);
    anvil.stdout?.on("data", (b: Buffer) => {
      log += b.toString();
      if (log.includes("Listening on")) {
        clearTimeout(timer);
        resolve();
      }
    });
  });
  transport = http(`http://127.0.0.1:${port}`);
  client = createPublicClient({ chain: robinhood, transport }) as PublicClient;
  testClient = createTestClient({ chain: robinhood, mode: "anvil", transport }) as TestClient<"anvil">;
  for (const a of senders) await testClient.setBalance({ address: a.address, value: parseEther("10") });
  const artifact = JSON.parse(readFileSync(new URL("../../out/MortiseRestoreCounter.sol/MortiseRestoreCounter.json", import.meta.url), "utf8"));
  const hash = await walletOf(0).deployContract({ abi: restoreCounterAbi, bytecode: artifact.bytecode.object as Hex, account: senders[0]!, chain: robinhood });
  const receipt = await client.waitForTransactionReceipt({ hash });
  counter = receipt.contractAddress!;
  deployBlock = receipt.blockNumber;
});

after(() => anvil?.kill("SIGTERM"));

const chainOf = (phrase: string) => restoreChain(phrase, { counter, chainId: 4663, fromBlock: deployBlock });

/** SDK 0.3's numbering, as an outdated device still does it: one transaction from the legacy account, its nonce. */
async function legacyRestore(key: Hex): Promise<{ number: number; block: bigint }> {
  const w = wallet(key);
  const nonce = await client.getTransactionCount({ address: w.account.address, blockTag: "pending" });
  const hash = await w.sendTransaction({ to: w.account.address, value: 0n, nonce });
  return { number: nonce, block: (await client.waitForTransactionReceipt({ hash })).blockNumber };
}

/** SDK 0.3's generation: the legacy account's transaction count. */
const legacyGeneration = (address: Address) => async (b?: bigint) => client.getTransactionCount(b === undefined ? { address } : { address, blockNumber: b });

test("the SDK's chain is the contract's chain", async () => {
  const phrase = generateQuantumPhrase();
  const started = Date.now();
  const chain = chainOf(phrase);
  const took = Date.now() - started;
  assert.ok(took < 5_000, `building the chain took ${took} ms`);
  const step = (v: Hex) => client.readContract({ address: counter, abi: restoreCounterAbi, functionName: "stepHash", args: [v] });
  assert.equal(await step(chain.valueFor(1)), chain.anchor);
  assert.equal(await step(chain.valueFor(2)), chain.valueFor(1));
  assert.equal(await step(chain.valueFor(RESTORE_CHAIN_LENGTH)), chain.valueFor(RESTORE_CHAIN_LENGTH - 1));
  assert.throws(() => chain.valueFor(0), /no restore numbers left/);
  assert.throws(() => chain.valueFor(RESTORE_CHAIN_LENGTH + 1), /no restore numbers left/);
  // Fixed for good: the same phrase always gives the same chain, and its legacy account is the 0.3 one.
  assert.equal(chainOf(phrase).anchor, chain.anchor);
  assert.equal(chain.legacy, privateKeyToAccount(restoreCounterKey(phrase)).address);
});

test("a phrase never restored numbers its first restore 0, from any funded account, at little gas", async () => {
  const chain = chainOf(generateQuantumPhrase());
  const ref = restoreCounterOf(chain);
  assert.deepEqual(await restoreState(client, ref), { count: 0, legacy: 0 });
  const first = await numberRestoreWith(client, walletOf(1), chain);
  assert.deepEqual([first.number, first.count], [0, 1]);
  assert.deepEqual(await restoreState(client, ref, first.block), { count: 1, legacy: 0 });
  const second = await numberRestoreWith(client, walletOf(2), chain);
  assert.deepEqual([second.number, second.count], [1, 2]);
  assert.deepEqual(await restoreState(client, ref), { count: 2, legacy: 0 });
  // Gas of the real transactions.
  const logs = await client.getContractEvents({ address: counter, abi: restoreCounterAbi, eventName: "Numbered", args: { anchor: chain.anchor }, fromBlock: 0n });
  const gas = await Promise.all(logs.map(async (l) => (await client.getTransactionReceipt({ hash: l.transactionHash! })).gasUsed));
  console.log(`restore gas: first ${gas[0]}, later ${gas[1]}`);
  assert.ok(gas[0]! < 75_000n && gas[1]! < 45_000n);
});

test("moving from the legacy account: numbers keep rising, older records retire, the legacy account stops counting", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  const ref = restoreCounterOf(chain);
  const legacyKey = restoreCounterKey(phrase);
  await testClient.setBalance({ address: chain.legacy, value: parseEther("1") });
  // SDK 0.3: two restores numbered by the legacy account's transactions.
  const old0 = await legacyRestore(legacyKey);
  const old1 = await legacyRestore(legacyKey);
  assert.deepEqual([old0.number, old1.number], [0, 1]);
  // The device restored by old1 keeps a record of generation 2, as SDK 0.3 wrote it; both rules let it sign.
  const deviceA = fileIndexStore(join(dir, "a"), "0x000000000000000000000000000000a1");
  await initIndex(deviceA, { contract: someContract, generation: 2 });
  assert.equal(await legacyGeneration(chain.legacy)(), 2);
  assert.deepEqual(await restoreState(client, ref), { count: 0, legacy: 2 });
  const restores = (b?: bigint) => restoreState(client, ref, b);
  assert.equal(await reserveIndex(deviceA, someContract, async () => 0, { restores }), 0);

  // SDK 0.4: the first restore through the contract gets number 2, above both legacy numbers.
  const moved = await numberRestoreWith(client, walletOf(0), chain);
  assert.deepEqual([moved.number, moved.count], [2, 1]);
  // Device A's record retires, and the restored device starts past every earlier restore's range.
  await assert.rejects(reserveIndex(deviceA, someContract, async () => 0, { restores }), /restored after this record started/);
  const deviceB = fileIndexStore(join(dir, "b"), "0x000000000000000000000000000000b1");
  assert.equal(await restoreIndex(deviceB, someContract, 0, moved.number, moved.count), 3 * HSS_LEAD);
  assert.equal(await reserveIndex(deviceB, someContract, async () => 0, { restores }), 3 * HSS_LEAD);
  // A new key of the same phrase started now keeps the count too.
  const deviceC = fileIndexStore(join(dir, "c"), "0x000000000000000000000000000000c3");
  await initIndex(deviceC, { contract: someContract, ...(await restoreStart(client, ref)) });
  assert.equal(await reserveIndex(deviceC, someContract, async () => 0, { restores }), 0);

  // Whoever holds the legacy key (a stolen key, or one recovered from its public key) now changes nothing.
  for (let i = 0; i < 3; i++) {
    const h = await wallet(legacyKey).sendTransaction({ to: chain.legacy, value: 0n });
    await client.waitForTransactionReceipt({ hash: h });
  }
  assert.equal(await legacyGeneration(chain.legacy)(), 5);
  assert.equal(await reserveIndex(deviceB, someContract, async () => 0, { restores }), 3 * HSS_LEAD + 1);
  assert.equal(await reserveIndex(deviceC, someContract, async () => 0, { restores }), 1);

  // The next restore retires both, and its number is the first restore's legacy count plus one.
  const next = await numberRestoreWith(client, walletOf(1), chain);
  assert.deepEqual([next.number, next.count], [3, 2]);
  await assert.rejects(reserveIndex(deviceB, someContract, async () => 0, { restores }), /restored after this record started/);
  await assert.rejects(reserveIndex(deviceC, someContract, async () => 0, { restores }), /restored after this record started/);

  // From the counter's deployment on, the count never fell and rose by at most one per restore, block by block.
  const head = await client.getBlockNumber();
  let last = 0;
  for (let b = deployBlock; b <= head; b++) {
    const g = (await restoreState(client, ref, b)).count;
    assert.ok(g === last || g === last + 1, `the count went from ${last} to ${g} at block ${b}`);
    last = g;
  }
  assert.equal(last, 2);
});

test("restores numbered at once get different numbers: the one that loses reveals the next value", async () => {
  const chain = chainOf(generateQuantumPhrase());
  const ref = restoreCounterOf(chain);
  const sent = async () => (await client.getTransactionCount({ address: senders[1]!.address })) + (await client.getTransactionCount({ address: senders[2]!.address }));
  const sentBefore = await sent();
  // Both reveal before the next block: mining waits until both transactions are pending.
  await testClient.setIntervalMining({ interval: 0 });
  const pending = async () => (await client.getBlock({ blockTag: "pending" })).transactions.length;
  const runs = [numberRestoreWith(client, walletOf(1), chain), numberRestoreWith(client, walletOf(2), chain)];
  try {
    for (let i = 0; i < 600 && (await pending()) < 2; i++) await new Promise((r) => setTimeout(r, 50));
    assert.equal(await pending(), 2, "both restores should be sent before the block");
    await testClient.mine({ blocks: 1 });
  } finally {
    await testClient.setIntervalMining({ interval: 1 });
    await Promise.allSettled(runs);
  }
  const results = await Promise.all(runs);
  const numbers = results.map((r) => r.number).sort();
  assert.deepEqual(numbers, [0, 1]);
  // They raced: both revealed the first value in one block, one lost on chain and revealed the second value next.
  assert.equal((await sent()) - sentBefore, 3);
  assert.notEqual(results[0]!.block, results[1]!.block);
  assert.equal((await restoreState(client, ref)).count, 2);
  // Their records start in separate ranges, and only the later one signs.
  const stores = results.map((_, i) => fileIndexStore(join(dir, `race-${i}`), "0x000000000000000000000000000000c1"));
  const bases = await Promise.all(results.map((r, i) => restoreIndex(stores[i]!, someContract, 0, r.number, r.count)));
  assert.equal(Math.abs(bases[0]! - bases[1]!), HSS_LEAD);
  const restores = (b?: bigint) => restoreState(client, ref, b);
  const later = results[0]!.count > results[1]!.count ? 0 : 1;
  assert.equal(await reserveIndex(stores[later]!, someContract, async () => 0, { restores }), bases[later]);
  await assert.rejects(reserveIndex(stores[1 - later]!, someContract, async () => 0, { restores }), /restored after this record started/);
});

test("a legacy restore in the same block as the first contract restore still gives distinct, agreed numbers", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  const ref = restoreCounterOf(chain);
  await testClient.setBalance({ address: chain.legacy, value: parseEther("1") });
  // An outdated device's legacy restore and a 0.4 restore, both in one block, the legacy one first.
  await testClient.setIntervalMining({ interval: 0 });
  const pending = async () => (await client.getBlock({ blockTag: "pending" })).transactions.length;
  const before = await pending();
  const legacyRun = legacyRestore(restoreCounterKey(phrase));
  let movedRun: ReturnType<typeof numberRestoreWith> | undefined;
  try {
    for (let i = 0; i < 600 && (await pending()) === before; i++) await new Promise((r) => setTimeout(r, 50));
    assert.equal(await pending(), before + 1, "the legacy restore should be sent first");
    movedRun = numberRestoreWith(client, walletOf(0), chain);
    for (let i = 0; i < 600 && (await pending()) < before + 2; i++) await new Promise((r) => setTimeout(r, 50));
    assert.equal(await pending(), before + 2, "both restores should be sent before the block");
    await testClient.mine({ blocks: 1 });
  } finally {
    await testClient.setIntervalMining({ interval: 1 });
    await Promise.allSettled([legacyRun, movedRun]);
  }
  const [legacy, moved] = await Promise.all([legacyRun, movedRun!]);
  assert.equal(legacy.block, moved.block);
  assert.equal(legacy.number, 0);
  // The legacy transaction is counted in the block of the first contract restore, so the contract restore is above it.
  assert.equal(moved.number, 1);
  assert.deepEqual(await restoreState(client, ref), { count: 1, legacy: 1 });
});

test("a 0.4 restore retires SDK 0.3's records before and after it, and numbers above every legacy restore", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  const ref = restoreCounterOf(chain);
  await testClient.setBalance({ address: chain.legacy, value: parseEther("1") });
  // Three restores by SDK 0.3; the last device keeps a record of generation 3 and checks the legacy count.
  for (let i = 0; i < 3; i++) await legacyRestore(restoreCounterKey(phrase));
  const old = fileIndexStore(join(dir, "old"), "0x000000000000000000000000000000d1");
  await initIndex(old, { contract: someContract, generation: 3 });
  const oldRule = { generation: legacyGeneration(chain.legacy) };
  assert.equal(await reserveIndex(old, someContract, async () => 0, oldRule), 0);
  // The legacy account holds nothing: the sender pays for all three transactions.
  await testClient.setBalance({ address: chain.legacy, value: 0n });
  const spentBefore = await client.getBalance({ address: senders[1]!.address });
  const r = await numberPhraseRestore(client, walletOf(1), phrase, { counter, fromBlock: deployBlock });
  assert.equal(r.chain.anchor, chain.anchor);
  assert.ok(r.retiredAfter);
  assert.ok((await client.getBalance({ address: senders[1]!.address })) < spentBefore);
  // Legacy numbers 0, 1, 2; the retiring transaction 3 is counted before the contract restore, which is 4; one more after.
  assert.deepEqual([r.number, r.count], [4, 1]);
  assert.equal(await legacyGeneration(chain.legacy)(), 5);
  assert.deepEqual(await restoreState(client, ref), { count: 1, legacy: 5 });
  // SDK 0.3's record no longer signs, whichever rule checks it.
  const restores = (b?: bigint) => restoreState(client, ref, b);
  await assert.rejects(reserveIndex(old, someContract, async () => 0, oldRule), /restored after this record started/);
  await assert.rejects(reserveIndex(old, someContract, async () => 0, { restores }), /restored after this record started/);
  const restored = fileIndexStore(join(dir, "restored"), "0x000000000000000000000000000000d2");
  await restoreIndex(restored, someContract, 0, r.number, r.count);
  // A later 0.4 restore retires again (the legacy count rises) but its number follows the contract's count alone.
  const again = await numberPhraseRestore(client, walletOf(2), phrase, { counter, fromBlock: deployBlock });
  assert.deepEqual([again.number, again.count], [5, 2]);
  assert.equal(await legacyGeneration(chain.legacy)(), 7);
  await assert.rejects(reserveIndex(restored, someContract, async () => 0, { restores }), /restored after this record started/);
});

test("a restore refuses before sending when the sender cannot pay for all three of its transactions", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  const poorKey = generatePrivateKey();
  const poor = privateKeyToAccount(poorKey).address;
  await testClient.setBalance({ address: poor, value: 1000n });
  await assert.rejects(numberPhraseRestore(client, wallet(poorKey), phrase, { counter, fromBlock: deployBlock }), /holds 1000 wei.*Nothing was sent/);
  assert.equal(await client.getTransactionCount({ address: poor }), 0);
  assert.deepEqual(await restoreState(client, restoreCounterOf(chain)), { count: 0, legacy: 0 });
});

test("a later restore is numbered from the logs by a device that never saw the first, and refuses before sending without them", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  await testClient.setBalance({ address: chain.legacy, value: parseEther("1") });
  await legacyRestore(restoreCounterKey(phrase));
  await legacyRestore(restoreCounterKey(phrase));
  const first = await numberRestoreWith(client, walletOf(0), chain);
  assert.equal(first.number, 2);
  // Another device's chain object, built from the phrase, with fromBlock at the deployment and at block 0.
  for (const fromBlock of [deployBlock, 0n]) {
    const other = restoreChain(phrase, { counter, chainId: 4663, fromBlock });
    const n = await numberRestoreWith(client, walletOf(1), other);
    assert.equal(n.number, 2 + n.count - 1);
  }
  // A fromBlock past the first restore cannot find it: refused before anything is sent.
  const freshPhrase = generateQuantumPhrase();
  const fresh = chainOf(freshPhrase);
  const freshFirst = await numberRestoreWith(client, walletOf(0), fresh);
  await testClient.mine({ blocks: 1 });
  const late = restoreChain(freshPhrase, { counter, chainId: 4663, fromBlock: freshFirst.block + 1n });
  const sentBefore = await client.getTransactionCount({ address: senders[2]!.address });
  await assert.rejects(numberRestoreWith(client, walletOf(2), late), /no first restore was found/);
  assert.equal(await client.getTransactionCount({ address: senders[2]!.address }), sentBefore);
  assert.equal((await restoreState(client, restoreCounterOf(fresh))).count, 1);
});
