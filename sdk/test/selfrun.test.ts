// The self-run vault on an anvil fork: an agent holds the root of a Lock v2 vault, with every setting made before
// Lock v2's timelock goes on (14 days), a human guardian (7 days), the human as pause watcher and as the only
// withdrawal destination. Tightening, pausing and withdrawing to the human run at once; widening and Bellwether
// changes wait for the delay. A thief holding the agent's keys schedules a transfer to itself; the guardian
// replaces the keys after 7 days, the old keys no longer validate, and the new keys cancel the thief's schedule.
// Run with FORK_RPC set. The tests run in order and share the vault: when one fails, read the first failure.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { decodeAbiParameters, encodeAbiParameters, encodeFunctionData, hexToBytes, keccak256, parseEther, parseUnits, type Address, type Hex } from "viem";
import {
  HssSigner,
  SLH,
  approveLockV2Recovery,
  bellwetherGuardAbi,
  buildLockV2RootOp,
  createLockV2Vault,
  createTank,
  decodeMortiseError,
  encodeLockV2Root,
  encodeRootCall,
  encodeRootSignature,
  ecdsaRootSigner,
  executeLockV2Recovery,
  fillTank,
  funds,
  gate,
  gateAbi,
  generateQuantumPhrase,
  hssKeyFromPhrase,
  initIndex,
  lockSets,
  lockV2,
  lockV2KeysOf,
  lockV2Timelock,
  mortise,
  mortiseErrorName,
  opId,
  packUserOp,
  pauseGuard,
  pauseGuardAbi,
  pqKeys,
  quantumLockV2Abi,
  safe7579Abi,
  sendUserOpDirect,
  simulateRootCall,
  singleKeyRoot,
  slhKeyFromPhrase,
  slhSign,
  tank,
  tankPaymaster,
  tankStatus,
  timelockAbi,
  userOpHash,
  type Call,
  type HssIndexStore,
  type LockV2Keys,
  type LockV2Root,
  type RootCall,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";
import { startFork } from "./fork.ts";

const DAY = 86_400n;
const TIMELOCK_DAYS = 14n;
const RECOVERY_DAYS = 7n;
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";

let f: Awaited<ReturnType<typeof startFork>>;
let dir: string;
let phrase: string;
before(async () => {
  f = await startFork();
  dir = mkdtempSync(join(tmpdir(), "mortise-selfrun-"));
  phrase = generateQuantumPhrase();
});
after(() => {
  f?.stop();
  if (dir) rmSync(dir, { recursive: true, force: true });
});

const agentRoot = () => f.accounts[1]!;
const human = () => f.accounts[5]!;
const work = () => f.accounts[3]!.address;
const thief = () => f.accounts[4]!.address;
const stranger = () => f.accounts[6]!.address;
const hssKey = (from: string, n: number) => {
  const signer = new HssSigner(hssKeyFromPhrase(from, n));
  return { signer, store: fileIndexStore(join(dir, `keys-${signer.publicKey().quantumId}`), signer.publicKey().quantumId) as HssIndexStore };
};
const now = async () => (await f.client.getBlock()).timestamp;
const advance = async (seconds: bigint) => {
  await f.test.increaseTime({ seconds: Number(seconds) });
  await f.test.mine({ blocks: 1 });
};

interface Holder {
  root: LockV2Root;
  keys: LockV2Keys;
  ecdsa: ReturnType<typeof agentRoot>;
}
let vault: Address;
let agent: Holder;

// The tank pays only within the UTC day its data names and refuses in the day's last minutes; keep every paid
// operation clear of midnight. Moving the clock forward only helps the time checks that follow.
async function clearOfMidnight() {
  // A fresh block first, so the margin is measured from the chain's current time. 2,000 s crosses midnight from
  // within its last 1,800 s and stays below the hour of margin the delay checks keep.
  await f.test.mine({ blocks: 1 });
  if (DAY - ((await now()) % DAY) < 1_800n) await advance(2_000n);
}

async function op(h: Holder, call: RootCall, paymaster = true) {
  if (paymaster) await clearOfMidnight();
  const built = await buildLockV2RootOp(f.client, vault, call, {
    root: h.root.root,
    signers: [ecdsaRootSigner(0, h.ecdsa)],
    keys: h.keys,
    ...(paymaster ? { paymaster: tankPaymaster(f.client, vault, { set: lockSets.v2 }) } : {}),
  });
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, built);
  assert.equal(res.success, true, `userOp failed: ${res.revertReason}`);
}
const exec = (...calls: Call[]): RootCall => ({ kind: "execute", calls });
// A Lock v2 op signature: the root's signature, the HSS signature, the SLH-DSA public key, the SLH-DSA signature.
const SIGNATURE = [{ type: "bytes" }, { type: "bytes" }, { type: "bytes" }, { type: "bytes" }] as const;
const bytesHex = (b: Uint8Array): Hex => `0x${Buffer.from(b).toString("hex")}`;
/** The operation was refused by the vault's hook, the timelock, with the given error. */
const refusedByTimelock = (expected: "NotScheduled" | "NotReady") => (err: unknown) => {
  const e = err as { name?: string; source?: string; message?: string; data?: `0x${string}` };
  assert.equal(e.name, "RootCallError", String(err));
  assert.equal(e.source, "hook", `refused by the hook, not elsewhere: ${e.message}`);
  assert.equal(e.data && decodeMortiseError(e.data)?.name, expected, `the timelock's reason: ${e.message}`);
  return true;
};
const notScheduled = refusedByTimelock("NotScheduled");
const notReady = refusedByTimelock("NotReady");
const isTainted = () => f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isTainted", args: [vault] });
const capOf = async () => (await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "cap", args: [vault, work(), USDG] })).limit;
const levelOf = () => f.client.readContract({ address: mortise.bellwetherGuard, abi: bellwetherGuardAbi, functionName: "levelOf", args: [vault] });
const setLevel = (level: number): Call => ({
  to: mortise.bellwetherGuard,
  value: 0n,
  data: encodeFunctionData({ abi: bellwetherGuardAbi, functionName: "setLevel", args: [level] }),
});

test("the agent sets up its own vault with every setting before the 14-day timelock", async () => {
  const hss = hssKey(phrase, 0);
  const slh = slhKeyFromPhrase(phrase, 0);
  const root: LockV2Root = { root: singleKeyRoot(agentRoot().address), pq: pqKeys({ hss: hss.signer.publicKey(), slh: slh.publicKey }) };
  agent = { root, keys: { hss, slh }, ecdsa: agentRoot() };
  vault = await createLockV2Vault(f.client, f.wallets[1]!, root, 0n);
  await f.client.waitForTransactionReceipt({ hash: await f.wallets[1]!.sendTransaction({ to: vault, value: parseEther("1") }) });
  await initIndex(hss.store, { contract: vault });
  await createTank(f.client, f.wallets[1]!, vault);

  // Lock v2 refuses a recovery delay shorter than 7 days.
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "MIN_RECOVERY_DELAY" }), RECOVERY_DAYS * DAY);
  await assert.rejects(simulateRootCall(f.client, vault, encodeRootCall(exec(lockV2.setGuardians([human().address], 1n, RECOVERY_DAYS * DAY - 1n)))), (err) => {
    const e = err as { name?: string; source?: string; data?: Hex };
    assert.equal(e.name, "RootCallError", String(err));
    assert.equal(e.source, "call", String(err));
    assert.equal(e.data && decodeMortiseError(e.data)?.name, "InvalidGuardians", String(err));
    return true;
  });

  const until = (await now()) + 365n * DAY;
  await op(
    agent,
    exec(
      tank.setLimits(parseEther("0.01"), parseEther("0.05"), lockSets.v2),
      lockV2.setGuardians([human().address], 1n, RECOVERY_DAYS * DAY),
      gate.setPauser(mortise.pauseGuard),
      pauseGuard.setWatcher(human().address, true),
      pauseGuard.setWatcher(mortise.bellwetherGuard, true),
      setLevel(2),
      gate.setAgent(work(), until),
      gate.setCap(work(), USDG, parseUnits("100", 6), 30n * DAY),
      lockV2.setPaymasterOnly(true),
    ),
    false,
  );
  await fillTank(f.client, f.wallets[1]!, vault, parseEther("0.03"));
  await op(agent, lockV2Timelock.install(Number(TIMELOCK_DAYS * DAY), [human().address]));

  assert.equal(await f.client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" }), mortise.lockV2Timelock);
  assert.equal(BigInt(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "delayOf", args: [vault] })), TIMELOCK_DAYS * DAY);
  assert.equal(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "isDestination", args: [vault, human().address] }), true);
  assert.equal(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "isDestination", args: [vault, thief()] }), false);
  assert.equal(await levelOf(), 2);
  assert.equal(await f.client.readContract({ address: mortise.pauseGuard, abi: pauseGuardAbi, functionName: "isWatcher", args: [vault, human().address] }), true);
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isAgent", args: [vault, work()] }), true);
  assert.equal(await capOf(), parseUnits("100", 6));
  const [guardians, threshold, delay] = await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "guardiansOf", args: [vault] });
  assert.deepEqual(guardians.map((a) => a.toLowerCase()), [human().address.toLowerCase()]);
  assert.equal(threshold, 1n);
  assert.equal(delay, RECOVERY_DAYS * DAY);
  assert.equal(await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isPaymasterOnly", args: [vault] }), true);
  assert.equal((await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "pauser", args: [vault] })).toLowerCase(), mortise.pauseGuard.toLowerCase());
  assert.equal(await f.client.readContract({ address: mortise.pauseGuard, abi: pauseGuardAbi, functionName: "isWatcher", args: [vault, mortise.bellwetherGuard] }), true);
  const t = await tankStatus(f.client, vault, lockSets.v2);
  assert.ok(t.exists && t.perOpCap === parseEther("0.01") && t.dailyCap === parseEther("0.05"), "tank limits set");
  assert.equal(await isTainted(), false);
});

test("tightening and withdrawing to the human run at once; widening, other recipients and Bellwether changes wait", async () => {
  await op(agent, exec(gate.setCap(work(), USDG, parseUnits("50", 6), 30n * DAY)));
  assert.equal(await capOf(), parseUnits("50", 6), "lowering the cap runs at once");

  const humanBefore = await f.client.getBalance({ address: human().address });
  await op(agent, exec(funds.sendEth(human().address, 1n)));
  assert.equal(await f.client.getBalance({ address: human().address }), humanBefore + 1n, "a withdrawal to the human runs at once");

  await assert.rejects(op(agent, exec(funds.sendEth(stranger(), 1n))), notScheduled);
  await assert.rejects(op(agent, exec(gate.setCap(work(), USDG, parseUnits("200", 6), 30n * DAY))), notScheduled);
  await assert.rejects(op(agent, exec(setLevel(1))), notScheduled);
  await assert.rejects(op(agent, exec(lockV2.cancelRecovery())), notScheduled);
  await assert.rejects(op(agent, exec(lockV2Timelock.setDestination(stranger(), true))), notScheduled);

  // The same refusal on chain: an op that skips the SDK's simulation is included, and its call fails in the hook.
  await clearOfMidnight();
  const direct = await buildLockV2RootOp(f.client, vault, exec(funds.sendEth(stranger(), 1n)), {
    root: agent.root.root,
    signers: [ecdsaRootSigner(0, agent.ecdsa)],
    keys: agent.keys,
    paymaster: tankPaymaster(f.client, vault, { set: lockSets.v2 }),
    gas: { callGasLimit: 200_000n },
  });
  const strangerBefore = await f.client.getBalance({ address: stranger() });
  const res = await sendUserOpDirect(f.client, f.wallets[0]!, direct);
  assert.equal(res.success, false, "the unscheduled transfer failed on chain");
  // The hook's refusal comes back through Safe7579 as ExecutionFailed; running out of gas would return no data.
  assert.ok(["ExecutionFailed", "NotScheduled"].includes(String(res.revertReason && decodeMortiseError(res.revertReason)?.name)), `refused by the hook: ${res.revertReason}`);
  assert.equal(await f.client.getBalance({ address: stranger() }), strangerBefore);
  assert.equal(await capOf(), parseUnits("50", 6));
  assert.equal(await levelOf(), 2);
});

test("a widening the agent schedules runs only after 14 days", async () => {
  const later = exec(gate.setCap(work(), USDG, parseUnits("200", 6), 30n * DAY));
  await op(agent, exec(lockV2Timelock.schedule(later)));
  const readyAt = await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [vault, opId(later)] });
  const t = await now();
  assert.ok(BigInt(readyAt) >= t + TIMELOCK_DAYS * DAY - 60n && BigInt(readyAt) <= t + TIMELOCK_DAYS * DAY, `ready ${TIMELOCK_DAYS} days after scheduling (${readyAt}, now ${t})`);
  await assert.rejects(op(agent, later), notReady);
  await advance(BigInt(readyAt) - (await now()) - 3_600n);
  await assert.rejects(op(agent, later), notReady);
  await advance(3_700n);
  await op(agent, later);
  assert.equal(await capOf(), parseUnits("200", 6), "the scheduled widening ran after the delay");
});

test("a thief with the agent's keys schedules a transfer; the guardian replaces the keys first and the old keys stop validating", async () => {
  const steal = exec(funds.sendEth(thief(), parseEther("0.5")));
  await op(agent, exec(lockV2Timelock.schedule(steal)));
  const readyOf = async () => BigInt(await f.client.readContract({ address: mortise.lockV2Timelock, abi: timelockAbi, functionName: "readyAtOf", args: [vault, opId(steal)] }));
  const stolenReady = await readyOf();
  const thiefBefore = await f.client.getBalance({ address: thief() });

  // A signature check only: the thief signs an op with the agent's keys (gas given, so nothing is simulated), and
  // Lock v2's validateUserOp is asked whether it accepts it. The lock accepts it now.
  await clearOfMidnight();
  const stealOp = await buildLockV2RootOp(f.client, vault, steal, {
    root: agent.root.root,
    signers: [ecdsaRootSigner(0, agent.ecdsa)],
    keys: agent.keys,
    paymaster: tankPaymaster(f.client, vault, { set: lockSets.v2 }),
    gas: { callGasLimit: 200_000n },
  });
  const hash = await userOpHash(f.client, stealOp);
  const validates = async (signature: Hex = stealOp.signature) =>
    (await f.client.simulateContract({ account: vault, address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "validateUserOp", args: [packUserOp({ ...stealOp, signature }), hash] })).result;
  assert.equal(await validates(), 0n, "the agent's keys sign for the vault before the recovery");

  // The human sees the schedule and starts recovery to new keys: a new wallet key, and post-quantum keys from a new
  // phrase the thief does not hold.
  await advance(3_600n);
  const phrase2 = generateQuantumPhrase();
  const hss2 = hssKey(phrase2, 0);
  const slh2 = slhKeyFromPhrase(phrase2, 0);
  const newRoot: LockV2Root = { root: singleKeyRoot(f.accounts[2]!.address), pq: pqKeys({ hss: hss2.signer.publicKey(), slh: slh2.publicKey }) };
  await approveLockV2Recovery(f.client, f.wallets[5]!, vault, newRoot);
  const approvedAt = await now();
  const rec = await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "recoveryOf", args: [vault, keccak256(encodeLockV2Root(newRoot))] });
  assert.equal(rec.readyAt, approvedAt + RECOVERY_DAYS * DAY, "the recovery waits exactly the 7-day delay");
  // The thief cannot cancel the recovery at once, and it cannot be applied early.
  await assert.rejects(op(agent, exec(lockV2.cancelRecovery())), notScheduled);
  await advance(rec.readyAt - (await now()) - 3_600n);
  await assert.rejects(executeLockV2Recovery(f.client, f.wallets[0]!, vault, newRoot), (e) => {
    assert.equal(mortiseErrorName(e), "RecoveryNotReady", String(e));
    return true;
  });

  await advance(3_700n);
  assert.ok((await now()) < stolenReady, "the recovery is ready before the thief's schedule");
  assert.equal(await validates(), 0n, "the old keys still sign right before the recovery");
  await executeLockV2Recovery(f.client, f.wallets[0]!, vault, newRoot);
  const keys = await lockV2KeysOf(f.client, vault);
  assert.equal(keys.pq.keyHash.toLowerCase(), newRoot.pq.keyHash.toLowerCase(), "the vault has the new SLH-DSA key");
  assert.equal(keys.pq.lmsRoot.toLowerCase(), newRoot.pq.lmsRoot.toLowerCase(), "the vault has the new HSS key");
  const [members, threshold] = await f.client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "rootOf", args: [vault] });
  assert.equal(threshold, 1n);
  assert.deepEqual(members.map((m) => m.signer.toLowerCase()), [f.accounts[2]!.address.toLowerCase()], "the vault has the new wallet key");
  assert.equal(await validates(), 1n, "the agent's old keys no longer sign for the vault");

  // Each old key is refused on its own: the same op signed with the new keys passes, and swapping in any one old
  // piece fails. The HSS index 100 is far past what the new key's store hands out below.
  const [oldKeys, oldHss, oldSlhKey, oldSlhSig] = decodeAbiParameters(SIGNATURE, stealOp.signature);
  const newKeys = encodeRootSignature(newRoot.root, [{ index: 0, signature: await ecdsaRootSigner(0, f.accounts[2]!).sign(hash) }]);
  const newHss = bytesHex(hss2.signer.sign(100, hexToBytes(hash)));
  const newSlhSig = slhSign(slh2, hexToBytes(hash), SLH.opContext);
  const sig = (k: Hex, h: Hex, sk: Hex, ss: Hex) => encodeAbiParameters(SIGNATURE, [k, h, sk, ss]);
  assert.equal(await validates(sig(newKeys, newHss, slh2.publicKey, newSlhSig)), 0n, "the new keys sign for the vault");
  assert.equal(await validates(sig(oldKeys, newHss, slh2.publicKey, newSlhSig)), 1n, "the old wallet key is refused");
  assert.equal(await validates(sig(newKeys, newHss, oldSlhKey, oldSlhSig)), 1n, "the old SLH-DSA key is refused");
  assert.equal(await validates(sig(newKeys, oldHss, slh2.publicKey, newSlhSig)), 1n, "the old HSS key is refused");

  // The thief's schedule matures: the timelock would now let the transfer through, so only a root signature,
  // which the thief no longer has, can run it.
  await advance(stolenReady - (await now()) + 60n);
  assert.equal(await readyOf(), stolenReady, "the schedule is mature and still recorded");
  await simulateRootCall(f.client, vault, encodeRootCall(steal));
  assert.equal(await validates(), 1n, "the old keys still fail once the schedule matures");

  // The new keys cancel every schedule, tighten at once, and the human pauses the agent at once; unpausing waits.
  await initIndex(hss2.store, { contract: vault });
  const recovered: Holder = { root: newRoot, keys: { hss: hss2, slh: slh2 }, ecdsa: f.accounts[2]! };
  await op(recovered, exec(lockV2Timelock.cancelAll()));
  assert.equal(await readyOf(), 0n, "the thief's schedule is gone");
  await assert.rejects(simulateRootCall(f.client, vault, encodeRootCall(steal)), notScheduled);
  await op(recovered, exec(gate.setCap(work(), USDG, parseUnits("10", 6), 30n * DAY)));
  assert.equal(await capOf(), parseUnits("10", 6));
  const pause = await f.wallets[5]!.writeContract({ address: mortise.pauseGuard, abi: pauseGuardAbi, functionName: "pause", args: [vault] });
  assert.equal((await f.client.waitForTransactionReceipt({ hash: pause })).status, "success");
  assert.equal(await f.client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "isPaused", args: [vault] }), true, "the human paused the agent at once");
  await assert.rejects(op(recovered, exec(gate.unpause())), notScheduled);
  assert.equal(await f.client.getBalance({ address: thief() }), thiefBefore, "the thief received nothing");
  assert.equal(await isTainted(), false);
});
