// Quantum-locked vaults, gas tanks and quantum agents against the live contracts on a mainnet fork. The HSS
// signatures are real and are checked by the deployed MortiseQuantumLock and MortiseQuantumAgent.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createWalletClient, encodeAbiParameters, encodeFunctionData, http, keccak256, parseEther, sha256, toBytes, type Address } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  ETH,
  HSS,
  HSS_LEAD,
  HssSigner,
  NEVER,
  accountAbi,
  actions,
  approveLockRecovery,
  buildLockedRootOp,
  buildRootOp,
  createLockedVault,
  QUANTUM_AGENT_CODE_HASHES,
  agentCalls,
  createCosignedAgent,
  isQuantumAgent,
  createQuantumAgent,
  quantumAgentFactoryAbi,
  createTank,
  createVault,
  ecdsaRootSigner,
  createExitTank,
  emptyTank,
  exitDestinationInSync,
  exitTank,
  exitTankPaymaster,
  exitTankStatus,
  fillExitTank,
  isExitCall,
  quantumTimelock,
  syncExitDestination,
  timelockAbi,
  fillTank,
  freezeTank,
  funds,
  generateQuantumPhrase,
  gate,
  gateAbi,
  moveAgentCalls,
  predictCosignedAgent,
  quantumAgentVersion,
  setAgentCosigner,
  hssKeyFromPhrase,
  hssKeyHolders,
  hssVerify,
  initIndex,
  isWayBack,
  encodeRootCall,
  entryPointAbi,
  external,
  packUserOp,
  userOpHash,
  releaseIndex,
  lock,
  lockKeyOf,
  lockStatus,
  markets,
  migrateToLock,
  mortise,
  numberPhraseRestore,
  predictQuantumAgent,
  quantumActReceipt,
  quantumAgentStatus,
  reserveIndex,
  restoreChainFor,
  restoreCounterKey,
  restoreCounterOf,
  restoreIndex,
  reviewLockCall,
  robinhood,
  sendAsQuantumAgent,
  sendUserOpDirect,
  singleKeyRoot,
  tank,
  tankPaymaster,
  tankStatus,
  vaultStatus,
  wayBack,
  type HssIndexStore,
  type LockRoot,
  type RootCall,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";
import { startFork } from "./fork.ts";

const DAY = 86_400n;
// A fixed phrase for the vectors below; the fork tests use a fresh random key per run on top of it.
const VECTOR_PHRASE = `${"abandon ".repeat(23)}art`;

let f: Awaited<ReturnType<typeof startFork>>;
let dir: string;
before(async () => {
  f = await startFork();
  dir = mkdtempSync(join(tmpdir(), "mortise-hss-"));
  // The tank pays only within the UTC day it names; keep clear of midnight.
  const b = await f.client.getBlock();
  if (DAY - (b.timestamp % DAY) < 1_800n) await f.test.increaseTime({ seconds: 3_600 });
});
after(() => {
  f?.stop();
  if (dir) rmSync(dir, { recursive: true, force: true });
});

// --- signer ---------------------------------------------------------------------------------------------------

test("phrase keys and signatures match the K43 proof's format (vectors from tools/lms/lms.py and Python's HKDF)", () => {
  const key = hssKeyFromPhrase(VECTOR_PHRASE, 0);
  const signer = new HssSigner(key);
  assert.deepEqual(signer.publicKey(), {
    quantumId: "0xeb35d50f181387fdaee7c82b5ec92f89",
    quantumRoot: "0x77d495222cb094d2df0e5db60c002f273f829613b519ac688217d640dc9a0aac",
  });
  const msg = toBytes(sha256(toBytes("mortise")));
  const sig = signer.sign(1030, msg);
  assert.equal(sig.length, HSS.signatureBytes);
  assert.equal(sha256(sig), "0x354bb748117753cd1ee4c5b8767433d9c66082c03c3fea0ea54c284cb937158a");
  assert.equal(hssVerify(signer.publicKey().quantumId, signer.publicKey().quantumRoot, msg, sig), 1030);
  const other = toBytes(sha256(toBytes("other")));
  assert.equal(hssVerify(signer.publicKey().quantumId, signer.publicKey().quantumRoot, other, sig), undefined);
  assert.equal(restoreCounterKey(VECTOR_PHRASE), "0xc8afd8dd1f8b4c4660af026959dcd76b592ee857035792837653d8b306bc7e24");
  assert.throws(() => hssKeyFromPhrase(`${"abandon ".repeat(23)}abandon`, 0), /24 valid/);
  assert.throws(() => signer.sign(HSS.capacity, msg), /no HSS index/);
});

// --- index store ----------------------------------------------------------------------------------------------

const someContract: Address = "0x00000000000000000000000000000000000000aa";

test("the index store never hands out an index twice, keeps its lead and binds one contract", async () => {
  const store = fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000aa");
  await assert.rejects(reserveIndex(store, someContract, async () => 0), /no index record/);
  await initIndex(store);
  await assert.rejects(initIndex(store), /already/);
  const got = await Promise.all(Array.from({ length: HSS_LEAD }, () => reserveIndex(store, someContract, async () => 0)));
  assert.deepEqual([...got].sort((a, b) => a - b), Array.from({ length: HSS_LEAD }, (_, i) => i));
  await assert.rejects(reserveIndex(store, someContract, async () => 0), /not on chain yet/);
  // The contract caught up: the store follows it, never goes below it.
  assert.equal(await reserveIndex(store, someContract, async () => 100), 100);
  await assert.rejects(reserveIndex(store, "0x00000000000000000000000000000000000000bb", async () => 101), /never signs for two contracts/);
  // A lock left by a crashed process is refused, not taken over.
  const lockFile = join(dir, "unit", "0x000000000000000000000000000000aa.json.lock");
  writeFileSync(lockFile, "host pid 1\n");
  await assert.rejects(reserveIndex(store, someContract, async () => 101), /locked by host pid 1/);
  rmSync(lockFile);
  assert.equal(await reserveIndex(store, someContract, async () => 101), 101);
  assert.match(readFileSync(join(dir, "unit", "0x000000000000000000000000000000aa.json"), "utf8"), /"next":102/);
});

test("a restore on this device replaces its record only past everything it handed out; others' writes refused", async () => {
  const store = fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000dd");
  await initIndex(store, { contract: someContract });
  // Handed out up to 100 while the contract stood at 100: a restore starting at 64 would sign over them.
  assert.equal(await reserveIndex(store, someContract, async () => 100), 100);
  await assert.rejects(restoreIndex(store, someContract, 0, 0, 1), /past the restore's start/);
  assert.equal(await restoreIndex(store, someContract, 101, 0, 1), 101 + HSS_LEAD);
  assert.equal(await reserveIndex(store, someContract, async () => 101), 101 + HSS_LEAD);
  // Released only when it is the latest index handed out.
  await releaseIndex(store, someContract, 101 + HSS_LEAD);
  assert.equal(await reserveIndex(store, someContract, async () => 101), 101 + HSS_LEAD);
  chmodSync(join(dir, "unit"), 0o777);
  assert.throws(() => fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000dd"), /writable by other users/);
  chmodSync(join(dir, "unit"), 0o700);
});

test("only a rotation may use a key's last indices", async () => {
  const store = fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000cc");
  const last = HSS.capacity - HSS.reserved;
  await initIndex(store, { next: last });
  await assert.rejects(reserveIndex(store, someContract, async () => last), /rotation indices/);
  assert.equal(await reserveIndex(store, someContract, async () => last, { rotation: true }), last);
});

test("a record stops signing once its phrase was restored elsewhere", async () => {
  const store = fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000ee");
  await initIndex(store, { contract: someContract, generation: 2 });
  assert.equal(await reserveIndex(store, someContract, async () => 0, { generation: async () => 2 }), 0);
  // The generation survives every write.
  assert.match(readFileSync(join(dir, "unit", "0x000000000000000000000000000000ee.json"), "utf8"), /"generation":2/);
  await assert.rejects(reserveIndex(store, someContract, async () => 0, { generation: async () => 3 }), /restored after this record started/);
  assert.match(readFileSync(join(dir, "unit", "0x000000000000000000000000000000ee.json"), "utf8"), /"next":1/);
  // With head, the next index and the restore counter are read at one block.
  const seen: (bigint | undefined)[] = [];
  const at = async (b?: bigint) => (seen.push(b), 0);
  await reserveIndex(store, someContract, at, { generation: async (b) => (seen.push(b), 2), head: async () => 77n });
  assert.deepEqual(seen, [77n, 77n]);
  // A record started by a restore through the counter retires when the count rises, whatever the legacy count does.
  const counted = fileIndexStore(join(dir, "unit"), "0x000000000000000000000000000000ef");
  await restoreIndex(counted, someContract, 0, 4, 2);
  assert.equal(await reserveIndex(counted, someContract, async () => 0, { restores: async () => ({ count: 2, legacy: 99 }) }), 5 * HSS_LEAD);
  assert.match(readFileSync(join(dir, "unit", "0x000000000000000000000000000000ef.json"), "utf8"), /"count":2/);
  await assert.rejects(reserveIndex(counted, someContract, async () => 0, { restores: async () => ({ count: 3, legacy: 99 }) }), /restored after this record started/);
  // A record from before any restore through the counter retires at the first one.
  await assert.rejects(reserveIndex(store, someContract, async () => 0, { restores: async () => ({ count: 1, legacy: 2 }) }), /restored after this record started/);
});

// --- locked vault ---------------------------------------------------------------------------------------------

let vault: Address;
let lockRoot: LockRoot;
let vaultKey: HssSigner;
let vaultStore: HssIndexStore;
const owner = () => f.accounts[1]!;
const ownerSigner = () => ecdsaRootSigner(0, owner());

// A fresh phrase per run, so its keys never meet an earlier run's on the fork.
let runPhrase: string;

async function lockedOp(call: RootCall, extra: Partial<Parameters<typeof buildLockedRootOp>[3]> = {}, key = vaultKey, store = vaultStore) {
  const op = await buildLockedRootOp(f.client, vault, call, { root: lockRoot.root, signers: [ownerSigner()], hss: { signer: key, store }, ...extra });
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, op);
  return { op, res };
}

test("a vault born locked runs root operations signed by its keys and its HSS key", async () => {
  runPhrase = generateQuantumPhrase();
  vaultKey = new HssSigner(hssKeyFromPhrase(runPhrase, 0));
  lockRoot = { root: singleKeyRoot(owner().address), ...vaultKey.publicKey() };
  vault = await createLockedVault(f.client, f.wallets[0]!, lockRoot, 1n);
  await f.wallets[0]!.sendTransaction({ to: vault, value: parseEther("1") });
  vaultStore = fileIndexStore(join(dir, "keys"), vaultKey.publicKey().quantumId);
  await initIndex(vaultStore, { contract: vault });

  const s = await vaultStatus(f.client, vault);
  assert.equal(s.exists && s.kind, "quantum");
  if (!s.exists || s.quantum?.version !== 1) return;
  assert.equal(s.quantum.locked, true);
  assert.equal(s.quantum.key.nextIndex, 0);

  const to = f.accounts[6]!.address;
  const before = await f.client.getBalance({ address: to });
  const { op, res } = await lockedOp({ kind: "execute", calls: [funds.sendEth(to, 12345n)] });
  assert.equal(res.success, true, `userOp failed: ${res.revertReason}`);
  assert.equal(op.hssIndex, 0);
  // The hash both keys sign is computed locally; it must be the EntryPoint's own.
  assert.equal(await userOpHash(f.client, op), await f.client.readContract({ address: external.entryPoint, abi: entryPointAbi, functionName: "getUserOpHash", args: [packUserOp(op)] }));
  assert.equal(await f.client.getBalance({ address: to }), before + 12345n);
  assert.equal((await lockStatus(f.client, vault)).installed && (await lockStatus(f.client, vault)).key?.nextIndex, 1);
});

test("calls the lock would refuse or that would taint the vault are never signed", async () => {
  // Removing the lock would leave the vault without a root for good.
  const removeLock: RootCall = { kind: "uninstallModule", moduleType: 1n, module: mortise.quantumLock, deInitData: "0x" };
  assert.equal(reviewLockCall(vault, removeLock).taints, true);
  assert.throws(() => encodeRootCall(removeLock), /no way in/);
  // Without a paymaster the vault must cover the op's maximum cost.
  await assert.rejects(lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { gas: { maxFeePerGas: parseEther("0.001") } }), /fund it/);
  const taint: RootCall = { kind: "installModule", moduleType: 2n, module: mortise.subVaults, initData: encodeAbiParameters([{ type: "address" }], [owner().address]) };
  assert.deepEqual(reviewLockCall(vault, taint), { allowed: true, taints: true });
  const before = (await lockStatus(f.client, vault)).key?.nextIndex;
  await assert.rejects(lockedOp(taint), /tainted/);
  await assert.rejects(lockedOp({ kind: "execute", calls: [{ to: vault, data: "0xe9ae5c53" }] }), /refuses/);
  // Only module types 1 to 4 are signed for a locked vault.
  await assert.rejects(lockedOp({ kind: "uninstallModule", moduleType: 0n, module: mortise.subVaults, deInitData: "0x" }), /module type 0/);
  const pre = encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [9n, mortise.gate, "0x"] });
  await assert.rejects(lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n), { to: vault, data: pre }] }), /module type 9/);
  assert.equal((await lockStatus(f.client, vault)).key?.nextIndex, before);
  // The store handed out nothing for them either.
  assert.equal(await reserveIndex(vaultStore, vault, async () => 1), 1);
});

test("the gas tank pays a locked vault's operation, within its caps, and stops when frozen", async () => {
  const t = await createTank(f.client, f.wallets[0]!, vault);
  const lim = await lockedOp({ kind: "execute", calls: [tank.setLimits(parseEther("0.01"), parseEther("0.05"))] });
  assert.equal(lim.res.success, true);
  await fillTank(f.client, f.wallets[0]!, vault, parseEther("0.02"));
  const st0 = await tankStatus(f.client, vault);
  assert.ok(st0.exists && st0.deposit === parseEther("0.02"));

  const vaultBefore = await f.client.getBalance({ address: vault });
  const paid = await lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(paid.res.success, true, `userOp failed: ${paid.res.revertReason}`);
  assert.equal(paid.op.paymaster, t);
  assert.equal(await f.client.getBalance({ address: vault }), vaultBefore - 1n, "the vault paid no gas");
  const st1 = await tankStatus(f.client, vault);
  assert.ok(st1.exists && st1.deposit === parseEther("0.02") - paid.res.actualGasCost);
  assert.ok(st1.exists && st1.spentToday > 0n);

  // Over the per-operation cap: refused before any signature.
  const next = (await lockStatus(f.client, vault)).key?.nextIndex;
  await assert.rejects(
    lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { paymaster: tankPaymaster(f.client, vault), gas: { maxFeePerGas: parseEther("0.000001") } }),
    /per-operation cap/,
  );
  // A guardian freezes it: it pays only the way back.
  const guardian = f.wallets[4]!;
  const g = await lockedOp({ kind: "execute", calls: [lock.setGuardians([guardian.account.address], 1n, 7n * DAY)] }, { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(g.res.success, true);
  // A recovery to the vault's own HSS key could never be applied: the guardian's SDK refuses to approve it.
  await assert.rejects(approveLockRecovery(f.client, guardian, vault, { ...lockRoot, root: singleKeyRoot(f.accounts[3]!.address) }), /held HSS key/);
  await freezeTank(f.client, guardian, vault);
  await assert.rejects(lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { paymaster: tankPaymaster(f.client, vault) }), /frozen/);
  assert.equal((await lockStatus(f.client, vault)).key?.nextIndex, (next ?? 0) + 1);
  const back = wayBack(tank.unfreeze());
  assert.equal(isWayBack(back, t), true);
  const u = await lockedOp(back, { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(u.res.success, true, `unfreeze failed: ${u.res.revertReason}`);
  const st2 = await tankStatus(f.client, vault);
  assert.equal(st2.exists && st2.frozen, false);

  // Emptied by the guardian, then refilled by a plain transfer: the vault is never left without a payer.
  await emptyTank(f.client, guardian, vault);
  assert.equal((await tankStatus(f.client, vault)).exists && (await tankStatus(f.client, vault)).deposit, 0n);
  await fillTank(f.client, f.wallets[0]!, vault, parseEther("0.01"));
  const u2 = await lockedOp(wayBack(tank.unfreeze()), { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(u2.res.success, true);
});

test("a rotation to an HSS key another contract holds is refused before anything is signed", async () => {
  // Key 5 of the phrase becomes another vault's key; the vault above may not take it, by either call.
  const taken = new HssSigner(hssKeyFromPhrase(runPhrase, 5));
  await createLockedVault(f.client, f.wallets[0]!, { root: singleKeyRoot(owner().address), ...taken.publicKey() }, 2n);
  const index = (await lockKeyOf(f.client, vault)).nextIndex;
  const stored = (await vaultStore.update(async (x) => ({ result: x })))!.next;
  await assert.rejects(lockedOp(lock.setQuantumKey(taken.publicKey().quantumId, taken.publicKey().quantumRoot)), /already belongs to/);
  await assert.rejects(lockedOp({ kind: "execute", calls: [lock.setRootKey({ ...lockRoot, ...taken.publicKey() })] }), /already belongs to/);
  // Nothing signed: the lock's index and this device's index record are both where they were.
  assert.equal((await lockKeyOf(f.client, vault)).nextIndex, index);
  assert.equal((await vaultStore.update(async (x) => ({ result: x })))!.next, stored);
});

test("the HSS key rotates to the phrase's next key, which then signs", async () => {
  const next = new HssSigner(hssKeyFromPhrase(runPhrase, 1));
  const r = await lockedOp(lock.setQuantumKey(next.publicKey().quantumId, next.publicKey().quantumRoot));
  assert.equal(r.res.success, true, `rotation failed: ${r.res.revertReason}`);
  const nextStore = fileIndexStore(join(dir, "keys"), next.publicKey().quantumId);
  await initIndex(nextStore, { contract: vault });
  const after_ = await lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, {}, next, nextStore);
  assert.equal(after_.res.success, true);
  assert.equal(after_.op.hssIndex, 0);
  vaultKey = next;
  vaultStore = nextStore;
  lockRoot = { ...lockRoot, ...next.publicKey() };
  // The old key is refused now, before anything is signed.
  await assert.rejects(lockedOp({ kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, {}, new HssSigner(hssKeyFromPhrase(runPhrase, 0))), /not the vault's current key/);
});

test("a restore from the phrase is numbered on chain and starts past anything signed elsewhere", async () => {
  // Any funded account sends all three transactions: the restore counter's, and before and after it one from the
  // phrase's legacy account that retires SDK 0.3's records. The first of those is counted, so this restore is number 1.
  const legacy = privateKeyToAccount(restoreCounterKey(runPhrase)).address;
  const { number: n0, count: c0, block, chain, retiredAfter } = await numberPhraseRestore(f.client, f.wallets[0]!, runPhrase);
  assert.ok(retiredAfter);
  assert.equal(await f.client.getTransactionCount({ address: legacy }), 2);
  assert.deepEqual([n0, c0], [1, 1]);
  const chainNext = (await lockKeyOf(f.client, vault, block)).nextIndex;
  const restored = fileIndexStore(join(dir, "restore-a"), vaultKey.publicKey().quantumId);
  const base = await restoreIndex(restored, vault, chainNext, n0, c0);
  assert.equal(base, chainNext + 2 * HSS_LEAD);
  // The restore retires every record started before it: the first device can no longer sign, and spends nothing.
  const counter = restoreCounterOf(chain);
  const pay = { kind: "execute" as const, calls: [funds.sendEth(f.accounts[6]!.address, 1n)] };
  const firstNext = (await vaultStore.update(async (x) => ({ result: x })))!.next;
  await assert.rejects(lockedOp(pay, { hss: { signer: vaultKey, store: vaultStore, counter } }), /restored after this record started/);
  assert.equal((await vaultStore.update(async (x) => ({ result: x })))!.next, firstNext);
  const r = await lockedOp(pay, { hss: { signer: vaultKey, store: restored, counter } });
  assert.equal(r.res.success, true);
  assert.equal(r.op.hssIndex, base);
  assert.match(readFileSync(join(dir, "restore-a", `${vaultKey.publicKey().quantumId.toLowerCase()}.json`), "utf8"), /"count":1/);
  // A second restore gets the next number, so a range of its own; the legacy account no longer moves the numbers.
  const again = await numberPhraseRestore(f.client, f.wallets[0]!, runPhrase);
  assert.deepEqual([again.number, again.count], [2, 2]);
  assert.equal(await f.client.getTransactionCount({ address: legacy }), 4);
  assert.equal((await restoreChainFor(f.client, runPhrase)).anchor, chain.anchor);
  const second = fileIndexStore(join(dir, "restore-b"), vaultKey.publicKey().quantumId);
  assert.equal(await restoreIndex(second, vault, base + 1, again.number, again.count), base + 1 + 3 * HSS_LEAD);
  vaultStore = restored;
});

// --- quantum agent --------------------------------------------------------------------------------------------

test("a quantum agent acts through its relayer within the vault's limits", async () => {
  const key = new HssSigner(hssKeyFromPhrase(runPhrase, 2));
  const agent = await predictQuantumAgent(f.client, key.publicKey());
  const setup = await lockedOp({
    kind: "execute",
    calls: [
      gate.setAgent(agent, NEVER),
      gate.setAdapterAccess(agent, mortise.weth, true),
      gate.setMarket(mortise.weth, markets.weth(), true),
      gate.setCap(agent, ETH, parseEther("0.01"), DAY),
    ],
  });
  assert.equal(setup.res.success, true);
  // The SDK no longer makes an agent v1; one made straight from the factory still acts.
  await assert.rejects(createQuantumAgent(f.client, f.wallets[0]!, key.publicKey()), /no longer makes one/);
  const { request } = await f.client.simulateContract({ address: mortise.quantumAgents, abi: quantumAgentFactoryAbi, functionName: "create", args: [key.publicKey().quantumId, key.publicKey().quantumRoot], account: f.wallets[0]!.account! });
  assert.equal((await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.writeContract(request) })).status, "success");
  // Once it exists, no root call names it again: it acts on its HSS signature alone.
  await assert.rejects(lockedOp({ kind: "single", call: gate.setAgent(agent, NEVER) }), /quantum agent v1/);
  const store = fileIndexStore(join(dir, "keys"), key.publicKey().quantumId);
  await initIndex(store, { contract: agent });
  const relayer = f.wallets[3]!;

  const hash = await sendAsQuantumAgent(f.client, relayer, agent, { signer: key, store }, { kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: parseEther("0.001") })] });
  const r = await quantumActReceipt(f.client, agent, hash);
  assert.equal(r.executed.length, 1);
  assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 1);

  // A relayer without the ETH for the call: refused before signing.
  const broke = createWalletClient({ account: privateKeyToAccount(generatePrivateKey()), chain: robinhood, transport: http(f.url) });
  await assert.rejects(
    sendAsQuantumAgent(f.client, broke, agent, { signer: key, store }, { kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: 1n })] }),
    /nothing was signed/,
  );
  // A send stopped right after signing gives the index back: the signature never left.
  let asked = 0;
  await assert.rejects(
    sendAsQuantumAgent(f.client, relayer, agent, { signer: key, store }, { kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: 1n })] }, { shouldSend: () => asked++ === 0 }),
    /stopped before the transaction went out/,
  );
  // Over the cap: the Gate's refusal is found before signing, so no index is spent.
  await assert.rejects(
    sendAsQuantumAgent(f.client, relayer, agent, { signer: key, store }, { kind: "execute", vault, actions: [actions.weth({ wrap: true, amount: parseEther("0.5") })] }),
    /CapExceeded/,
  );
  assert.equal(await reserveIndex(store, agent, async () => 1), 1);

  // The key is now known to belong to the agent; the vault's key to the vault.
  assert.deepEqual(await hssKeyHolders(f.client, key.publicKey().quantumId), [agent]);
  await assert.rejects(createLockedVault(f.client, f.wallets[0]!, { root: singleKeyRoot(owner().address), ...key.publicKey() }, 9n), /already belongs/);
});

test("a co-signed agent needs both keys, takes over from a v1 agent in one root operation, and changes co-signer only with both", async () => {
  const v1Key = new HssSigner(hssKeyFromPhrase(runPhrase, 2));
  const v1 = await predictQuantumAgent(f.client, v1Key.publicKey());
  // Key 4: key 3 is the migration test's.
  const key = new HssSigner(hssKeyFromPhrase(runPhrase, 4));
  const cosigner = f.wallets[4]!;
  const agent = await predictCosignedAgent(f.client, cosigner.account.address, key.publicKey());
  // One root operation: the co-signed agent named with the v1 agent's adapter and cap, the v1 agent removed.
  const calls = await moveAgentCalls(f.client, vault, v1, agent, { until: NEVER, adapters: [mortise.weth, mortise.transfer], tokens: [ETH, external.weth] });
  assert.equal(calls.length, 4);
  const moved = await lockedOp({ kind: "execute", calls });
  assert.equal(moved.res.success, true, `move failed: ${moved.res.revertReason}`);
  const isAgent = (a: typeof agent) => f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, a] });
  assert.equal(await isAgent(v1), false);
  assert.equal(await isAgent(agent), true);
  assert.deepEqual(
    (await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "cap", args: [vault, agent, ETH] })).limit,
    parseEther("0.01"),
  );

  // Before it exists, the owner proves the address is this key's co-signed agent; a wrong co-signer is refused.
  const named = await agentCalls(f.client, agent, { until: NEVER, adapters: [mortise.erc8004], caps: [], openFloor: true, quantum: { key: key.publicKey(), cosigner: cosigner.account.address } });
  assert.deepEqual(named.at(-1), gate.setOpenFloor(agent, true));
  await assert.rejects(agentCalls(f.client, agent, { adapters: [], caps: [], quantum: { key: key.publicKey(), cosigner: f.wallets[5]!.account.address } }), /is not the quantum agent/);
  assert.deepEqual(await createCosignedAgent(f.client, f.wallets[0]!, cosigner.account.address, key.publicKey()), { agent, created: true });
  // The versions are read from the agents' code, which matches the code hashes the SDK carries.
  assert.equal(keccak256((await f.client.getCode({ address: agent }))!), QUANTUM_AGENT_CODE_HASHES["v1.1"]);
  assert.equal(keccak256((await f.client.getCode({ address: v1 }))!), QUANTUM_AGENT_CODE_HASHES.v1);
  // A v1 agent made on mainnet by SDK 0.3 (the 0.3.0 live test) has the same code.
  assert.equal(await quantumAgentVersion(f.client, "0xbAb48DEF6E54e751dc609a165BA50340444132B4"), "v1");
  assert.equal(await isQuantumAgent(f.client, agent), true);
  await assert.rejects(quantumAgentVersion(f.client, vault), /not a Mortise quantum agent/);
  assert.equal(await quantumAgentVersion(f.client, agent), "v1.1");
  assert.equal(await quantumAgentVersion(f.client, v1), "v1");
  const store = fileIndexStore(join(dir, "keys"), key.publicKey().quantumId);
  await initIndex(store, { contract: agent });
  const wrap = { kind: "execute" as const, vault, actions: [actions.weth({ wrap: true, amount: parseEther("0.001") })] };

  // Any other sender is refused before anything is signed.
  await assert.rejects(sendAsQuantumAgent(f.client, f.wallets[3]!, agent, { signer: key, store }, wrap), /only the agent's co-signer/);
  assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 0);
  const r = await quantumActReceipt(f.client, agent, await sendAsQuantumAgent(f.client, cosigner, agent, { signer: key, store }, wrap));
  assert.equal(r.executed.length, 1);
  assert.equal((await quantumAgentStatus(f.client, agent)).nextIndex, 1);

  // Both keys replace the co-signer; from then on only the new one sends.
  const next = f.wallets[5]!;
  await setAgentCosigner(f.client, cosigner, agent, { signer: key, store }, next.account.address);
  const st = await quantumAgentStatus(f.client, agent);
  assert.equal(st.cosigner, next.account.address);
  assert.equal(st.nextIndex, 2);
  await assert.rejects(sendAsQuantumAgent(f.client, cosigner, agent, { signer: key, store }, wrap), /only the agent's co-signer/);
  await assert.rejects(setAgentCosigner(f.client, cosigner, agent, { signer: key, store }, cosigner.account.address), /only the agent's co-signer/);
  const r2 = await quantumActReceipt(f.client, agent, await sendAsQuantumAgent(f.client, next, agent, { signer: key, store }, wrap));
  assert.equal(r2.executed.length, 1);

  // The v1 agent is out of the Gate: its call is refused before signing.
  const v1Store = fileIndexStore(join(dir, "keys"), v1Key.publicKey().quantumId);
  await assert.rejects(sendAsQuantumAgent(f.client, f.wallets[3]!, v1, { signer: v1Key, store: v1Store }, wrap), /NotAgent/);
  // The co-signed agent's key is known to belong to it, so no other agent or vault can take it.
  assert.deepEqual(await hssKeyHolders(f.client, key.publicKey().quantumId), [agent]);
  await assert.rejects(createCosignedAgent(f.client, f.wallets[0]!, f.wallets[6]!.account.address, key.publicKey()), /already belongs/);
});

// --- migration ------------------------------------------------------------------------------------------------

test("an ECDSA vault moves under the lock in one root operation of its old root", async () => {
  const root = singleKeyRoot(owner().address);
  const old = await createVault(f.client, f.wallets[0]!, root, 777n);
  await f.wallets[0]!.sendTransaction({ to: old, value: parseEther("0.2") });
  const key = new HssSigner(hssKeyFromPhrase(runPhrase, 3));
  const next: LockRoot = { root, ...key.publicKey() };
  const call = await migrateToLock(f.client, old, next);
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, await buildRootOp(f.client, old, call, { root, signers: [ownerSigner()] }));
  assert.equal(res.success, true, `migration failed: ${res.revertReason}`);
  const st = await lockStatus(f.client, old);
  assert.equal(st.installed, true);
  // Protected by the lock, but only vaults born locked are reported locked.
  assert.equal(st.installed && st.locked, false);
  assert.equal(st.installed && st.tainted, false);
  const store = fileIndexStore(join(dir, "keys"), key.publicKey().quantumId);
  await initIndex(store, { contract: old });
  const op = await buildLockedRootOp(f.client, old, { kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { root, signers: [ownerSigner()], hss: { signer: key, store } });
  assert.equal((await sendUserOpDirect(f.client, f.wallets[0]!, op)).success, true);
  // The old root alone no longer signs anything.
  await assert.rejects(buildRootOp(f.client, old, { kind: "execute", calls: [funds.sendEth(f.accounts[6]!.address, 1n)] }, { root, signers: [ownerSigner()] }).then((o) => sendUserOpDirect(f.client, f.wallets[0]!, o)));
});

// --- exit tank (last: it leaves the vault paused under a timelock) ----------------------------------------------

test("the exit tank pays the owner's way out while the vault is paused and its gas tank emptied", async () => {
  const dest = f.accounts[6]!.address;
  const tankAddr = await createExitTank(f.client, f.wallets[0]!, vault);
  // A cap to lower later: a tightening the timelock runs at once but the exit tank does not pay for.
  const capped = f.accounts[5]!.address;
  // A timelock needs a root that only signs paid operations (MortiseTimelock: PaymasterRequired).
  const lim = await lockedOp(
    { kind: "execute", calls: [exitTank.setLimits(), gate.setCap(capped, ETH, parseEther("0.01"), DAY), lock.setPaymasterOnly(true)] },
    { paymaster: tankPaymaster(f.client, vault) },
  );
  assert.equal(lim.res.success, true, `setLimits failed: ${lim.res.revertReason}`);
  await fillExitTank(f.client, f.wallets[0]!, vault, parseEther("0.0003"));
  const st0 = await exitTankStatus(f.client, vault);
  assert.ok(st0.exists && st0.tank === tankAddr && st0.perOpCap === parseEther("0.0005") && st0.dailyCap === parseEther("0.002"));

  // The timelock, one day, with the owner's wallet as its only destination; the copy is synced by anyone.
  const inst = await lockedOp(quantumTimelock.install(86_400, [dest]), { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(inst.res.success, true, `install failed: ${inst.res.revertReason}`);
  assert.equal(await exitDestinationInSync(f.client, vault, dest, mortise.quantumTimelock), false);
  await syncExitDestination(f.client, f.wallets[2]!, vault, dest);
  assert.equal(await exitDestinationInSync(f.client, vault, dest, mortise.quantumTimelock), true);

  // A rotation scheduled on the timelock is read too, as a single call and inside a batch: key 5 of the phrase
  // belongs to another vault, so neither is signed.
  const taken = new HssSigner(hssKeyFromPhrase(runPhrase, 5)).publicKey();
  const idx = (await lockKeyOf(f.client, vault)).nextIndex;
  const stored = (await vaultStore.update(async (x) => ({ result: x })))!.next;
  const scheduled = (later: RootCall) => lockedOp({ kind: "execute", calls: [quantumTimelock.schedule(later)] }, { paymaster: tankPaymaster(f.client, vault) });
  await assert.rejects(scheduled(lock.setQuantumKey(taken.quantumId, taken.quantumRoot)), /already belongs to/);
  await assert.rejects(scheduled({ kind: "execute", calls: [gate.setPauser(dest), lock.setRootKey({ ...lockRoot, ...taken })] }), /already belongs to/);
  // An uninstallModule of a module type outside 1 to 4 is refused when it is scheduled too, on its own or inside an execute.
  const odd = encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [9n, mortise.gate, "0x"] });
  await assert.rejects(scheduled({ kind: "uninstallModule", moduleType: 8n, module: mortise.gate, deInitData: "0x" }), /module type 8/);
  await assert.rejects(scheduled({ kind: "single", call: { to: vault, data: odd } }), /module type 9/);
  await assert.rejects(scheduled({ kind: "execute", calls: [gate.setPauser(dest), { to: vault, data: odd }] }), /module type 9/);
  assert.equal((await lockKeyOf(f.client, vault)).nextIndex, idx);
  assert.equal((await vaultStore.update(async (x) => ({ result: x })))!.next, stored);

  // What it pays for, as the tank itself decides.
  const toDest = { kind: "single" as const, call: { to: dest, value: 1n, data: "0x" as const } };
  const resume = exitTank.scheduleResume(mortise.quantumTimelock, [gate.unpause(), tank.unfreeze()]);
  assert.equal(await isExitCall(f.client, vault, toDest), true);
  assert.equal(await isExitCall(f.client, vault, { kind: "single", call: { to: f.accounts[5]!.address, value: 1n, data: "0x" } }), false);
  assert.equal(await isExitCall(f.client, vault, { kind: "single", call: exitTank.removeGuardians(true) }), true);
  assert.equal(await isExitCall(f.client, vault, resume.schedule), true);
  assert.equal(await isExitCall(f.client, vault, { kind: "execute", calls: exitTank.setDestination(mortise.quantumTimelock, vault, f.accounts[5]!.address, true) }), false);

  // Paused, and the gas tank emptied and frozen by an outsider.
  const paused = await lockedOp({ kind: "execute", calls: [gate.pause(vault)] }, { paymaster: tankPaymaster(f.client, vault) });
  assert.equal(paused.res.success, true, `pause failed: ${paused.res.revertReason}`);
  await emptyTank(f.client, f.wallets[2]!, vault);
  const gas = await tankStatus(f.client, vault);
  assert.ok(gas.exists && gas.frozen && gas.deposit === 0n);

  // Anything but a way out is refused before signing, even a call the timelock runs at once.
  const next = (await lockStatus(f.client, vault)).key?.nextIndex;
  await assert.rejects(
    lockedOp({ kind: "single", call: gate.setCap(capped, ETH, parseEther("0.005"), DAY) }, { paymaster: exitTankPaymaster(f.client, vault) }),
    /pays only the way out/,
  );
  assert.equal((await lockStatus(f.client, vault)).key?.nextIndex, next);

  // The owner's withdrawal to the registered destination, paid by the exit tank.
  const before = await f.client.getBalance({ address: dest });
  const out = await lockedOp(toDest, { paymaster: exitTankPaymaster(f.client, vault) });
  assert.equal(out.res.success, true, `withdrawal failed: ${out.res.revertReason}`);
  assert.equal(out.op.paymaster, tankAddr);
  assert.equal(await f.client.getBalance({ address: dest }), before + 1n);
  const st1 = await exitTankStatus(f.client, vault);
  assert.ok(st1.exists && st1.deposit === parseEther("0.0003") - out.res.actualGasCost && st1.spentToday > 0n);

  // Scheduling the resume is paid by the exit tank too.
  const sched = await lockedOp(resume.schedule, { paymaster: exitTankPaymaster(f.client, vault) });
  assert.equal(sched.res.success, true, `schedule failed: ${sched.res.revertReason}`);
  assert.ok((await f.client.readContract({ address: mortise.quantumTimelock, abi: timelockAbi, functionName: "readyAtOf", args: [vault, keccak256(encodeRootCall(resume.run))] })) > 0n);
});
