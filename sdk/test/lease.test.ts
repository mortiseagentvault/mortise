// Agent lease chains, agentCalls and the hex quantum key against the built MortiseAgentLeaseFactoryV2 on a local anvil chain (no fork). The renewal and kill
// hashes, the addresses and every renewal come from the real contracts. The Gate is a stand-in that answers every read
// with zero (no agent, not paused): renewals and kills never call it, and acting through the real Gate is covered by the
// fork tests and the live test.
import { test, after, before } from "node:test";
import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { readFileSync } from "node:fs";
import { createPublicClient, createTestClient, createWalletClient, http, parseEther, type Address, type Hex, type HttpTransport, type PublicClient, type TestClient } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  DEFAULT_AGENT_DAYS,
  ETH,
  LEASE_CHAIN_SPAN,
  NEVER,
  agentCalls,
  agentLeaseV2Abi,
  agentLeaseFactoryV2Abi,
  checkLease,
  generateLeaseSecret,
  gate,
  generateQuantumPhrase,
  hssKeyFromPhrase,
  isMortiseLease,
  killLease,
  leaseChain,
  leaseEnd,
  leaseLinks,
  leaseSecretFromPhrase,
  leaseSetup,
  leaseStatus,
  mortise,
  mortiseErrorName,
  nextLeaseNumber,
  quantumHexFromPhrase,
  quantumPhraseFromHex,
  quantumPhraseOf,
  renewLease,
  robinhood,
  simulateActions,
  type LeaseChain,
  type LeaseTerms,
} from "@mortiseagentvault/sdk";

const STAND_IN_GATE: Address = "0x00000000000000000000000000000000000000a1";
const vault: Address = "0x00000000000000000000000000000000000000b2";
let anvil: ChildProcess;
let client: PublicClient;
let testClient: TestClient<"anvil">;
let transport: HttpTransport;
let factory: Address;
const accounts = Array.from({ length: 3 }, () => privateKeyToAccount(generatePrivateKey()));
const walletOf = (i: number) => createWalletClient({ account: accounts[i]!, chain: robinhood, transport });
const operator = accounts[2]!;

before(async () => {
  const port = 9300 + Math.floor(Math.random() * 300);
  anvil = spawn("anvil", ["--port", String(port), "--chain-id", "4663", "--accounts", "1"], { stdio: ["ignore", "pipe", "pipe"] });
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
  for (const a of accounts) await testClient.setBalance({ address: a.address, value: parseEther("10") });
  // PUSH1 32, PUSH1 0, RETURN: 32 zero bytes for any call.
  await testClient.setCode({ address: STAND_IN_GATE, bytecode: "0x60206000f3" });
  const artifact = JSON.parse(readFileSync(new URL("../../out/MortiseAgentLeaseV2.sol/MortiseAgentLeaseFactoryV2.json", import.meta.url), "utf8"));
  const hash = await walletOf(0).deployContract({ abi: agentLeaseFactoryV2Abi, bytecode: artifact.bytecode.object as Hex, args: [STAND_IN_GATE], account: accounts[0]!, chain: robinhood });
  factory = (await client.waitForTransactionReceipt({ hash })).contractAddress!;
});

after(() => anvil?.kill("SIGTERM"));

const terms = (o: Partial<LeaseTerms> = {}): LeaseTerms => ({ vault, operator: operator.address, number: 1n, step: 3600n, maxAhead: 4n * 3600n, kill: true, ...o });
const chainOf = (secret: Hex, t: LeaseTerms) => leaseChain(secret, t, { chainId: 4663, factory, gate: STAND_IN_GATE });

/** Creates the lease from the setup's create call (the vault would make it in its root operation; anyone may). */
async function create(c: LeaseChain): Promise<Address> {
  const { lease, calls } = await leaseSetup(client, c, 10n ** 12n, { fromBlock: 0n });
  const hash = await walletOf(0).sendTransaction({ to: calls[0]!.to, data: calls[0]!.data });
  assert.equal((await client.waitForTransactionReceipt({ hash })).status, "success");
  return lease;
}

test("the SDK's chain is the contract's: terms, kill hash, address and every renewal hash", async () => {
  const secret = generateLeaseSecret();
  const started = Date.now();
  const c = chainOf(secret, terms());
  assert.ok(Date.now() - started < 5_000, "building the chain took too long");
  assert.equal(c.length, Number(LEASE_CHAIN_SPAN / 3600n));
  const lease = await create(c);
  await checkLease(client, lease, c);
  assert.equal(await isMortiseLease(client, lease, { factory, fromBlock: 0n }), true);
  assert.equal(await isMortiseLease(client, vault, { factory, fromBlock: 0n }), false);
  const renewHash = (x: Hex) => client.readContract({ address: lease, abi: agentLeaseV2Abi, functionName: "renewHash", args: [x] });
  const [first, second] = c.links(c.anchor, 2);
  assert.equal(await renewHash(first!), c.anchor);
  assert.equal(await renewHash(second!), first);
  const killHash = await client.readContract({ address: lease, abi: agentLeaseV2Abi, functionName: "killHash", args: [c.killValue!] });
  assert.equal(killHash, c.killHash);
  // Fixed for good: the same secret and terms always give the same lease, and a phrase gives the same secret.
  assert.equal(chainOf(secret, terms()).anchor, c.anchor);
  const phrase = generateQuantumPhrase();
  assert.equal(leaseSecretFromPhrase(phrase), leaseSecretFromPhrase(phrase));
});

test("any change of terms gives a chain of its own, and a value of one lease never renews another", async () => {
  const secret = generateLeaseSecret();
  const base = chainOf(secret, terms({ number: 2n }));
  const variants = [
    chainOf(secret, terms({ number: 3n })),
    chainOf(secret, terms({ number: 2n, step: 7200n })),
    chainOf(secret, terms({ number: 2n, maxAhead: 5n * 3600n })),
    chainOf(secret, terms({ number: 2n, kill: false })),
    chainOf(secret, terms({ number: 2n, operator: accounts[1]!.address })),
    leaseChain(secret, terms({ number: 2n }), { chainId: 1, factory, gate: STAND_IN_GATE }),
    chainOf(generateLeaseSecret(), terms({ number: 2n })),
  ];
  const anchors = new Set([base.anchor, ...variants.map((v) => v.anchor)]);
  assert.equal(anchors.size, variants.length + 1);
  const lease = await create(base);
  const other = await create(variants[0]!);
  // The other lease's first value is refused here, and a tip from another chain is never taken for this one.
  await assert.rejects(
    client.simulateContract({ account: accounts[0]!, address: lease, abi: agentLeaseV2Abi, functionName: "renew", args: [variants[0]!.links(variants[0]!.anchor, 1)] }),
    (e) => mortiseErrorName(e) === "BadLink",
  );
  assert.throws(() => base.links(variants[0]!.anchor, 1), /not on this chain/);
  await assert.rejects(leaseLinks(client, other, base, 1), /other terms/);
});

test("a lease starts expired, runs one step per value revealed, never past maxAhead, and only for its operator", async () => {
  const c = chainOf(generateLeaseSecret(), terms({ number: 4n }));
  const lease = await create(c);
  const wrap = [{ adapter: vault, data: "0x" as Hex }];
  await assert.rejects(simulateActions(client, operator.address, vault, wrap, lease), (e) => mortiseErrorName(e) === "LeaseExpired");
  let s = await leaseStatus(client, lease, c);
  assert.equal(s.live, false);
  assert.equal(s.renewalsLeft, c.length);
  // Anyone may send the values: here not the owner, not the operator.
  const one = await renewLease(client, walletOf(1), lease, await leaseLinks(client, lease, c, 1));
  const at = (await client.getBlock()).timestamp;
  assert.equal(one.leaseUntil, at + 3600n);
  s = await leaseStatus(client, lease, c);
  assert.equal(s.live, true);
  assert.equal(s.renewalsLeft, c.length - 1);
  assert.equal(s.named, false);
  assert.equal(s.canAct, false);
  // Made by a factory that is not one of Mortise's live ones.
  assert.equal(s.version, undefined);
  // Live, but the Gate does not name it: a V2 lease refuses to trigger a module before the Gate is asked.
  await assert.rejects(
    client.simulateContract({ account: operator.address, address: lease, abi: agentLeaseV2Abi, functionName: "trigger", args: [vault] }),
    (e) => mortiseErrorName(e) === "NotAgent",
  );
  await assert.rejects(simulateActions(client, accounts[1]!.address, vault, wrap, lease), (e) => mortiseErrorName(e) === "NotOperator");
  // Ten more values add at most maxAhead from now; all ten are used up.
  const ten = await renewLease(client, walletOf(1), lease, await leaseLinks(client, lease, c, 10));
  assert.equal(ten.leaseUntil, (await client.getBlock()).timestamp + 4n * 3600n);
  assert.equal((await leaseStatus(client, lease, c)).renewalsLeft, c.length - 11);
  // Values sent twice are skipped: a stale renewal changes nothing and reverts nothing.
  const stale = c.links(c.anchor, 11);
  const again = await renewLease(client, walletOf(0), lease, stale);
  assert.equal(again.leaseUntil, ten.leaseUntil);
  // When the owner stops renewing, the lease stops by itself.
  await testClient.increaseTime({ seconds: 4 * 3600 });
  await testClient.mine({ blocks: 1 });
  assert.equal((await leaseStatus(client, lease, c)).live, false);
  await assert.rejects(simulateActions(client, operator.address, vault, wrap, lease), (e) => mortiseErrorName(e) === "LeaseExpired");
});

test("the kill value ends the lease for good, from any account; a lease without one refuses to be killed", async () => {
  const c = chainOf(generateLeaseSecret(), terms({ number: 5n }));
  const lease = await create(c);
  await renewLease(client, walletOf(0), lease, await leaseLinks(client, lease, c, 2));
  await killLease(client, walletOf(1), lease, c);
  const s = await leaseStatus(client, lease, c);
  assert.equal(s.ended, true);
  assert.equal(s.live, false);
  await assert.rejects(renewLease(client, walletOf(0), lease, c.links(s.tip, 1)), (e) => mortiseErrorName(e) === "LeaseEnded");
  const quiet = chainOf(generateLeaseSecret(), terms({ number: 6n, kill: false }));
  assert.equal(quiet.killValue, undefined);
  await assert.rejects(killLease(client, walletOf(0), await create(quiet), quiet), /no kill value/);
  // The vault's own end() call is only the vault's.
  const end = leaseEnd(lease);
  assert.equal(end.to, lease);
  await assert.rejects(client.call({ account: accounts[0]!, to: end.to, data: end.data }), (e) => mortiseErrorName(e) === "NotVault");
});

test("lease numbers: the next one is the lowest free number, a taken one is refused, and so is an ended lease", async () => {
  const ownOperator = privateKeyToAccount(generatePrivateKey()).address;
  const at = (n: bigint, o: Partial<LeaseTerms> = {}) => chainOf(generateLeaseSecret(), terms({ operator: ownOperator, number: n, ...o }));
  assert.equal(await nextLeaseNumber(client, vault, ownOperator, { factory, fromBlock: 0n }), 1n);
  await create(at(1n));
  await create(at(7n));
  assert.equal(await nextLeaseNumber(client, vault, ownOperator, { factory, fromBlock: 0n }), 2n);
  // Number 7 again with another secret or other terms is another lease. While the Gate names lease 7, it is refused
  // before anything is made (the stand-in Gate answers true to every read here); otherwise the other chain is harmless.
  await testClient.setCode({ address: STAND_IN_GATE, bytecode: "0x600160005260206000f3" });
  try {
    await assert.rejects(leaseSetup(client, at(7n), 10n ** 12n, { fromBlock: 0n }), /held by .* which the Gate names/);
    await assert.rejects(leaseSetup(client, at(7n, { step: 7200n }), 10n ** 12n, { fromBlock: 0n }), /which the Gate names/);
  } finally {
    await testClient.setCode({ address: STAND_IN_GATE, bytecode: "0x60206000f3" });
  }
  assert.ok((await leaseSetup(client, at(7n), 10n ** 12n, { fromBlock: 0n })).lease);
  // Leases anyone creates with huge numbers do not push the next number out of reach.
  await create(at(2n ** 255n));
  await create(at(2n ** 64n - 1n));
  assert.equal(await nextLeaseNumber(client, vault, ownOperator, { factory, fromBlock: 0n }), 2n);
  await create(at(2n));
  assert.equal(await nextLeaseNumber(client, vault, ownOperator, { factory, fromBlock: 0n }), 3n);
  // The same lease again is fine: the factory returns it.
  const same = at(9n);
  const lease = await create(same);
  assert.equal((await leaseSetup(client, same, 10n ** 12n, { fromBlock: 0n })).lease, lease);
  // Once it has ended, naming it again would name a lease that never runs.
  await killLease(client, walletOf(1), lease, same);
  await assert.rejects(leaseSetup(client, same, 10n ** 12n, { fromBlock: 0n }), /has ended/);
  // A copy of the chain made by spreading it has no kill value, and says so.
  await assert.rejects(killLease(client, walletOf(1), lease, { ...same }), /lost its kill value/);
  await assert.rejects(leaseSetup(client, at(10n), 0n, { fromBlock: 0n }), /removes the agent/);
});

test("terms the contract refuses are refused by the SDK first", () => {
  const s = generateLeaseSecret();
  assert.throws(() => chainOf(s, terms({ step: 3599n })), /1 hour to 7 days/);
  assert.throws(() => chainOf(s, terms({ step: 7n * 86400n + 1n, maxAhead: 30n * 86400n })), /1 hour to 7 days/);
  assert.throws(() => chainOf(s, terms({ maxAhead: 3599n })), /maxAhead/);
  assert.throws(() => chainOf(s, terms({ maxAhead: 30n * 86400n + 1n })), /maxAhead/);
  assert.throws(() => leaseChain("0x1234", terms(), { chainId: 4663 }), /32 bytes/);
  const c = chainOf(s, terms({ step: 7n * 86400n, maxAhead: 7n * 86400n }));
  assert.throws(() => c.links(c.anchor, c.length + 1), /values left/);
});

test("agentCalls names an ECDSA agent for 30 days by default, without open markets, an open floor or the identity adapter", async () => {
  const eoa = privateKeyToAccount(generatePrivateKey()).address;
  const at = (await client.getBlock()).timestamp;
  const calls = await agentCalls(client, eoa, { adapters: [mortise.weth], caps: [{ token: ETH, limit: 1n, period: 86_400n }] });
  assert.equal(calls.length, 3);
  assert.deepEqual(calls[0], gate.setAgent(eoa, at + BigInt(DEFAULT_AGENT_DAYS) * 86_400n));
  assert.deepEqual(calls[1], gate.setAdapterAccess(eoa, mortise.weth, true));
  assert.deepEqual((await agentCalls(client, eoa, { until: NEVER, adapters: [], caps: [] }))[0], gate.setAgent(eoa, NEVER));
  await assert.rejects(agentCalls(client, eoa, { adapters: [], caps: [], openMarkets: [mortise.weth] }), /quantum agents only/);
  await assert.rejects(agentCalls(client, eoa, { adapters: [], caps: [], openFloor: true }), /quantum agents only/);
  await assert.rejects(agentCalls(client, eoa, { adapters: [mortise.erc8004], caps: [] }), /quantum agents or the root/);
  // An agent lease is run by an ordinary key: the same rules.
  const lease = await create(chainOf(generateLeaseSecret(), terms({ number: 20n })));
  await assert.rejects(agentCalls(client, lease, { adapters: [mortise.erc8004], caps: [] }), /quantum agents or the root/);
  const key = { quantumId: `0x${"11".repeat(16)}` as Hex, quantumRoot: `0x${"22".repeat(32)}` as Hex };
  await assert.rejects(agentCalls(client, lease, { adapters: [], caps: [], quantum: { key } }), /not a Mortise quantum agent/);
  // An address that is not the one a quantum key predicts is not taken on trust. (Predicting needs the live factories,
  // so the accepted case is in the fork tests.)
  const stranger = privateKeyToAccount(generatePrivateKey()).address;
  await assert.rejects(agentCalls(client, stranger, { adapters: [mortise.erc8004], caps: [], quantum: { key } }));
});

test("a quantum key as 64 hex characters is the same secret as its 24 words", () => {
  const zero = quantumPhraseFromHex("00".repeat(32));
  assert.equal(zero, `${"abandon ".repeat(23)}art`);
  const phrase = generateQuantumPhrase();
  const hex = quantumHexFromPhrase(phrase);
  assert.match(hex, /^[0-9a-f]{64}$/);
  assert.equal(quantumPhraseFromHex(hex), phrase);
  assert.equal(quantumPhraseFromHex(`0x${hex.toUpperCase()}`), phrase);
  assert.equal(quantumPhraseOf(`  ${hex}\n`), phrase);
  assert.equal(quantumPhraseOf(phrase.replaceAll(" ", "\n  ")), phrase);
  assert.deepEqual(hssKeyFromPhrase(quantumPhraseOf(hex), 0), hssKeyFromPhrase(phrase, 0));
  assert.throws(() => quantumPhraseFromHex(hex.slice(1)), /64 hex characters/);
  assert.throws(() => quantumHexFromPhrase("abandon abandon"), /24 valid BIP-39/);
});
