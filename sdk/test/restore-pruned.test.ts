// Restores on a node that keeps only recent state, as public RPCs do: a local anvil chain with pruned history and the
// real MortiseRestoreCounter build. Signing never needs old state; numbering a later restore reads one old block and,
// on such a node, refuses before anything is sent.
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

const dir = mkdtempSync(join(tmpdir(), "mortise-restore-pruned-"));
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
  const port = 9000 + Math.floor(Math.random() * 300);
  anvil = spawn("anvil", ["--port", String(port), "--chain-id", "4663", "--accounts", "1", "--prune-history", "5"], { stdio: ["ignore", "pipe", "pipe"] });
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

test("on a node without old state a restored record keeps signing, and a later restore refuses before sending", async () => {
  const phrase = generateQuantumPhrase();
  const chain = chainOf(phrase);
  const ref = restoreCounterOf(chain);
  await testClient.setBalance({ address: chain.legacy, value: parseEther("1") });
  await legacyRestore(restoreCounterKey(phrase));
  const r = await numberPhraseRestore(client, walletOf(1), phrase, { counter, fromBlock: deployBlock });
  assert.deepEqual([r.number, r.count], [2, 1]);
  const store = fileIndexStore(join(dir, "pruned"), "0x000000000000000000000000000000f1");
  assert.equal(await restoreIndex(store, someContract, 0, r.number, r.count), 3 * HSS_LEAD);
  await testClient.mine({ blocks: 12 });
  // The node no longer serves the state of the restore's block.
  await assert.rejects(client.getTransactionCount({ address: chain.legacy, blockNumber: r.block }));
  // Signing reads only the latest block.
  const restores = (b?: bigint) => restoreState(client, ref, b);
  const head = async () => client.getBlockNumber({ cacheTime: 0 });
  assert.equal(await reserveIndex(store, someContract, async () => 0, { restores, head }), 3 * HSS_LEAD);
  assert.equal(await reserveIndex(store, someContract, async () => 0, { restores, head }), 3 * HSS_LEAD + 1);
  // A later restore needs the first one's legacy count: refused, naming the RPC, with nothing sent.
  const sent = await client.getTransactionCount({ address: senders[2]!.address });
  const legacySent = await client.getTransactionCount({ address: chain.legacy });
  await assert.rejects(numberPhraseRestore(client, walletOf(2), phrase, { counter, fromBlock: deployBlock }), /archive node.*Nothing was sent/);
  assert.equal(await client.getTransactionCount({ address: senders[2]!.address }), sent);
  assert.equal(await client.getTransactionCount({ address: chain.legacy }), legacySent);
  assert.equal((await restoreState(client, ref)).count, 1);
  // A new key of the same phrase starts its record from recent state alone.
  const fresh = fileIndexStore(join(dir, "pruned"), "0x000000000000000000000000000000f2");
  await initIndex(fresh, { contract: someContract, ...(await restoreStart(client, ref)) });
  assert.equal(await reserveIndex(fresh, someContract, async () => 0, { restores, head }), 0);
});
