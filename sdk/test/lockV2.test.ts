// Lock v2 through the SDK on an anvil fork: vaults born with an HSS key, an SLH-DSA key or both, a key change with
// proofs of possession (proposed, cancelled, proposed again, applied), an HSS key replaced at once, and the v2 gas and
// exit tanks. Run with FORK_RPC pointing at a chain that holds the Lock v2 deployment.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { encodeAbiParameters, encodeFunctionData, keccak256, parseAbi, parseEther, toBytes, toHex, zeroAddress, type Address } from "viem";
import {
  HssSigner,
  SLH,
  aaveV3Pool,
  accountAbi,
  approveLockV2Recovery,
  assertLockedUninstallTypes,
  buildLockV2RootOp,
  cancelLockV2KeysAsGuardian,
  createExitTank,
  createLockV2Vault,
  createTank,
  ecdsaRootSigner,
  encodeRootCall,
  executeLockV2Keys,
  executeLockV2Recovery,
  external,
  exitTank,
  exitTankAddress,
  fillTank,
  funds,
  gate,
  gasTanksAbi,
  generateQuantumPhrase,
  hssKeyFromPhrase,
  hssKeyHolders,
  initIndex,
  isLockV2KeyChange,
  isWayBack,
  lockSetOf,
  lockSets,
  lockV2,
  lockV2DeployBlock,
  lockV2HssFloor,
  lockV2Timelock,
  lockV2KeysOf,
  lockV2PendingKeys,
  lockV2Possession,
  lockV2Status,
  mortise,
  pqKeys,
  predictLockV2Vault,
  quantumCheckV2Abi,
  quantumLockV2Abi,
  reviewLockV2Call,
  safe7579Abi,
  sendUserOpDirect,
  singleKeyRoot,
  slhDsaVerifierAbi,
  slhKeyFromPhrase,
  slhSeedFromPhrase,
  slhSign,
  tank,
  tankAddress,
  tankPaymaster,
  tankStatus,
  vaultStatus,
  wayBack,
  type HssIndexStore,
  type LockV2Keys,
  type LockV2Root,
  type RootCall,
  type SlhKey,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";
import { ensureCheckFix, startFork } from "./fork.ts";

const DAY = 86_400n;
const VECTOR_PHRASE = `${"abandon ".repeat(23)}art`;

let f: Awaited<ReturnType<typeof startFork>>;
let dir: string;
let phrase: string;
before(async () => {
  f = await startFork();
  await ensureCheckFix(f);
  dir = mkdtempSync(join(tmpdir(), "mortise-lockv2-"));
  phrase = generateQuantumPhrase();
  // The tank pays only within the UTC day it names; keep clear of midnight.
  const b = await f.client.getBlock();
  if (DAY - (b.timestamp % DAY) < 1_800n) await f.test.increaseTime({ seconds: 3_600 });
});
after(() => {
  f?.stop();
  if (dir) rmSync(dir, { recursive: true, force: true });
});

const owner = () => f.accounts[1]!;
const to = () => f.accounts[6]!.address;
const hssKey = (n: number) => {
  const signer = new HssSigner(hssKeyFromPhrase(phrase, n));
  return { signer, store: fileIndexStore(join(dir, "keys"), signer.publicKey().quantumId) as HssIndexStore };
};

interface V {
  address: Address;
  root: LockV2Root;
  keys: LockV2Keys;
}

async function born(keys: LockV2Keys, salt: bigint): Promise<V> {
  const root: LockV2Root = {
    root: singleKeyRoot(owner().address),
    pq: pqKeys({ ...(keys.hss ? { hss: keys.hss.signer.publicKey() } : {}), ...(keys.slh ? { slh: keys.slh.publicKey } : {}) }),
  };
  const address = await createLockV2Vault(f.client, f.wallets[0]!, root, salt);
  assert.equal(address, await predictLockV2Vault(f.client, root, salt));
  // Waited for: an op simulated before the funding lands fails its transfer with a bare ExecutionFailed.
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[0]!.sendTransaction({ to: address, value: parseEther("1") }) });
  if (keys.hss) await initIndex(keys.hss.store, { contract: address });
  return { address, root, keys };
}

async function op(v: V, call: RootCall, extra: Partial<Parameters<typeof buildLockV2RootOp>[3]> = {}) {
  const built = await buildLockV2RootOp(f.client, v.address, call, { root: v.root.root, signers: [ecdsaRootSigner(0, owner())], keys: v.keys, ...extra });
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, built);
  assert.equal(res.success, true, `userOp failed: ${res.revertReason}`);
  return { op: built, res };
}

test("SLH-DSA keys come from the phrase under their own label and verify on the deployed verifier", async () => {
  const a = slhKeyFromPhrase(VECTOR_PHRASE, 0);
  assert.equal(a.publicKey, slhKeyFromPhrase(VECTOR_PHRASE, 0).publicKey);
  assert.notEqual(a.publicKey, slhKeyFromPhrase(VECTOR_PHRASE, 1).publicKey);
  assert.equal((a.publicKey.length - 2) / 2, SLH.publicKeyBytes);
  // A label of its own: never the bytes an HSS key of the same number is made from.
  const hss = hssKeyFromPhrase(VECTOR_PHRASE, 0);
  assert.notEqual(toHex(slhSeedFromPhrase(VECTOR_PHRASE, 0).slice(16)), toHex(hss.seed));
  const message = toBytes(keccak256(toBytes("mortise")));
  const sig = slhSign(a, message, SLH.opContext);
  assert.equal((sig.length - 2) / 2, SLH.signatureBytes);
  const verify = (ctx: string, m: Uint8Array) =>
    f.client.readContract({ address: mortise.slhDsa128s, abi: slhDsaVerifierAbi, functionName: "verify", args: [a.publicKey, toHex(toBytes(ctx)), toHex(m), sig] });
  assert.equal(await verify(SLH.opContext, message), true);
  assert.equal(await verify(SLH.possessionContext, message), false);
  assert.equal(await verify(SLH.opContext, toBytes(keccak256(toBytes("other")))), false);
});

let h: V;
let s: V;
let t: V;

test("a vault born on Lock v2 with an HSS key signs root operations, and reads as a v2 quantum vault", async () => {
  h = await born({ hss: hssKey(0) }, 1n);
  assert.equal((await lockSetOf(f.client, h.address)).version, 2);
  const st = await vaultStatus(f.client, h.address);
  assert.ok(st.exists && st.kind === "quantum" && st.quantum?.version === 2);
  if (!st.exists || st.quantum?.version !== 2) return;
  assert.equal(st.quantum.locked, true);
  assert.equal(st.quantum.hss, true);
  assert.equal(st.quantum.slhDsa, false);
  assert.equal(st.timelock.address, mortise.lockV2Timelock);
  const before_ = await f.client.getBalance({ address: to() });
  const r = await op(h, { kind: "execute", calls: [funds.sendEth(to(), 777n)] });
  assert.equal(r.op.hssIndex, 0);
  assert.equal(await f.client.getBalance({ address: to() }), before_ + 777n);
  assert.equal((await lockV2KeysOf(f.client, h.address)).nextIndex, 1);
});

test("a vault born with an SLH-DSA key alone signs without any index record", async () => {
  s = await born({ slh: slhKeyFromPhrase(phrase, 0) }, 2n);
  const r = await op(s, { kind: "execute", calls: [funds.sendEth(to(), 1n)] });
  assert.equal(r.op.hssIndex, undefined);
  const st = await lockV2Status(f.client, s.address);
  assert.ok(st.installed && st.slhDsa && !st.hss && st.keys.left === undefined);
});

test("a vault with both post-quantum keys signs with the wallet key, SLH-DSA and HSS", async () => {
  t = await born({ hss: hssKey(1), slh: slhKeyFromPhrase(phrase, 1) }, 3n);
  const r = await op(t, { kind: "execute", calls: [funds.sendEth(to(), 1n)] });
  assert.equal(r.op.hssIndex, 0);
  assert.equal(r.op.verificationGasLimit, 2_500_000n);
});

test("calls Lock v2 refuses, taints, or keys that are not the vault's are never signed", async () => {
  const removeLock: RootCall = { kind: "uninstallModule", moduleType: 1n, module: mortise.lockV2, deInitData: "0x" };
  assert.equal(reviewLockV2Call(h.address, removeLock).taints, true);
  assert.throws(() => encodeRootCall(removeLock), /no way in/);
  const taint: RootCall = { kind: "installModule", moduleType: 2n, module: mortise.subVaults, initData: encodeAbiParameters([{ type: "address" }], [owner().address]) };
  assert.deepEqual(reviewLockV2Call(h.address, taint), { allowed: true, taints: true });
  // The first lock's signer is not in Lock v2's module set.
  assert.equal(reviewLockV2Call(h.address, { kind: "installModule", moduleType: 1n, module: mortise.quantumSigner, initData: "0x" }).taints, true);
  assert.equal(reviewLockV2Call(h.address, lockV2.installSigner()).taints, false);
  const next = (await lockV2KeysOf(f.client, h.address)).nextIndex;
  await assert.rejects(op(h, taint), /tainted/);
  await assert.rejects(op(h, { kind: "execute", calls: [{ to: h.address, data: "0xe9ae5c53" }] }), /refuses/);
  await assert.rejects(op(h, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { hss: hssKey(1) } }), /not the vault's current key/);
  await assert.rejects(op(h, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { hss: h.keys.hss!, slh: slhKeyFromPhrase(phrase, 0) } }), /holds no SLH-DSA key/);
  await assert.rejects(op(s, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { slh: slhKeyFromPhrase(phrase, 9) } }), /not the vault's current key/);
  await assert.rejects(op(t, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { hss: t.keys.hss! } }), /pass keys.slh/);
  assert.equal((await lockV2KeysOf(f.client, h.address)).nextIndex, next);
  // Key changes are the calls that may use an HSS key's last indices; a batch never is.
  assert.equal(isLockV2KeyChange(lockV2.cancelKeys(), "0x0000000000000000000000000000000000000000"), true);
  const cancel: RootCall = lockV2.cancelKeys();
  assert.ok(cancel.kind === "single");
  assert.equal(isLockV2KeyChange({ kind: "execute", calls: [cancel.call] }, "0x0000000000000000000000000000000000000000"), false);
});

test("new keys are proposed with proofs of possession, cancelled, proposed again and applied by anyone", async () => {
  const guardian = f.wallets[4]!;
  assert.equal((await op(s, { kind: "execute", calls: [lockV2.setGuardians([guardian.account.address], 1n, 7n * DAY)] })).res.success, true);

  // The first proposal: a new HSS key and a new SLH-DSA key, then cancelled by a guardian.
  const firstHss = hssKey(2);
  const firstSlh = slhKeyFromPhrase(phrase, 2);
  await initIndex(firstHss.store, { contract: s.address });
  const firstPq = pqKeys({ hss: firstHss.signer.publicKey(), slh: firstSlh.publicKey });
  const firstProof = await lockV2Possession(f.client, s.address, firstPq, { hss: firstHss, slh: firstSlh });
  await op(s, lockV2.proposeKeys(firstPq, firstProof));
  const pending = await lockV2PendingKeys(f.client, s.address);
  assert.ok(pending && pending.nextIndex === 1 && pending.pq.lmsId === firstPq.lmsId);
  // A key that only signed a proposal is already taken: no other vault may be born with it. The scan starts at Lock
  // v2's deploy block, so it runs on a fork of mainnet, not on a local chain whose blocks start at zero.
  if ((await f.client.getBlockNumber()) >= lockV2DeployBlock) {
    assert.deepEqual(await hssKeyHolders(f.client, firstPq.lmsId), [s.address]);
    await assert.rejects(born({ hss: hssKey(2) }, 9n), /already belongs/);
  } else console.log("# local chain below Lock v2's deploy block: the KeysProposed scan is checked on the mainnet fork");
  await cancelLockV2KeysAsGuardian(f.client, guardian, s.address);
  assert.equal(await lockV2PendingKeys(f.client, s.address), undefined);
  // The cancelled proof's leaf stays counted: a new proof, or a restore of the key, starts past it.
  assert.equal(await lockV2HssFloor(f.client, s.address, firstPq.lmsId, { fromBlock: 0n }), 1);

  // Proposed again with the same new HSS key: its record moves past the index the first proof used.
  const secondProof = await lockV2Possession(f.client, s.address, firstPq, { hss: firstHss, slh: firstSlh });
  const proposal = await op(s, lockV2.proposeKeys(firstPq, secondProof));
  assert.equal(proposal.op.hssIndex, undefined);
  const again = await lockV2PendingKeys(f.client, s.address);
  assert.equal(again?.nextIndex, 2);
  await assert.rejects(executeLockV2Keys(f.client, f.wallets[2]!, s.address));

  await f.test.increaseTime({ seconds: Number(3n * DAY + 60n) });
  await f.test.mine({ blocks: 1 });
  await executeLockV2Keys(f.client, f.wallets[2]!, s.address);
  const keys = await lockV2KeysOf(f.client, s.address);
  assert.equal(keys.pq.lmsId, firstPq.lmsId);
  assert.equal(keys.nextIndex, 2);
  assert.equal(await lockV2PendingKeys(f.client, s.address), undefined);

  // The new keys sign from the index after the proof; the old SLH-DSA key alone is refused before signing.
  const oldSlh = s.keys.slh!;
  s = { ...s, root: { ...s.root, pq: firstPq }, keys: { hss: firstHss, slh: firstSlh } };
  const r = await op(s, { kind: "execute", calls: [funds.sendEth(to(), 1n)] });
  assert.equal(r.op.hssIndex, 2);
  await assert.rejects(op(s, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { slh: oldSlh } }), /pass keys.hss/);
});

test("a vault not created yet has no known lock, and first-lock calls are never signed for a Lock v2 vault", async () => {
  const salt = 77n;
  const root: LockV2Root = { root: singleKeyRoot(owner().address), pq: pqKeys({ slh: slhKeyFromPhrase(phrase, 7).publicKey }) };
  const predicted = await predictLockV2Vault(f.client, root, salt);
  await assert.rejects(lockSetOf(f.client, predicted), /pass its lock set/);
  await assert.rejects(tankAddress(f.client, predicted), /pass its lock set/);
  assert.equal(await tankAddress(f.client, predicted, lockSets.v2), await f.client.readContract({ address: mortise.gasTanksV2, abi: gasTanksAbi, functionName: "tankAddress", args: [predicted] }));
  const next = (await lockV2KeysOf(f.client, h.address)).nextIndex;
  await assert.rejects(op(h, { kind: "execute", calls: [tank.setLimits(1n, 2n)] }), /belongs to the first lock/);
  await assert.rejects(op(h, { kind: "execute", calls: [exitTank.setLimits()] }), /belongs to the first lock/);
  assert.equal((await lockV2KeysOf(f.client, h.address)).nextIndex, next);
});

test("a key that signed a cancelled proof is never installed at once, and never by another vault", async () => {
  const guardian = f.wallets[4]!;
  await op(h, { kind: "execute", calls: [lockV2.setGuardians([guardian.account.address], 1n, 7n * DAY)] });
  const k = hssKey(4);
  await initIndex(k.store, { contract: h.address });
  const pq = pqKeys({ hss: k.signer.publicKey() });
  await op(h, lockV2.proposeKeys(pq, await lockV2Possession(f.client, h.address, pq, { hss: k })));
  await cancelLockV2KeysAsGuardian(f.client, guardian, h.address);
  assert.equal(await lockV2HssFloor(f.client, h.address, pq.lmsId, { fromBlock: 0n }), 1);
  if ((await f.client.getBlockNumber()) >= lockV2DeployBlock) {
    const next = (await lockV2KeysOf(f.client, h.address)).nextIndex;
    await assert.rejects(op(h, lockV2.setQuantumKey(pq.lmsId, pq.lmsRoot)), /proof of possession/);
    assert.equal((await lockV2KeysOf(f.client, h.address)).nextIndex, next);
  } else console.log("# local chain below Lock v2's deploy block: the setQuantumKey refusal is checked on the mainnet fork");
});

test("the HSS key is replaced at once with the phrase's next key, which signs from index zero", async () => {
  const next = hssKey(3);
  const r = await op(h, lockV2.setQuantumKey(next.signer.publicKey().quantumId, next.signer.publicKey().quantumRoot));
  assert.ok(r.op.hssIndex !== undefined);
  await initIndex(next.store, { contract: h.address });
  const old = h.keys.hss!;
  h = { ...h, keys: { hss: next } };
  const after_ = await op(h, { kind: "execute", calls: [funds.sendEth(to(), 1n)] });
  assert.equal(after_.op.hssIndex, 0);
  await assert.rejects(op(h, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { keys: { hss: old } }), /not the vault's current key/);
});

test("a Lock v2 vault's gas tank lives in the v2 tanks and pays its operations", async () => {
  const v2 = lockSets.v2;
  const addr = await createTank(f.client, f.wallets[0]!, t.address);
  assert.equal(addr, await f.client.readContract({ address: v2.gasTanks, abi: gasTanksAbi, functionName: "tankAddress", args: [t.address] }));
  assert.equal(addr, await tankAddress(f.client, t.address));
  await op(t, { kind: "execute", calls: [tank.setLimits(parseEther("0.01"), parseEther("0.05"), v2)] });
  await fillTank(f.client, f.wallets[0]!, t.address, parseEther("0.02"));
  const st0 = await tankStatus(f.client, t.address);
  assert.ok(st0.exists && st0.lockVersion === 2 && st0.perOpCap === parseEther("0.01"));

  const vaultBefore = await f.client.getBalance({ address: t.address });
  const paid = await op(t, { kind: "execute", calls: [funds.sendEth(to(), 1n)] }, { paymaster: tankPaymaster(f.client, t.address) });
  assert.equal(paid.op.paymaster, addr);
  assert.equal(await f.client.getBalance({ address: t.address }), vaultBefore - 1n, "the vault paid no gas");
  // The v2 tanks count Lock v2's own calls as the way back; the first lock's are not.
  assert.equal(isWayBack(wayBack(tank.unfreeze(v2)), addr, v2), true);
  assert.equal(isWayBack(wayBack(lockV2.cancelRecovery()), addr, v2), true);
  assert.equal(isWayBack(wayBack(tank.unfreeze()), addr, v2), false);
});

test("a Lock v2 vault's exit tank lives in the v2 exit tanks", async () => {
  const addr = await createExitTank(f.client, f.wallets[0]!, t.address);
  assert.equal(addr, await exitTankAddress(f.client, t.address, lockSets.v2));
  const r = await op(t, { kind: "execute", calls: [exitTank.setLimits(undefined, undefined, lockSets.v2)] });
  assert.equal(r.res.success, true);
  assert.equal(exitTank.removeGuardians(true, lockSets.v2).to, mortise.lockV2);
});

// The first admin vault, on the first lock.
const FIRST_LOCK_VAULT: Address = "0x9bdCCA0aF92c41f539D1EB75B9534cdAcE5248B4";
const isLocked = (check: Address, vault: Address) => f.client.readContract({ address: check, abi: quantumCheckV2Abi, functionName: "isLocked", args: [vault] });

test("Lock v2's check counts only Lock v2 guardians, and a first-lock vault is never named one", async () => {
  assert.equal(lockSets.v2.check, mortise.lockV2CheckV2);
  assert.equal(await f.client.readContract({ address: mortise.lockV2CheckV2, abi: quantumCheckV2Abi, functionName: "FIRST_CHECK" }), zeroAddress);
  const g2 = await born({ slh: slhKeyFromPhrase(phrase, 10) }, 30n);
  const x = await born({ slh: slhKeyFromPhrase(phrase, 11) }, 31n);
  await assert.rejects(op(x, { kind: "execute", calls: [lockV2.setGuardians([FIRST_LOCK_VAULT], 1n, 7n * DAY)] }), /first-lock vault/);
  await assert.rejects(op(x, { kind: "execute", calls: [lockV2.setGuardians([g2.address, FIRST_LOCK_VAULT], 1n, 7n * DAY)] }), /first-lock vault/);
  await op(x, { kind: "execute", calls: [lockV2.setGuardians([g2.address], 1n, 7n * DAY)] });
  assert.equal(await isLocked(mortise.lockV2CheckV2, x.address), true);
  const st = await lockV2Status(f.client, x.address);
  assert.ok(st.installed && st.locked);

  // Named outside the SDK, a first-lock guardian leaves the vault reported locked by the first instance only.
  await f.test.impersonateAccount({ address: x.address });
  const hash = await f.wallets[0]!.sendTransaction({ account: x.address, to: mortise.lockV2, data: encodeFunctionData({ abi: quantumLockV2Abi, functionName: "setGuardians", args: [[FIRST_LOCK_VAULT], 1n, 7n * DAY] }) });
  await f.test.stopImpersonatingAccount({ address: x.address });
  assert.equal((await f.client.waitForTransactionReceipt({ hash })).status, "success");
  assert.equal(await isLocked(mortise.lockV2Check, x.address), true);
  assert.equal(await isLocked(mortise.lockV2CheckV2, x.address), false);
  const after_ = await lockV2Status(f.client, x.address);
  assert.ok(after_.installed && !after_.locked);
});

test("a first-lock guardian is refused when scheduled on the timelock too", async () => {
  const z = await born({ slh: slhKeyFromPhrase(phrase, 14) }, 33n);
  await createTank(f.client, f.wallets[0]!, z.address);
  await op(z, { kind: "execute", calls: [tank.setLimits(parseEther("0.01"), parseEther("0.05"), lockSets.v2), lockV2.setPaymasterOnly(true)] });
  await fillTank(f.client, f.wallets[0]!, z.address, parseEther("0.02"));
  const paymaster = tankPaymaster(f.client, z.address);
  await op(z, lockV2Timelock.install(86_400, [to()]), { paymaster });
  assert.equal(await f.client.readContract({ address: z.address, abi: safe7579Abi, functionName: "getActiveHook" }), mortise.lockV2Timelock);
  const setFirst = lockV2.setGuardians([FIRST_LOCK_VAULT], 1n, 7n * DAY);
  await assert.rejects(op(z, { kind: "execute", calls: [lockV2Timelock.schedule({ kind: "single", call: setFirst })] }, { paymaster }), /first-lock vault/);
  await assert.rejects(
    op(z, { kind: "execute", calls: [lockV2Timelock.schedule({ kind: "execute", calls: [funds.sendEth(to(), 1n), setFirst] })] }, { paymaster }),
    /first-lock vault/,
  );
  // An uninstallModule of a module type outside 1 to 4 is refused when it is scheduled too, on its own, inside an
  // execute, or one schedule further down; nothing is sent.
  const odd = encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [9n, mortise.gate, "0x"] });
  const sched = (later: RootCall) => op(z, { kind: "execute", calls: [lockV2Timelock.schedule(later)] }, { paymaster });
  const lockNonce = () => f.client.readContract({ address: external.safe7579, abi: safe7579Abi, functionName: "getNonce", args: [z.address, mortise.lockV2] });
  const nonce = await lockNonce();
  await assert.rejects(sched({ kind: "uninstallModule", moduleType: 0n, module: mortise.subVaults, deInitData: "0x" }), /module type 0/);
  await assert.rejects(sched({ kind: "single", call: { to: z.address, data: odd } }), /module type 9/);
  await assert.rejects(sched({ kind: "execute", calls: [funds.sendEth(to(), 1n), { to: z.address, data: odd }] }), /module type 9/);
  await assert.rejects(sched({ kind: "execute", calls: [lockV2Timelock.schedule({ kind: "uninstallModule", moduleType: 8n, module: mortise.gate, deInitData: "0x" })] }), /module type 8/);
  // The locked builder keeps Aave borrowing and the Aave adapter apart too: giving an actor the adapter and borrowing
  // on its pool in one operation is refused before anything is signed.
  const pool = await aaveV3Pool(f.client);
  const borrow = { to: pool, value: 0n, data: encodeFunctionData({ abi: parseAbi(["function borrow(address,uint256,uint256,uint16,address)"]), functionName: "borrow", args: [external.weth, 1n, 2n, 0, z.address] }) };
  await assert.rejects(
    op(z, { kind: "execute", calls: [gate.setAdapterAccess(f.accounts[3]!.address, mortise.aaveV3, true), borrow] }, { paymaster }),
    /Mortise keeps Aave borrowing and the Aave adapter apart/,
  );
  assert.equal(await lockNonce(), nonce);
});

test("a guardian never approves a recovery that names a key the vault held", async () => {
  const guardian = f.wallets[5]!;
  const y = await born({ hss: hssKey(10), slh: slhKeyFromPhrase(phrase, 12) }, 32n);
  await op(y, { kind: "execute", calls: [lockV2.setGuardians([guardian.account.address], 1n, 7n * DAY)] });
  const fresh = { hss: hssKey(11).signer.publicKey(), slh: slhKeyFromPhrase(phrase, 13).publicKey };
  const next = (pq: ReturnType<typeof pqKeys>): LockV2Root => ({ root: singleKeyRoot(f.accounts[3]!.address), pq });
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(y.root.pq)), /held HSS key/);
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys({ hss: y.keys.hss!.signer.publicKey(), slh: fresh.slh }))), /held HSS key/);
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys({ hss: fresh.hss, slh: y.keys.slh!.publicKey }))), /held SLH-DSA key/);
  // A key of the pending proposal, then the same key once that proposal is cancelled (it signed a proof here).
  const proposed = hssKey(11);
  await initIndex(proposed.store, { contract: y.address });
  const change = pqKeys({ hss: proposed.signer.publicKey(), slh: y.keys.slh!.publicKey });
  await op(y, lockV2.proposeKeys(change, await lockV2Possession(f.client, y.address, change, { hss: proposed })));
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys(fresh))), /pending key change/);
  await op(y, lockV2.cancelKeys());
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys(fresh))), /proof of possession/);
  // A key another vault holds.
  await assert.rejects(approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys({ hss: hssKey(1).signer.publicKey(), slh: fresh.slh }))), /already belongs/);
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "hasPendingRecovery", args: [y.address] }), false);
  const unused = { hss: hssKey(15).signer.publicKey(), slh: fresh.slh };
  await approveLockV2Recovery(f.client, guardian, y.address, next(pqKeys(unused)));
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "hasPendingRecovery", args: [y.address] }), true);
  await assert.rejects(executeLockV2Recovery(f.client, f.wallets[0]!, y.address, next(y.root.pq)), /held HSS key/);
  // The approved recovery, with keys new to the vault, applies once the delay has passed.
  await f.test.increaseTime({ seconds: Number(7n * DAY) + 1 });
  await f.test.mine({ blocks: 1 });
  await executeLockV2Recovery(f.client, f.wallets[0]!, y.address, next(pqKeys(unused)));
  const applied = (await lockV2KeysOf(f.client, y.address)).pq;
  assert.equal(applied.lmsId.toLowerCase(), pqKeys(unused).lmsId.toLowerCase());
  assert.equal(applied.keyHash.toLowerCase(), pqKeys(unused).keyHash.toLowerCase());
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "hasPendingRecovery", args: [y.address] }), false);
});

test("uninstallModule of a module type outside 1 to 4 is never signed", async () => {
  const next = (await lockV2KeysOf(f.client, h.address)).nextIndex;
  await assert.rejects(op(h, { kind: "uninstallModule", moduleType: 0n, module: mortise.subVaults, deInitData: "0x" }), /module type 0/);
  await assert.rejects(op(h, { kind: "uninstallModule", moduleType: 8n, module: mortise.gate, deInitData: "0x" }), /module type 8/);
  const pre = encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [9n, mortise.gate, "0x"] });
  await assert.rejects(op(h, { kind: "execute", calls: [funds.sendEth(to(), 1n), { to: h.address, data: pre }] }), /module type 9/);
  await assert.rejects(op(h, { kind: "single", call: { to: h.address, data: pre } }), /module type 9/);
  assert.equal((await lockV2KeysOf(f.client, h.address)).nextIndex, next);
  assert.doesNotThrow(() => assertLockedUninstallTypes(h.address, { kind: "uninstallModule", moduleType: 2n, module: mortise.gate, deInitData: "0x" }));
});
