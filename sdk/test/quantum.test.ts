// Quantum-locked vaults, gas tanks and quantum agents against the live contracts on a mainnet fork. The HSS
// signatures are real and are checked by the deployed MortiseQuantumLock and MortiseQuantumAgent.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createWalletClient, encodeAbiParameters, http, parseEther, sha256, toBytes, type Address } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import {
  ETH,
  HSS,
  HSS_LEAD,
  HssSigner,
  NEVER,
  actions,
  buildLockedRootOp,
  buildRootOp,
  createLockedVault,
  createQuantumAgent,
  createTank,
  createVault,
  ecdsaRootSigner,
  emptyTank,
  fillTank,
  freezeTank,
  funds,
  generateQuantumPhrase,
  gate,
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
  numberRestore,
  numberRestoreAt,
  predictQuantumAgent,
  quantumActReceipt,
  quantumAgentStatus,
  reserveIndex,
  restoreCounterKey,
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
  await assert.rejects(restoreIndex(store, someContract, 0, 0), /past the restore's start/);
  assert.equal(await restoreIndex(store, someContract, 101, 0), 101 + HSS_LEAD);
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
  await assert.rejects(reserveIndex(store, someContract, async () => 0, { generation: async () => 3 }), /restored on another device/);
  assert.match(readFileSync(join(dir, "unit", "0x000000000000000000000000000000ee.json"), "utf8"), /"next":1/);
  // With head, the next index and the restore counter are read at one block.
  const seen: (bigint | undefined)[] = [];
  const at = async (b?: bigint) => (seen.push(b), 0);
  await reserveIndex(store, someContract, at, { generation: async (b) => (seen.push(b), 2), head: async () => 77n });
  assert.deepEqual(seen, [77n, 77n]);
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
  if (!s.exists || !s.quantum) return;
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
  const counter = createWalletClient({ account: privateKeyToAccount(restoreCounterKey(runPhrase)), chain: robinhood, transport: http(f.url) });
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.sendTransaction({ to: counter.account.address, value: parseEther("0.001") }) });
  const { number: n0, block } = await numberRestoreAt(f.client, counter);
  const chainNext = (await lockKeyOf(f.client, vault, block)).nextIndex;
  assert.equal(n0, 0);
  const restored = fileIndexStore(join(dir, "restore-a"), vaultKey.publicKey().quantumId);
  const base = await restoreIndex(restored, vault, chainNext, n0);
  assert.equal(base, chainNext + HSS_LEAD);
  // The restore retires every record started before it: the first device can no longer sign, and spends nothing.
  const counterAddress = counter.account.address;
  const pay = { kind: "execute" as const, calls: [funds.sendEth(f.accounts[6]!.address, 1n)] };
  const firstNext = (await vaultStore.update(async (x) => ({ result: x })))!.next;
  await assert.rejects(lockedOp(pay, { hss: { signer: vaultKey, store: vaultStore, counter: counterAddress } }), /restored on another device/);
  assert.equal((await vaultStore.update(async (x) => ({ result: x })))!.next, firstNext);
  const r = await lockedOp(pay, { hss: { signer: vaultKey, store: restored, counter: counterAddress } });
  assert.equal(r.res.success, true);
  assert.equal(r.op.hssIndex, base);
  assert.match(readFileSync(join(dir, "restore-a", `${vaultKey.publicKey().quantumId.toLowerCase()}.json`), "utf8"), /"generation":1/);
  // A second restore gets the next number, so a range of its own.
  assert.equal(await numberRestore(f.client, counter), 1);
  const second = fileIndexStore(join(dir, "restore-b"), vaultKey.publicKey().quantumId);
  assert.equal(await restoreIndex(second, vault, base + 1, 1), base + 1 + 2 * HSS_LEAD);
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
  assert.deepEqual(await createQuantumAgent(f.client, f.wallets[0]!, key.publicKey()), { agent, created: true });
  assert.deepEqual(await createQuantumAgent(f.client, f.wallets[0]!, key.publicKey()), { agent, created: false });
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
