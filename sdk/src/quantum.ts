import {
  concat,
  decodeAbiParameters,
  decodeFunctionData,
  encodeAbiParameters,
  encodeFunctionData,
  hexToBytes,
  bytesToHex,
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
import { accountAbi, entryPointAbi, factoryAbi, quantumCheckAbi, quantumLockAbi, safe7579Abi } from "./abis.ts";
import { external, mortise } from "./addresses.ts";
import { HSS, type HssSigner } from "./hss.ts";
import { headBlock, hssKeyHolders, signWithStore, type HssIndexStore } from "./hssIndex.ts";
import { restoreState, type RestoreCounter } from "./restore.ts";
import { encodeRootSignature, type Root, type RootMember } from "./root.ts";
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

/** A quantum-locked root: the keys (one to ten ECDSA signers or passkeys, with a threshold) and the HSS public key. */
export interface LockRoot {
  root: Root;
  quantumId: Hex;
  quantumRoot: Hex;
}

/**
 * Verification gas limit of a locked root operation with one ECDSA key: about 0.82 million used in the K43 and K42
 * live proofs, sent with 1.2 million there and accepted by Alchemy's bundler.
 */
export const LOCKED_VERIFICATION_GAS = 1_200_000n;

const ZERO32: Hex = "0x0000000000000000000000000000000000000000000000000000000000000000";

/** The bytes MortiseQuantumLock takes as a root: abi.encode(Member[], uint256 threshold, bytes16, bytes32). */
export function encodeLockRoot(r: LockRoot): Hex {
  const n = r.root.members.length;
  if (n < 1 || n > 10) throw new Error("a root has one to ten keys");
  if (!Number.isInteger(r.root.threshold) || r.root.threshold < 1 || r.root.threshold > n) throw new Error("the threshold must be between 1 and the number of keys");
  const members = r.root.members.map((m: RootMember) =>
    m.type === "ecdsa" ? { keyType: 1, signer: m.signer, x: ZERO32, y: ZERO32 } : { keyType: 2, signer: zeroAddress, x: m.x, y: m.y },
  );
  return encodeAbiParameters(
    [
      { type: "tuple[]", components: [{ name: "keyType", type: "uint8" }, { name: "signer", type: "address" }, { name: "x", type: "bytes32" }, { name: "y", type: "bytes32" }] },
      { type: "uint256" },
      { type: "bytes16" },
      { type: "bytes32" },
    ],
    [members, BigInt(r.root.threshold), r.quantumId, r.quantumRoot],
  );
}

/** The address of the locked vault for this root and salt, whether or not it exists yet. */
export function predictLockedVault(client: PublicClient, r: LockRoot, salt: bigint): Promise<Address> {
  return client.readContract({ address: mortise.quantumFactory, abi: factoryAbi, functionName: "predictVault", args: [encodeLockRoot(r), salt] });
}

/** Refuses an HSS key that any other contract ever held: one key never signs for two contracts. */
export async function assertKeyFree(client: PublicClient, quantumId: Hex, owner: Address): Promise<void> {
  const others = (await hssKeyHolders(client, quantumId)).filter((a) => a.toLowerCase() !== owner.toLowerCase());
  if (others.length) throw new Error(`this HSS key already belongs to ${others.join(", ")}; take the phrase's next key number`);
}

/**
 * Creates a vault born locked, in an ordinary transaction to the quantum factory (anyone can pay for it). A locked
 * vault is not created inside a userOp: bundlers want a staked factory for that. Returns its address.
 */
export async function createLockedVault(client: PublicClient, wallet: Wallet, r: LockRoot, salt: bigint): Promise<Address> {
  const vault = await predictLockedVault(client, r, salt);
  await assertKeyFree(client, r.quantumId, vault);
  const hash = await wallet.writeContract({ address: mortise.quantumFactory, abi: factoryAbi, functionName: "createVault", args: [encodeLockRoot(r), salt] });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`createVault reverted in ${hash}`);
  return vault;
}

const lockCall = (data: Hex): Call => ({ to: mortise.quantumLock, data, value: 0n });

/** The locked vault's root, guardians and modules: calls and root calls for a locked vault's root operations. */
export const lock = {
  /** Replaces keys, threshold and HSS key; the HSS key must be one the vault never held. Cancels any recovery. */
  setRootKey: (next: LockRoot) => lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "setRootKey", args: [encodeLockRoot(next)] })),
  /**
   * Rotates the HSS key to one the vault never held, indices from zero. A single call, so it may use the key's last
   * indices, which only a rotation may use.
   */
  setQuantumKey: (quantumId: Hex, quantumRoot: Hex): RootCall => ({
    kind: "single",
    call: lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "setQuantumKey", args: [quantumId, quantumRoot] })),
  }),
  /** Approves (or withdraws) a digest for ERC-1271 through the quantum signer; a locked root signs nothing off chain. */
  approveDigest: (digest: Hex, approved: boolean) => lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "approveDigest", args: [digest, approved] })),
  /** Guardians who can replace the root after `delay` seconds (7 to 90 days); an empty list removes recovery. */
  setGuardians: (guardians: Address[], threshold: bigint, delay: bigint) =>
    lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "setGuardians", args: [guardians, threshold, delay] })),
  cancelRecovery: () => lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "cancelRecovery" })),
  setPaymasterOnly: (required: boolean) => lockCall(encodeFunctionData({ abi: quantumLockAbi, functionName: "setPaymasterOnly", args: [required] })),
  /** The quantum signer as validator (ERC-1271 for approved digests). */
  installSigner: (): RootCall => ({ kind: "installModule", moduleType: MODULE_TYPE.validator, module: mortise.quantumSigner, initData: "0x" }),
  /** The quantum signer as static fallback for eip712Domain. */
  installSignerFallback: (): RootCall => ({
    kind: "installModule",
    moduleType: MODULE_TYPE.fallback,
    module: mortise.quantumSigner,
    initData: encodeAbiParameters([{ type: "bytes4" }, { type: "bytes1" }, { type: "bytes" }], ["0x84b0196e", "0xfe", "0x"]),
  }),
};

/**
 * executeRecovery installs `next`'s HSS key as a new key, and the lock never installs a key twice on a vault, the
 * current one included; a recovery naming such a key could be approved but never applied. The key also starts again
 * at index zero, so it must never have signed for another contract.
 */
export async function assertLockRecoveryKeyNew(client: PublicClient, vault: Address, next: Pick<LockRoot, "quantumId" | "quantumRoot">): Promise<void> {
  if (await client.readContract({ address: mortise.quantumLock, abi: quantumLockAbi, functionName: "isKeyUsed", args: [vault, next.quantumId, next.quantumRoot] })) {
    throw new Error(`the vault held HSS key ${next.quantumId} before, so this recovery could never be applied; name the phrase's next HSS key`);
  }
  await assertKeyFree(client, next.quantumId, vault);
}

/** A guardian approves replacing a locked vault's root with `next`, whose HSS key must be new to the vault. */
export async function approveLockRecovery(client: PublicClient, guardian: Wallet, vault: Address, next: LockRoot): Promise<Hex> {
  await assertLockRecoveryKeyNew(client, vault, next);
  return sendLock(client, guardian, "approveRecovery", [vault, encodeLockRoot(next)]);
}

/** Applies an approved recovery of a locked vault once its delay has passed; anyone may send it. */
export async function executeLockRecovery(client: PublicClient, wallet: Wallet, vault: Address, next: LockRoot): Promise<Hex> {
  await assertLockRecoveryKeyNew(client, vault, next);
  return sendLock(client, wallet, "executeRecovery", [vault, encodeLockRoot(next)]);
}

async function sendLock(client: PublicClient, wallet: Wallet, functionName: "approveRecovery" | "executeRecovery", args: readonly [Address, Hex]): Promise<Hex> {
  const { request } = await client.simulateContract({ account: wallet.account, address: mortise.quantumLock, abi: quantumLockAbi, functionName, args });
  const hash = await wallet.writeContract(request);
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${functionName} reverted in ${hash}`);
  return hash;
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
  setRootKey: toFunctionSelector("setRootKey(bytes)"),
};

const selector = (data: Hex | undefined) => (data && data.length >= 10 ? (data.slice(0, 10).toLowerCase() as Hex) : "0x");
const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

function knownModuleChange(c: { kind: "installModule" | "uninstallModule"; moduleType: bigint; module: Address; data: Hex }): boolean {
  // Removing a module is known to the lock, but removing the lock itself marks the vault in its onUninstall and
  // leaves it without a root: the Safe's own owner is sealed.
  if (c.kind === "uninstallModule") return !(c.moduleType === MODULE_TYPE.validator && same(c.module, mortise.quantumLock));
  if (c.moduleType === MODULE_TYPE.executor) return same(c.module, mortise.gate) || (same(c.module, mortise.subVaults) && c.data === "0x");
  if (c.moduleType === MODULE_TYPE.validator) return same(c.module, mortise.quantumSigner);
  if (c.moduleType === MODULE_TYPE.hook) return same(c.module, mortise.quantumTimelock);
  if (c.moduleType !== MODULE_TYPE.fallback || !same(c.module, mortise.quantumSigner)) return false;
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

/**
 * What the quantum lock would make of a root call, mirroring MortiseQuantumLock._review: whether it may run at all,
 * and whether it would mark the vault tainted for good (a way in that no getter shows). The SDK signs neither.
 */
export function reviewLockCall(vault: Address, c: RootCall): { allowed: boolean; taints: boolean } {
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

function isCleanup(vault: Address, direct: Call, next: Call): boolean {
  const module = direct.to;
  if (!same(module, mortise.subVaults) && !same(module, mortise.quantumTimelock)) return false;
  if (selector(direct.data) !== SEL.onUninstall || !same(next.to, vault) || selector(next.data) !== SEL.installModule) return false;
  const change = decodeModuleChange(next.data!);
  return !!change && same(change.module, module) && knownModuleChange(change);
}

/** A key rotation as the lock counts one: a single setQuantumKey or setRootKey on the lock, or such a call scheduled on the hook. */
export function isLockRotation(c: RootCall, hook: Address): boolean {
  if (c.kind !== "single" || (c.call.value ?? 0n) !== 0n) return false;
  const sel = selector(c.call.data);
  const rotation = (s: Hex) => s === SEL.setQuantumKey || s === SEL.setRootKey;
  if (same(c.call.to, mortise.quantumLock)) return rotation(sel);
  if (hook === zeroAddress || !same(c.call.to, hook) || sel !== SEL.schedule) return false;
  const inner = decodeFunctionData({ abi: [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }], data: c.call.data! }).args[0] as Hex;
  try {
    const d = decodeFunctionData({ abi: accountAbi, data: inner });
    if (d.functionName !== "execute" || (d.args[0] as Hex) !== ("0x" + "0".repeat(64))) return false;
    const packed = d.args[1] as Hex;
    if (packed.length < 2 + 56 * 2 || BigInt(`0x${packed.slice(42, 106)}`) !== 0n || !same(`0x${packed.slice(2, 42)}`, mortise.quantumLock)) return false;
    return rotation(`0x${packed.slice(106, 114)}` as Hex);
  } catch {
    return false;
  }
}

const LOCK_ROOT = [
  { type: "tuple[]", components: [{ name: "keyType", type: "uint8" }, { name: "signer", type: "address" }, { name: "x", type: "bytes32" }, { name: "y", type: "bytes32" }] },
  { type: "uint256" },
  { type: "bytes16" },
  { type: "bytes32" },
] as const;
const EXECUTIONS = [{ type: "tuple[]", components: [{ name: "target", type: "address" }, { name: "value", type: "uint256" }, { name: "callData", type: "bytes" }] }] as const;

/**
 * The HSS keys a root call gives the first lock: setQuantumKey and setRootKey calls, sent directly, in a batch, or
 * scheduled on the vault's hook.
 */
function lockKeysSet(c: RootCall, hook: Address): Hex[] {
  const out: Hex[] = [];
  const visit = (to: Address, data: Hex | undefined, depth: number) => {
    if (!data) return;
    if (depth > 2) throw new Error("the call nests schedules more than two deep, so a key rotation in it cannot be checked; it is not signed");
    const sel = selector(data);
    if (same(to, mortise.quantumLock)) {
      if (sel === SEL.setQuantumKey) out.push((decodeFunctionData({ abi: quantumLockAbi, data }).args as readonly [Hex, Hex])[0]);
      if (sel === SEL.setRootKey) out.push(decodeAbiParameters(LOCK_ROOT, (decodeFunctionData({ abi: quantumLockAbi, data }).args as readonly [Hex])[0])[2]);
      return;
    }
    if (hook === zeroAddress || !same(to, hook) || sel !== SEL.schedule) return;
    // Anything scheduled that cannot be read is refused before signing: a rotation inside it would go unchecked.
    let d: ReturnType<typeof decodeFunctionData<typeof accountAbi>>;
    let inner: Hex;
    try {
      inner = decodeFunctionData({ abi: [{ type: "function", name: "schedule", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" }], data }).args[0] as Hex;
      d = decodeFunctionData({ abi: accountAbi, data: inner });
    } catch {
      throw new Error("the call schedules data that is not a vault call this SDK reads, so a key rotation in it cannot be checked; it is not signed");
    }
    if (d.functionName !== "execute") return;
    const mode = d.args[0] as Hex;
    const packed = d.args[1] as Hex;
    const callType = mode.slice(2, 4);
    if (callType === "00") {
      if (packed.length < 106) throw new Error("the scheduled single call is shorter than a target and a value; it is not signed");
      visit(`0x${packed.slice(2, 42)}`, `0x${packed.slice(106)}`, depth + 1);
    } else if (callType === "01") {
      let list: readonly { target: Address; callData: Hex }[];
      try {
        list = decodeAbiParameters(EXECUTIONS, packed)[0];
      } catch {
        throw new Error("the scheduled batch does not decode, so a key rotation in it cannot be checked; it is not signed");
      }
      for (const e of list) visit(e.target, e.callData, depth + 1);
    } else {
      throw new Error(`the call schedules an execute of call type 0x${callType}, which this SDK does not read for key rotations; schedule a single call or a batch`);
    }
  };
  for (const call of c.kind === "single" ? [c.call] : c.kind === "execute" ? c.calls : []) visit(call.to, call.data, 0);
  return out;
}

/** The lock's record of a vault's HSS key (at `blockNumber`, or the latest block): the key and the lowest leaf index its next userOp may use. */
export async function lockKeyOf(client: PublicClient, vault: Address, blockNumber?: bigint) {
  const [quantumId, quantumRoot, nextIndex] = await client.readContract({ address: mortise.quantumLock, abi: quantumLockAbi, functionName: "quantumKeyOf", args: [vault], blockNumber });
  return { quantumId, quantumRoot, nextIndex: Number(nextIndex), left: Math.max(0, HSS.capacity - HSS.reserved - Number(nextIndex)) };
}

export interface LockedRootOpOptions extends Omit<RootOpOptions, "create"> {
  /**
   * The vault's HSS key and the store that records its indices. With `counter`, the phrase's restore counter
   * (restoreCounterOf(restoreChainFor(client, phrase))), the record stops signing once the phrase was restored
   * anywhere after it started.
   */
  hss: { signer: HssSigner; store: HssIndexStore; counter?: RestoreCounter };
}

/**
 * Builds and signs a root userOp of a quantum-locked vault: the keys sign first, then the HSS key, so a key that
 * declines costs no HSS index. Everything that can refuse runs before an index is reserved: the lock's own rules
 * (a call it refuses or one that would taint the vault is never signed), the call's simulation, the paymaster's
 * checks. The signature is the HSS signature on the userOp hash followed by the keys' signature.
 */
export async function buildLockedRootOp(client: PublicClient, vault: Address, call: RootCall, o: LockedRootOpOptions): Promise<UserOperation & { hssIndex: number }> {
  const review = reviewLockCall(vault, call);
  if (!review.allowed) throw new Error("the quantum lock refuses this root call (DELEGATECALL, a call to Safe7579 or back into execute)");
  if (review.taints) throw new Error("this root call would mark the vault tainted for good, so it is not signed: it leaves the lock's module set");
  assertLockedUninstallTypes(vault, call);
  const code = await client.getCode({ address: vault });
  if (!code || code === "0x") throw new Error(`vault ${vault} does not exist; create it with createLockedVault`);
  const key = await lockKeyOf(client, vault);
  const mine = o.hss.signer.publicKey();
  if (!same(key.quantumId, mine.quantumId) || !same(key.quantumRoot, mine.quantumRoot)) throw new Error("this HSS key is not the vault's current key");
  const hook = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" });
  assertScheduledUninstallTypes(vault, call, hook);
  await assertAaveV3Separation(client, vault, call, hook);
  await assertSafeGrants(client, vault, call, hook);
  const rotation = isLockRotation(call, hook);
  // A new HSS key must never have signed for another contract, a Lock v2 vault included.
  for (const id of lockKeysSet(call, hook)) if (!same(id, key.quantumId)) await assertKeyFree(client, id, vault);
  const callData = encodeRootCall(call);
  const callGas = o.gas?.callGasLimit ?? ((await simulateRootCall(client, vault, callData)) * 13n) / 10n + 50_000n;
  const indices = o.signers.map((s) => s.index);
  const block = await client.getBlock();
  const base = block.baseFeePerGas ?? (await client.getGasPrice());
  const op: UserOperation = {
    sender: vault,
    nonce: await client.readContract({ address: external.safe7579, abi: safe7579Abi, functionName: "getNonce", args: [vault, mortise.quantumLock] }),
    callData,
    callGasLimit: callGas,
    // The HSS check costs the same whatever the dummy says, so the limit is fixed rather than estimated.
    verificationGasLimit: o.gas?.verificationGasLimit ?? LOCKED_VERIFICATION_GAS + keysAllowance(o.root, indices) - 5_000n,
    preVerificationGas: o.gas?.preVerificationGas ?? 100_000n,
    maxFeePerGas: o.gas?.maxFeePerGas ?? base * 2n + (o.gas?.maxPriorityFeePerGas ?? 0n),
    maxPriorityFeePerGas: o.gas?.maxPriorityFeePerGas ?? 0n,
    signature: "0x",
  };
  if (o.paymaster && o.bundlerUrl) Object.assign(op, await o.paymaster(op, { stub: true }));
  if (o.bundlerUrl) {
    // Random bytes of the real length: zeros would price the calldata too low on this rollup.
    const dummy = concat([bytesToHex(randomBytes(HSS.signatureBytes)), dummyRootSignature(o.root, indices)]);
    await applyBundlerGas(o.bundlerUrl, op, dummy, 0n, { ...o.gas, verificationGasLimit: op.verificationGasLimit });
  }
  if (o.paymaster) Object.assign(op, await o.paymaster(op, { stub: false }));
  else {
    // Without a paymaster the vault prefunds the op; checked here, as the EntryPoint would refuse it after signing.
    if (await client.readContract({ address: mortise.quantumLock, abi: quantumLockAbi, functionName: "isPaymasterOnly", args: [vault] })) {
      throw new Error("the vault is in paymaster-only mode: pass a paymaster, such as tankPaymaster");
    }
    const maxCost = (op.verificationGasLimit + op.callGasLimit + op.preVerificationGas) * op.maxFeePerGas;
    const [eth, deposit] = await Promise.all([
      client.getBalance({ address: vault }),
      client.readContract({ address: external.entryPoint, abi: entryPointAbi, functionName: "balanceOf", args: [vault] }),
    ]);
    if (eth + deposit < maxCost) throw new Error(`the op may cost up to ${maxCost} wei and the vault holds ${eth + deposit}; fund it or use its gas tank`);
  }
  if (key.nextIndex >= HSS.capacity - HSS.reserved && !rotation) throw new Error("this HSS key has only its rotation indices left: rotate it with lock.setQuantumKey");
  const hash = await userOpHash(client, op);
  const sigs = await Promise.all(o.signers.map(async (s) => ({ index: s.index, signature: await s.sign(hash) })));
  const keys = encodeRootSignature(o.root, sigs);
  const counter = o.hss.counter;
  const restores = counter ? (b?: bigint) => restoreState(client, counter, b) : undefined;
  const { index, signature } = await signWithStore(o.hss.signer, o.hss.store, vault, async (b) => (await lockKeyOf(client, vault, b)).nextIndex, hexToBytes(hash), {
    rotation,
    restores,
    head: () => headBlock(client),
  });
  op.signature = concat([bytesToHex(signature), keys]);
  return { ...op, hssIndex: index };
}

function randomBytes(n: number): Uint8Array {
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i += 65536) globalThis.crypto.getRandomValues(out.subarray(i, Math.min(n, i + 65536)));
  return out;
}

/**
 * Moves an ECDSA vault under the quantum lock in one root operation signed by its current root: installs the lock
 * with `next`, then removes the old root validator. The vault is protected by the lock from then on, but
 * QuantumCheck reports only vaults born locked as locked. Refused while a hook (such as the old timelock) or the old
 * message signer is installed: they answer to the old validator, so remove them first.
 */
export async function migrateToLock(client: PublicClient, vault: Address, next: LockRoot): Promise<RootCall> {
  const hook = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" });
  if (hook !== zeroAddress) throw new Error(`the vault has a hook (${hook}); uninstall it before moving to the lock`);
  const signerInstalled = await client.readContract({ address: vault, abi: accountAbi, functionName: "isModuleInstalled", args: [MODULE_TYPE.validator, mortise.signer, "0x"] });
  if (signerInstalled) throw new Error("the vault has the old message signer installed; uninstall it before moving to the lock");
  await assertKeyFree(client, next.quantumId, vault);
  const [validators] = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getValidatorsPaginated", args: ["0x0000000000000000000000000000000000000001", 32n] });
  const at = validators.findIndex((v) => same(v, mortise.rootValidator));
  if (at < 0) throw new Error("the vault's root validator is not installed");
  // Safe7579 lists validators newest first: after the install the lock comes first.
  const prev = at === 0 ? mortise.quantumLock : validators[at - 1]!;
  const install = encodeFunctionData({ abi: accountAbi, functionName: "installModule", args: [MODULE_TYPE.validator, mortise.quantumLock, encodeLockRoot(next)] });
  const remove = encodeFunctionData({
    abi: accountAbi,
    functionName: "uninstallModule",
    args: [MODULE_TYPE.validator, mortise.rootValidator, encodeAbiParameters([{ type: "address" }, { type: "bytes" }], [prev, "0x"])],
  });
  return { kind: "execute", calls: [{ to: vault, data: install }, { to: vault, data: remove }] };
}

/** One look at a vault's quantum lock: key, indices left, recovery, taint, and whether QuantumCheck calls it locked. */
export async function lockStatus(client: PublicClient, vault: Address) {
  const installed = await client.readContract({ address: vault, abi: accountAbi, functionName: "isModuleInstalled", args: [MODULE_TYPE.validator, mortise.quantumLock, "0x"] }).catch(() => false);
  if (!installed) return { installed: false as const };
  const L = { address: mortise.quantumLock, abi: quantumLockAbi } as const;
  const [key, tainted, pendingRecovery, paymasterOnly, locked] = await Promise.all([
    lockKeyOf(client, vault),
    client.readContract({ ...L, functionName: "isTainted", args: [vault] }),
    client.readContract({ ...L, functionName: "hasPendingRecovery", args: [vault] }),
    client.readContract({ ...L, functionName: "isPaymasterOnly", args: [vault] }),
    client.readContract({ address: mortise.quantumCheck, abi: quantumCheckAbi, functionName: "isLocked", args: [vault] }),
  ]);
  return { installed: true as const, key, tainted, pendingRecovery, paymasterOnly, locked };
}
