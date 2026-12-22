import {
  bytesToHex,
  decodeAbiParameters,
  decodeFunctionData,
  encodeAbiParameters,
  encodeFunctionData,
  hexToBytes,
  toFunctionSelector,
  zeroAddress,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { accountAbi, entryPointAbi, factoryAbi, quantumCheckV2Abi, quantumLockV2Abi, safe7579Abi } from "./abis.ts";
import { external, lockSets, lockV2DeployBlock, mortise, type LockSet } from "./addresses.ts";
import { HSS, type HssSigner } from "./hss.ts";
import { headBlock, reserveIndex, type HssIndexStore } from "./hssIndex.ts";
import { assertKeyFree } from "./quantum.ts";
import { restoreState, type RestoreCounter } from "./restore.ts";
import { contractSaidNo } from "./reverted.ts";
import { encodeRootSignature, type Root, type RootMember } from "./root.ts";
import { SLH, slhKeyHash, slhSign, type SlhKey } from "./slh.ts";
import {
  applyBundlerGas,
  assertLockedUninstallTypes,
  assertScheduledUninstallTypes,
  dummyRootSignature,
  encodeRootCall,
  keysAllowance,
  MODULE_TYPE,
  simulateRootCall,
  userOpHash,
  type Call,
  type RootCall,
  type RootOpOptions,
  type UserOperation,
} from "./userop.ts";
import { assertAaveV3Separation, assertSafeGrants } from "./review.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

const ZERO16: Hex = "0x00000000000000000000000000000000";
const ZERO32: Hex = "0x0000000000000000000000000000000000000000000000000000000000000000";

/** A vault's post-quantum keys on Lock v2: an HSS key, a stateless key (verifier and keccak of its public key), or both. */
export interface PqKeys {
  lmsId: Hex;
  lmsRoot: Hex;
  verifier: Address;
  keyHash: Hex;
}

/** A Lock v2 root: the keys (one to ten ECDSA signers or passkeys, with a threshold) and the post-quantum keys. */
export interface LockV2Root {
  root: Root;
  pq: PqKeys;
}

/** The PqKeys of an HSS public key, an SLH-DSA public key, or both. */
export function pqKeys(o: { hss?: { quantumId: Hex; quantumRoot: Hex }; slh?: Hex }): PqKeys {
  if (!o.hss && !o.slh) throw new Error("Lock v2 needs an HSS key, an SLH-DSA key, or both");
  return {
    lmsId: o.hss?.quantumId ?? ZERO16,
    lmsRoot: o.hss?.quantumRoot ?? ZERO32,
    verifier: o.slh ? mortise.slhDsa128s : zeroAddress,
    keyHash: o.slh ? slhKeyHash(o.slh) : ZERO32,
  };
}

const hasHss = (pq: PqKeys) => BigInt(pq.lmsRoot) !== 0n;
const hasStateless = (pq: PqKeys) => !same(pq.verifier, zeroAddress);
const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

const MEMBERS = { type: "tuple[]", components: [{ name: "keyType", type: "uint8" }, { name: "signer", type: "address" }, { name: "x", type: "bytes32" }, { name: "y", type: "bytes32" }] } as const;
const PQ = { type: "tuple", components: [{ name: "lmsId", type: "bytes16" }, { name: "lmsRoot", type: "bytes32" }, { name: "verifier", type: "address" }, { name: "keyHash", type: "bytes32" }] } as const;
const PARTS = [{ type: "bytes" }, { type: "bytes" }, { type: "bytes" }] as const;

function members(root: Root) {
  const n = root.members.length;
  if (n < 1 || n > 10) throw new Error("a root has one to ten keys");
  if (!Number.isInteger(root.threshold) || root.threshold < 1 || root.threshold > n) throw new Error("the threshold must be between 1 and the number of keys");
  return root.members.map((m: RootMember) =>
    m.type === "ecdsa" ? { keyType: 1, signer: m.signer, x: ZERO32, y: ZERO32 } : { keyType: 2, signer: zeroAddress, x: m.x, y: m.y },
  );
}

function checkPq(pq: PqKeys) {
  if (!hasHss(pq) && !hasStateless(pq)) throw new Error("Lock v2 needs an HSS key, a stateless key, or both");
  if (hasHss(pq) !== (BigInt(pq.lmsId) !== 0n)) throw new Error("an HSS key needs both its identifier and its root");
  if (hasStateless(pq) !== (BigInt(pq.keyHash) !== 0n)) throw new Error("a stateless key needs both its verifier and its key hash");
}

/** The bytes Lock v2 takes as a root: abi.encode(Member[], uint256 threshold, PqKeys). */
export function encodeLockV2Root(r: LockV2Root): Hex {
  checkPq(r.pq);
  return encodeAbiParameters([MEMBERS, { type: "uint256" }, PQ], [members(r.root), BigInt(r.root.threshold), r.pq]);
}

/** The address of the Lock v2 vault for this root and salt, whether or not it exists yet. */
export function predictLockV2Vault(client: PublicClient, r: LockV2Root, salt: bigint): Promise<Address> {
  return client.readContract({ address: mortise.lockV2Factory, abi: factoryAbi, functionName: "predictVault", args: [encodeLockV2Root(r), salt] });
}

/**
 * Creates a vault born on Lock v2, in an ordinary transaction to its factory (anyone can pay for it), after checking
 * that no other contract ever held its HSS key. Returns its address.
 */
export async function createLockV2Vault(client: PublicClient, wallet: Wallet, r: LockV2Root, salt: bigint): Promise<Address> {
  const vault = await predictLockV2Vault(client, r, salt);
  if (hasHss(r.pq)) await assertKeyFree(client, r.pq.lmsId, vault);
  const hash = await wallet.writeContract({ address: mortise.lockV2Factory, abi: factoryAbi, functionName: "createVault", args: [encodeLockV2Root(r), salt] });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`createVault reverted in ${hash}`);
  return vault;
}

/**
 * Which lock set a vault answers to: Lock v2's when Lock v2 is installed as its validator, otherwise the first lock's.
 * A vault not created yet has no lock to read, so it is refused: pass its set explicitly. An RPC failure is thrown,
 * never read as the first lock.
 */
export async function lockSetOf(client: PublicClient, vault: Address): Promise<LockSet> {
  const code = await client.getCode({ address: vault });
  if (!code || code === "0x") throw new Error(`${vault} has no code yet, so its lock is unknown: pass its lock set (lockSets.v1 or lockSets.v2)`);
  try {
    const v2 = await client.readContract({ address: vault, abi: accountAbi, functionName: "isModuleInstalled", args: [MODULE_TYPE.validator, mortise.lockV2, "0x"] });
    return v2 ? lockSets.v2 : lockSets.v1;
  } catch (err) {
    // A contract that is not a Safe7579 account reverts: it holds neither lock.
    if (contractSaidNo(err)) return lockSets.v1;
    throw err;
  }
}

const call = (data: Hex): Call => ({ to: mortise.lockV2, data, value: 0n });
const single = (data: Hex): RootCall => ({ kind: "single", call: call(data) });
const fn = (functionName: string, args: readonly unknown[] = []) =>
  encodeFunctionData({ abi: quantumLockV2Abi, functionName, args } as Parameters<typeof encodeFunctionData>[0]);

/** Calls and root calls for a Lock v2 vault's root operations. */
export const lockV2 = {
  /** Replaces the keys and threshold; the post-quantum keys stay. Cancels any recovery and voids approved digests. */
  setMembers: (root: Root) => call(fn("setMembers", [members(root), BigInt(root.threshold)])),
  /**
   * Replaces the HSS key at once with one the vault never held, indices from zero. Only while no key change is
   * pending. A single call, so it may use the key's last indices, which only a key change may use.
   */
  setQuantumKey: (quantumId: Hex, quantumRoot: Hex): RootCall => single(fn("setQuantumKey", [quantumId, quantumRoot])),
  /** Proposes new post-quantum keys with their proofs of possession (lockV2Possession); applied after three days. */
  proposeKeys: (pq: PqKeys, possession: Hex): RootCall => single(fn("proposeKeys", [pq, possession])),
  /** Cancels the vault's pending key change. */
  cancelKeys: (): RootCall => single(fn("cancelKeys")),
  /** Approves (or withdraws) a digest for ERC-1271 through the Lock v2 signer; the vault signs nothing off chain. */
  approveDigest: (digest: Hex, approved: boolean) => call(fn("approveDigest", [digest, approved])),
  /** Guardians who can replace the root after `delay` seconds (7 to 90 days); an empty list removes recovery. */
  setGuardians: (guardians: Address[], threshold: bigint, delay: bigint) => call(fn("setGuardians", [guardians, threshold, delay])),
  cancelRecovery: () => call(fn("cancelRecovery")),
  setPaymasterOnly: (required: boolean) => call(fn("setPaymasterOnly", [required])),
  /** The Lock v2 signer as validator (ERC-1271 for approved digests). */
  installSigner: (): RootCall => ({ kind: "installModule", moduleType: MODULE_TYPE.validator, module: mortise.lockV2Signer, initData: "0x" }),
  /** The Lock v2 signer as static fallback for eip712Domain. */
  installSignerFallback: (): RootCall => ({
    kind: "installModule",
    moduleType: MODULE_TYPE.fallback,
    module: mortise.lockV2Signer,
    initData: encodeAbiParameters([{ type: "bytes4" }, { type: "bytes1" }, { type: "bytes" }], ["0x84b0196e", "0xfe", "0x"]),
  }),
};

async function sendLockV2(client: PublicClient, wallet: Wallet, functionName: string, args: readonly unknown[]): Promise<Hex> {
  const { request } = await client.simulateContract({ account: wallet.account, address: mortise.lockV2, abi: quantumLockV2Abi, functionName, args } as Parameters<PublicClient["simulateContract"]>[0]);
  const hash = await wallet.writeContract(request as Parameters<Wallet["writeContract"]>[0]);
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${functionName} reverted in ${hash}`);
  return hash;
}

/** Applies a vault's proposed keys once their delay has passed, within the window; anyone may send it. */
export function executeLockV2Keys(client: PublicClient, wallet: Wallet, vault: Address): Promise<Hex> {
  return sendLockV2(client, wallet, "executeKeys", [vault]);
}

/** A guardian of the vault cancels its pending key change. */
export function cancelLockV2KeysAsGuardian(client: PublicClient, guardian: Wallet, vault: Address): Promise<Hex> {
  return sendLockV2(client, guardian, "cancelKeysAsGuardian", [vault]);
}

/**
 * executeRecovery installs `next`'s post-quantum keys as new keys, and Lock v2 never installs a key twice on a vault,
 * the current one included: a recovery naming a key the vault ever held could be approved but never applied. Nor
 * may it name a key of the pending proposal, which anyone can apply first. A new HSS key starts again at index zero,
 * so it must never have signed for another contract, nor a proof of possession on this vault.
 */
export async function assertLockV2RecoveryKeysNew(client: PublicClient, vault: Address, pq: PqKeys): Promise<void> {
  const L = { address: mortise.lockV2, abi: quantumLockV2Abi } as const;
  const pending = await lockV2PendingKeys(client, vault);
  if (hasHss(pq)) {
    if (await client.readContract({ ...L, functionName: "isHssKeyUsed", args: [vault, pq.lmsId, pq.lmsRoot] })) {
      throw new Error(`the vault held HSS key ${pq.lmsId} before, so this recovery could never be applied; name the phrase's next HSS key`);
    }
    if (pending && same(pending.pq.lmsId, pq.lmsId)) throw new Error(`HSS key ${pq.lmsId} is in the vault's pending key change; name the phrase's next HSS key`);
    await assertKeyFree(client, pq.lmsId, vault);
    if ((await lockV2HssFloor(client, vault, pq.lmsId)) > 0) throw new Error(`HSS key ${pq.lmsId} signed a proof of possession on this vault; name the phrase's next HSS key`);
  }
  if (hasStateless(pq)) {
    if (await client.readContract({ ...L, functionName: "isStatelessKeyUsed", args: [vault, pq.verifier, pq.keyHash] })) {
      throw new Error(`the vault held SLH-DSA key ${pq.keyHash} before, so this recovery could never be applied; name the phrase's next SLH-DSA key`);
    }
    if (pending && same(pending.pq.verifier, pq.verifier) && same(pending.pq.keyHash, pq.keyHash)) {
      throw new Error(`SLH-DSA key ${pq.keyHash} is in the vault's pending key change; name the phrase's next SLH-DSA key`);
    }
  }
}

/** A guardian approves replacing a Lock v2 vault's root with `next`, whose post-quantum keys must be new to the vault. */
export async function approveLockV2Recovery(client: PublicClient, guardian: Wallet, vault: Address, next: LockV2Root): Promise<Hex> {
  await assertLockV2RecoveryKeysNew(client, vault, next.pq);
  return sendLockV2(client, guardian, "approveRecovery", [vault, encodeLockV2Root(next)]);
}

/** Applies an approved recovery of a Lock v2 vault once its delay has passed; anyone may send it. */
export async function executeLockV2Recovery(client: PublicClient, wallet: Wallet, vault: Address, next: LockV2Root): Promise<Hex> {
  await assertLockV2RecoveryKeysNew(client, vault, next.pq);
  return sendLockV2(client, wallet, "executeRecovery", [vault, encodeLockV2Root(next)]);
}

const SEL = {
  execute: toFunctionSelector("execute(bytes32,bytes)"),
  installModule: toFunctionSelector("installModule(uint256,address,bytes)"),
  uninstallModule: toFunctionSelector("uninstallModule(uint256,address,bytes)"),
  onInstall: toFunctionSelector("onInstall(bytes)"),
  onUninstall: toFunctionSelector("onUninstall(bytes)"),
  eip712Domain: toFunctionSelector("eip712Domain()"),
  schedule: toFunctionSelector("schedule(bytes)"),
  setQuantumKey: toFunctionSelector("setQuantumKey(bytes16,bytes32)"),
  proposeKeys: toFunctionSelector("proposeKeys((bytes16,bytes32,address,bytes32),bytes)"),
  cancelKeys: toFunctionSelector("cancelKeys()"),
  setGuardians: toFunctionSelector("setGuardians(address[],uint256,uint256)"),
};

const SCHEDULE_ABI = [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }] as const;
const EXECUTION = [
  { name: "target", type: "address" },
  { name: "value", type: "uint256" },
  { name: "callData", type: "bytes" },
] as const;

const selector = (data: Hex | undefined) => (data && data.length >= 10 ? (data.slice(0, 10).toLowerCase() as Hex) : "0x");

function knownModuleChange(c: { kind: "installModule" | "uninstallModule"; moduleType: bigint; module: Address; data: Hex }): boolean {
  // Removing Lock v2 itself marks the vault in its onUninstall and leaves it without a root, so it is never signed.
  if (c.kind === "uninstallModule") return !(c.moduleType === MODULE_TYPE.validator && same(c.module, mortise.lockV2));
  if (c.moduleType === MODULE_TYPE.executor) return same(c.module, mortise.gate) || (same(c.module, mortise.subVaults) && c.data === "0x");
  if (c.moduleType === MODULE_TYPE.validator) return same(c.module, mortise.lockV2Signer);
  if (c.moduleType === MODULE_TYPE.hook) return same(c.module, mortise.lockV2Timelock);
  if (c.moduleType !== MODULE_TYPE.fallback || !same(c.module, mortise.lockV2Signer)) return false;
  return c.data.length >= 2 + 64 && c.data.slice(0, 10).toLowerCase() === SEL.eip712Domain;
}

function decodeModuleChange(data: Hex) {
  const d = decodeFunctionData({ abi: accountAbi, data });
  if (d.functionName !== "installModule" && d.functionName !== "uninstallModule") return undefined;
  const [moduleType, module, initData] = d.args as readonly [bigint, Address, Hex];
  return { kind: d.functionName, moduleType, module, data: initData };
}

function reviewCall(vault: Address, c: Call): { allowed: boolean; taints: boolean } {
  if (same(c.to, external.safe7579)) return { allowed: false, taints: false };
  const sel = selector(c.data);
  if (!same(c.to, vault)) return { allowed: true, taints: sel === SEL.onInstall || sel === SEL.onUninstall };
  if (sel === SEL.execute) return { allowed: false, taints: false };
  const change = sel === SEL.installModule || sel === SEL.uninstallModule ? decodeModuleChange(c.data!) : undefined;
  return { allowed: true, taints: !change || !knownModuleChange(change) };
}

function isCleanup(vault: Address, direct: Call, next: Call): boolean {
  const module = direct.to;
  if (!same(module, mortise.subVaults) && !same(module, mortise.lockV2Timelock)) return false;
  if (selector(direct.data) !== SEL.onUninstall || !same(next.to, vault) || selector(next.data) !== SEL.installModule) return false;
  const change = decodeModuleChange(next.data!);
  return !!change && same(change.module, module) && knownModuleChange(change);
}

/**
 * What Lock v2 would make of a root call, mirroring MortiseQuantumLockV2._review: whether it may run at all, and
 * whether it would mark the vault tainted for good. The SDK signs neither.
 */
export function reviewLockV2Call(vault: Address, c: RootCall): { allowed: boolean; taints: boolean } {
  if (c.kind === "installModule" || c.kind === "uninstallModule") {
    return { allowed: true, taints: !knownModuleChange({ kind: c.kind, moduleType: c.moduleType, module: c.module, data: c.kind === "installModule" ? c.initData : c.deInitData }) };
  }
  if (c.kind === "single") return reviewCall(vault, c.call);
  let taints = false;
  for (let i = 0; i < c.calls.length; i++) {
    const r = reviewCall(vault, c.calls[i]!);
    if (!r.allowed) return { allowed: false, taints: false };
    let t = r.taints;
    if (t && i + 1 < c.calls.length && isCleanup(vault, c.calls[i]!, c.calls[i + 1]!)) t = false;
    taints = taints || t;
  }
  return { allowed: true, taints };
}

/**
 * A key change as Lock v2 counts one: a single setQuantumKey, proposeKeys or cancelKeys on the lock with no value,
 * or such a call scheduled on the hook. Only these may use an HSS key's last indices.
 */
export function isLockV2KeyChange(c: RootCall, hook: Address): boolean {
  if (c.kind !== "single" || (c.call.value ?? 0n) !== 0n) return false;
  const sel = selector(c.call.data);
  const change = (s: Hex) => s === SEL.setQuantumKey || s === SEL.proposeKeys || s === SEL.cancelKeys;
  if (same(c.call.to, mortise.lockV2)) return change(sel);
  if (hook === zeroAddress || !same(c.call.to, hook) || sel !== SEL.schedule) return false;
  try {
    const inner = decodeFunctionData({ abi: [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }], data: c.call.data! }).args[0] as Hex;
    const d = decodeFunctionData({ abi: accountAbi, data: inner });
    if (d.functionName !== "execute" || (d.args[0] as Hex) !== ZERO32) return false;
    const packed = d.args[1] as Hex;
    if (packed.length < 2 + 56 * 2 || BigInt(`0x${packed.slice(42, 106)}`) !== 0n || !same(`0x${packed.slice(2, 42)}`, mortise.lockV2)) return false;
    return change(`0x${packed.slice(106, 114)}` as Hex);
  } catch {
    return false;
  }
}

/** Lock v2's record of a vault's post-quantum keys (at `blockNumber`, or the latest block). */
export async function lockV2KeysOf(client: PublicClient, vault: Address, blockNumber?: bigint) {
  const [pq, nextIndex] = await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "pqKeysOf", args: [vault], blockNumber });
  const n = Number(nextIndex);
  return { pq: pq as PqKeys, nextIndex: n, left: hasHss(pq as PqKeys) ? Math.max(0, HSS.capacity - HSS.reserved - n) : undefined };
}

/**
 * The lowest index of HSS key `lmsId` the chain shows as unused on this vault: past the vault's next index when it is
 * the current key, past a pending proposal's, and past every proof of possession it signed here (KeysProposed, kept
 * after a cancel). Use it as restoreIndex's contractNext for a Lock v2 key. `fromBlock` defaults to Lock v2's deploy.
 */
export async function lockV2HssFloor(client: PublicClient, vault: Address, lmsId: Hex, o: { blockNumber?: bigint; fromBlock?: bigint } = {}): Promise<number> {
  const at = o.blockNumber ?? (await client.getBlockNumber({ cacheTime: 0 }));
  const [current, pending] = await Promise.all([lockV2KeysOf(client, vault, at), lockV2PendingKeys(client, vault, at)]);
  let floor = same(current.pq.lmsId, lmsId) ? current.nextIndex : 0;
  if (pending && same(pending.pq.lmsId, lmsId)) floor = Math.max(floor, pending.nextIndex);
  const event = quantumLockV2Abi.find((x) => x.type === "event" && x.name === "KeysProposed") as Extract<(typeof quantumLockV2Abi)[number], { type: "event"; name: "KeysProposed" }>;
  let step = 500_000n;
  for (let start = o.fromBlock ?? lockV2DeployBlock; start <= at; ) {
    const end = start + step - 1n > at ? at : start + step - 1n;
    let logs;
    try {
      logs = await client.getLogs({ address: mortise.lockV2, event, args: { account: vault }, fromBlock: start, toBlock: end });
    } catch (err) {
      if (step <= 1_000n) throw err;
      step /= 4n;
      continue;
    }
    for (const l of logs) if (same(l.args.pq!.lmsId, lmsId)) floor = Math.max(floor, Number(l.args.nextIndex));
    start = end + 1n;
  }
  return floor;
}

/** A vault's pending key change, or undefined; `executableAt` and `expiresAt` are unix seconds. */
export async function lockV2PendingKeys(client: PublicClient, vault: Address, blockNumber?: bigint) {
  const [pq, nextIndex, readyAt] = await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "pendingKeysOf", args: [vault], blockNumber });
  if (readyAt === 0n) return undefined;
  return { pq: pq as PqKeys, nextIndex: Number(nextIndex), executableAt: readyAt, expiresAt: readyAt + 14n * 86_400n };
}

/**
 * Verification gas limits of a Lock v2 root operation with one ECDSA key, as sent in the live proof and accepted by
 * Alchemy's bundler: an HSS key, an SLH-DSA key, or both. Each further root key adds its own allowance.
 */
export const LOCK_V2_VERIFICATION_GAS = { hss: 1_100_000n, slh: 1_550_000n, both: 2_500_000n } as const;

/** The post-quantum keys a Lock v2 vault signs with: its HSS key with its index record, its SLH-DSA key, or both. */
export interface LockV2Keys {
  /** With `counter`, the phrase's restore counter: the record stops signing once the phrase was restored after it started. */
  hss?: { signer: HssSigner; store: HssIndexStore; counter?: RestoreCounter };
  slh?: SlhKey;
}

const FIRST_LOCK = [mortise.quantumLock, mortise.quantumSigner, mortise.quantumTimelock, mortise.gasTanks, mortise.exitTanks];

/** Calls on the first lock's contracts (its tanks included) do nothing for a Lock v2 vault, so they are not signed. */
function assertNoFirstLockTarget(c: RootCall) {
  const targets = c.kind === "single" ? [c.call.to] : c.kind === "execute" ? c.calls.map((x) => x.to) : [];
  const wrong = targets.find((t) => FIRST_LOCK.some((a) => same(a, t)));
  if (wrong) throw new Error(`${wrong} belongs to the first lock; a Lock v2 vault uses lockSets.v2 (for tanks, pass lockSets.v2 to tank.* and exitTank.*)`);
}

/** setQuantumKey's key must be new to every contract, and never one that signed a proof of possession on this vault. */
async function assertNewQuantumKey(client: PublicClient, vault: Address, c: RootCall) {
  if (c.kind !== "single" || !same(c.call.to, mortise.lockV2) || selector(c.call.data) !== SEL.setQuantumKey) return;
  const [lmsId] = decodeFunctionData({ abi: quantumLockV2Abi, data: c.call.data! }).args as readonly [Hex, Hex];
  await assertKeyFree(client, lmsId, vault);
  if ((await lockV2HssFloor(client, vault, lmsId)) > 0) throw new Error("this HSS key already signed a proof of possession on this vault; propose it instead, or take the phrase's next key number");
}

/** The calls on Lock v2 in a root call: direct, or scheduled on the vault's hook as an execute of the vault. */
function lockV2Calls(c: RootCall, hook: Address): Hex[] {
  const top = c.kind === "single" ? [c.call] : c.kind === "execute" ? c.calls : [];
  const out: Hex[] = [];
  for (const x of top) {
    if (same(x.to, mortise.lockV2) && x.data) out.push(x.data);
    if (hook === zeroAddress || !same(x.to, hook) || selector(x.data) !== SEL.schedule) continue;
    const inner = decodeFunctionData({ abi: SCHEDULE_ABI, data: x.data! }).args[0] as Hex;
    if (selector(inner) !== SEL.execute) continue;
    const [mode, packed] = decodeFunctionData({ abi: accountAbi, data: inner }).args as readonly [Hex, Hex];
    // The first byte of the mode is the call type, as the timelock reads it: 0x00 single, 0x01 batch.
    if (mode.slice(0, 4) === "0x00") {
      if (packed.length >= 2 + 52 * 2 && same(`0x${packed.slice(2, 42)}`, mortise.lockV2)) out.push(`0x${packed.slice(106)}` as Hex);
    } else if (mode.slice(0, 4) === "0x01") {
      const [executions] = decodeAbiParameters([{ type: "tuple[]", components: EXECUTION }], packed);
      for (const e of executions) if (same(e.target, mortise.lockV2)) out.push(e.callData);
    }
  }
  return out;
}

/**
 * A first-lock vault is not taken as a guardian of a Lock v2 vault: its Gate does not refuse Lock v2 as a target, so
 * an agent of it could approve a recovery. QuantumCheck v2's second instance reports such a vault not locked, as it
 * does every guardian that is not a locked Lock v2 vault.
 */
async function assertNoFirstLockGuardian(client: PublicClient, c: RootCall, hook: Address) {
  for (const data of lockV2Calls(c, hook)) {
    if (selector(data) !== SEL.setGuardians) continue;
    const [guardians] = decodeFunctionData({ abi: quantumLockV2Abi, data }).args as readonly [readonly Address[], bigint, bigint];
    for (const g of guardians) {
      const code = await client.getCode({ address: g });
      // No code, or an EIP-7702 delegation: an EOA.
      if (!code || code === "0x" || code.toLowerCase().startsWith("0xef0100")) continue;
      let first = false;
      try {
        first = await client.readContract({ address: g, abi: accountAbi, functionName: "isModuleInstalled", args: [MODULE_TYPE.validator, mortise.quantumLock, "0x"] });
      } catch (err) {
        if (!contractSaidNo(err)) throw err;
      }
      if (first) throw new Error(`guardian ${g} is a first-lock vault, which cannot guard a Lock v2 vault; name a Lock v2 vault`);
    }
  }
}

export interface LockV2RootOpOptions extends Omit<RootOpOptions, "create"> {
  keys: LockV2Keys;
}

function randomBytes(n: number): Uint8Array {
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i += 65536) globalThis.crypto.getRandomValues(out.subarray(i, Math.min(n, i + 65536)));
  return out;
}

const SIGNATURE = [{ type: "bytes" }, { type: "bytes" }, { type: "bytes" }, { type: "bytes" }] as const;

/** A signature of the real shape and length for gas estimation: random bytes, as zeros price calldata too low here. */
function dummyLockV2Signature(root: Root, indices: number[], pq: PqKeys, slh?: SlhKey): Hex {
  return encodeAbiParameters(SIGNATURE, [
    dummyRootSignature(root, indices),
    hasHss(pq) ? bytesToHex(randomBytes(HSS.signatureBytes)) : "0x",
    hasStateless(pq) ? slh!.publicKey : "0x",
    hasStateless(pq) ? bytesToHex(randomBytes(SLH.signatureBytes)) : "0x",
  ]);
}

function checkKeys(pq: PqKeys, k: LockV2Keys) {
  if (hasHss(pq)) {
    if (!k.hss) throw new Error("the vault holds an HSS key: pass keys.hss");
    const mine = k.hss.signer.publicKey();
    if (!same(pq.lmsId, mine.quantumId) || !same(pq.lmsRoot, mine.quantumRoot)) throw new Error("this HSS key is not the vault's current key");
  } else if (k.hss) throw new Error("the vault holds no HSS key; leave keys.hss out");
  if (hasStateless(pq)) {
    if (!k.slh) throw new Error("the vault holds an SLH-DSA key: pass keys.slh");
    if (!same(pq.verifier, mortise.slhDsa128s)) throw new Error(`the vault's stateless key uses verifier ${pq.verifier}, which this SDK does not sign for`);
    if (!same(pq.keyHash, slhKeyHash(k.slh.publicKey))) throw new Error("this SLH-DSA key is not the vault's current key");
  } else if (k.slh) throw new Error("the vault holds no SLH-DSA key; leave keys.slh out");
}

/**
 * Builds and signs a root userOp of a Lock v2 vault. Everything that can refuse runs first: Lock v2's own rules (a
 * call it refuses or one that would taint the vault is never signed), the keys' match with the vault's, the call's
 * simulation, the paymaster and the prefund. Then the root keys sign, then the SLH-DSA key, and the HSS key last, so
 * an HSS index is spent only once everything else has signed.
 */
export async function buildLockV2RootOp(client: PublicClient, vault: Address, rootCall: RootCall, o: LockV2RootOpOptions): Promise<UserOperation & { hssIndex?: number }> {
  const review = reviewLockV2Call(vault, rootCall);
  if (!review.allowed) throw new Error("Lock v2 refuses this root call (a call to Safe7579 or back into execute)");
  if (review.taints) throw new Error("this root call would mark the vault tainted for good, so it is not signed: it leaves Lock v2's module set");
  assertLockedUninstallTypes(vault, rootCall);
  assertNoFirstLockTarget(rootCall);
  const code = await client.getCode({ address: vault });
  if (!code || code === "0x") throw new Error(`vault ${vault} does not exist; create it with createLockV2Vault`);
  const { pq, nextIndex } = await lockV2KeysOf(client, vault);
  checkKeys(pq, o.keys);
  await assertNewQuantumKey(client, vault, rootCall);
  const hook = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" });
  assertScheduledUninstallTypes(vault, rootCall, hook);
  await assertAaveV3Separation(client, vault, rootCall, hook);
  await assertSafeGrants(client, vault, rootCall, hook);
  await assertNoFirstLockGuardian(client, rootCall, hook);
  const keyChange = isLockV2KeyChange(rootCall, hook);
  if (hasHss(pq) && nextIndex >= HSS.capacity - HSS.reserved && !keyChange) {
    throw new Error("this HSS key has only its key change indices left: replace it (lockV2.setQuantumKey or lockV2.proposeKeys)");
  }
  const callData = encodeRootCall(rootCall);
  const callGas = o.gas?.callGasLimit ?? ((await simulateRootCall(client, vault, callData)) * 13n) / 10n + 50_000n;
  const indices = o.signers.map((s) => s.index);
  const base = (await client.getBlock()).baseFeePerGas ?? (await client.getGasPrice());
  const kind = hasHss(pq) && hasStateless(pq) ? "both" : hasHss(pq) ? "hss" : "slh";
  const op: UserOperation = {
    sender: vault,
    nonce: await client.readContract({ address: external.safe7579, abi: safe7579Abi, functionName: "getNonce", args: [vault, mortise.lockV2] }),
    callData,
    callGasLimit: callGas,
    // The post-quantum checks cost the same whatever the dummy says, so the limit is fixed rather than estimated.
    verificationGasLimit: o.gas?.verificationGasLimit ?? LOCK_V2_VERIFICATION_GAS[kind] + keysAllowance(o.root, indices) - 5_000n,
    preVerificationGas: o.gas?.preVerificationGas ?? 100_000n,
    maxFeePerGas: o.gas?.maxFeePerGas ?? base * 2n + (o.gas?.maxPriorityFeePerGas ?? 0n),
    maxPriorityFeePerGas: o.gas?.maxPriorityFeePerGas ?? 0n,
    signature: "0x",
  };
  if (o.paymaster && o.bundlerUrl) Object.assign(op, await o.paymaster(op, { stub: true }));
  if (o.bundlerUrl) {
    await applyBundlerGas(o.bundlerUrl, op, dummyLockV2Signature(o.root, indices, pq, o.keys.slh), 0n, { ...o.gas, verificationGasLimit: op.verificationGasLimit });
  }
  if (o.paymaster) Object.assign(op, await o.paymaster(op, { stub: false }));
  else {
    // Without a paymaster the vault prefunds the op; checked here, as the EntryPoint would refuse it after signing.
    if (await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isPaymasterOnly", args: [vault] })) {
      throw new Error("the vault is in paymaster-only mode: pass a paymaster, such as tankPaymaster");
    }
    const maxCost = (op.verificationGasLimit + op.callGasLimit + op.preVerificationGas) * op.maxFeePerGas;
    const [eth, deposit] = await Promise.all([
      client.getBalance({ address: vault }),
      client.readContract({ address: external.entryPoint, abi: entryPointAbi, functionName: "balanceOf", args: [vault] }),
    ]);
    if (eth + deposit < maxCost) throw new Error(`the op may cost up to ${maxCost} wei and the vault holds ${eth + deposit}; fund it or use its gas tank`);
  }
  const hash = await userOpHash(client, op);
  const message = hexToBytes(hash);
  const sigs = await Promise.all(o.signers.map(async (s) => ({ index: s.index, signature: await s.sign(hash) })));
  const keys = encodeRootSignature(o.root, sigs);
  const slh = o.keys.slh ? slhSign(o.keys.slh, message, SLH.opContext) : "0x";
  let hss: Hex = "0x";
  let hssIndex: number | undefined;
  if (o.keys.hss) {
    const counter = o.keys.hss.counter;
    hssIndex = await reserveIndex(o.keys.hss.store, vault, async (b) => (await lockV2KeysOf(client, vault, b)).nextIndex, {
      rotation: keyChange,
      restores: counter ? (b?: bigint) => restoreState(client, counter, b) : undefined,
      head: () => headBlock(client),
    });
    hss = bytesToHex(o.keys.hss.signer.sign(hssIndex, message));
  }
  op.signature = encodeAbiParameters(SIGNATURE, [keys, hss, o.keys.slh ? o.keys.slh.publicKey : "0x", slh]);
  return hssIndex === undefined ? op : { ...op, hssIndex };
}

/** What possessionMessage gives for these keys: what each new key signs to prove its holder agreed to them. */
export function lockV2PossessionMessage(client: PublicClient, vault: Address, pq: PqKeys): Promise<Hex> {
  return client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "possessionMessage", args: [vault, pq] });
}

/**
 * The proofs of possession of new keys for lockV2.proposeKeys: each new key signs possessionMessage(vault, pq). Pass
 * the keys that change: a new HSS key with a fresh index record (initIndex, contract: the vault), and a new SLH-DSA
 * key. A new HSS key must never have been used by any other contract, and signs with an index of its first bottom tree.
 * Build the proposal and send it promptly: a key change or cancel in between changes the message.
 */
export async function lockV2Possession(client: PublicClient, vault: Address, pq: PqKeys, next: LockV2Keys): Promise<Hex> {
  checkPq(pq);
  const current = (await lockV2KeysOf(client, vault)).pq;
  const newHss = !same(pq.lmsId, current.lmsId) || !same(pq.lmsRoot, current.lmsRoot);
  const newStateless = !same(pq.verifier, current.verifier) || !same(pq.keyHash, current.keyHash);
  if (!newHss && !newStateless) throw new Error("these are the vault's current keys");
  if (newHss && hasHss(pq)) {
    if (!next.hss) throw new Error("the HSS key changes: pass next.hss");
    const mine = next.hss.signer.publicKey();
    if (!same(pq.lmsId, mine.quantumId) || !same(pq.lmsRoot, mine.quantumRoot)) throw new Error("next.hss is not the proposed HSS key");
    if (await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isHssKeyUsed", args: [vault, pq.lmsId, pq.lmsRoot] })) {
      throw new Error("the vault held this HSS key before; take the phrase's next key number");
    }
    await assertKeyFree(client, pq.lmsId, vault);
  } else if (next.hss) throw new Error("pq holds no new HSS key; leave next.hss out");
  if (newStateless && hasStateless(pq)) {
    if (!next.slh) throw new Error("the stateless key changes: pass next.slh");
    if (!same(pq.verifier, mortise.slhDsa128s) || !same(pq.keyHash, slhKeyHash(next.slh.publicKey))) throw new Error("next.slh is not the proposed SLH-DSA key");
    if (await client.readContract({ address: mortise.lockV2, abi: quantumLockV2Abi, functionName: "isStatelessKeyUsed", args: [vault, pq.verifier, pq.keyHash] })) {
      throw new Error("the vault held this SLH-DSA key before; take the phrase's next key number");
    }
  } else if (next.slh) throw new Error("pq holds no new stateless key; leave next.slh out");
  const message = hexToBytes(await lockV2PossessionMessage(client, vault, pq));
  const slh = next.slh ? slhSign(next.slh, message, SLH.possessionContext) : "0x";
  let hss: Hex = "0x";
  if (next.hss) {
    // Past any proof this key signed here before, even one whose proposal was cancelled.
    const chainNext = (b?: bigint) => lockV2HssFloor(client, vault, pq.lmsId, { blockNumber: b });
    const counter = next.hss.counter;
    const index = await reserveIndex(next.hss.store, vault, chainNext, {
      restores: counter ? (b?: bigint) => restoreState(client, counter, b) : undefined,
      head: () => headBlock(client),
    });
    if (index >= 1024) throw new Error(`the new HSS key's record is at index ${index}; a proof of possession must use one of its first 1024 indices`);
    hss = bytesToHex(next.hss.signer.sign(index, message));
  }
  return encodeAbiParameters(PARTS, [hss, next.slh ? next.slh.publicKey : "0x", slh]);
}

/**
 * One look at a Lock v2 vault: its keys and HSS indices left, a pending key change, recovery, guardians, taint, and
 * whether QuantumCheck v2 calls it locked.
 */
export async function lockV2Status(client: PublicClient, vault: Address) {
  const code = await client.getCode({ address: vault });
  if (!code || code === "0x" || (await lockSetOf(client, vault)).version !== 2) return { installed: false as const };
  const L = { address: mortise.lockV2, abi: quantumLockV2Abi } as const;
  const [keys, pending, tainted, pendingRecovery, paymasterOnly, guardians, locked] = await Promise.all([
    lockV2KeysOf(client, vault),
    lockV2PendingKeys(client, vault),
    client.readContract({ ...L, functionName: "isTainted", args: [vault] }),
    client.readContract({ ...L, functionName: "hasPendingRecovery", args: [vault] }),
    client.readContract({ ...L, functionName: "isPaymasterOnly", args: [vault] }),
    client.readContract({ ...L, functionName: "guardiansOf", args: [vault] }),
    client.readContract({ address: mortise.lockV2CheckV2, abi: quantumCheckV2Abi, functionName: "isLocked", args: [vault] }),
  ]);
  return {
    installed: true as const,
    keys,
    hss: hasHss(keys.pq),
    slhDsa: hasStateless(keys.pq) && same(keys.pq.verifier, mortise.slhDsa128s),
    pending,
    tainted,
    pendingRecovery,
    paymasterOnly,
    guardians: { list: guardians[0], threshold: guardians[1], delay: guardians[2] },
    locked,
  };
}
