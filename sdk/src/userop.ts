import {
  concat,
  decodeAbiParameters,
  decodeEventLog,
  decodeFunctionData,
  encodeAbiParameters,
  encodeFunctionData,
  numberToHex,
  hexToBigInt,
  keccak256,
  pad,
  size,
  slice,
  toFunctionSelector,
  toHex,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
  zeroAddress,
} from "viem";
import { accountAbi, entryPointAbi, factoryAbi, safe7579Abi } from "./abis.ts";
import { external, mortise, robinhood } from "./addresses.ts";
import { decodeMortiseError, revertData } from "./errors.ts";
import { assertAaveV3Separation, assertSafeGrants } from "./review.ts";
import { encodePasskeySignature, encodeRoot, encodeRootSignature, type Root } from "./root.ts";

/** One call the vault makes. */
export interface Call {
  to: Address;
  value?: bigint;
  data?: Hex;
}

/**
 * What a root userOp asks the vault to do. The root validator accepts only these three account functions. "single"
 * is execute with one call in ERC-7579's single mode, which a quantum lock's key rotation and a frozen gas tank's way
 * back require.
 */
export type RootCall =
  | { kind: "execute"; calls: Call[] }
  | { kind: "single"; call: Call }
  | { kind: "installModule"; moduleType: bigint; module: Address; initData: Hex }
  | { kind: "uninstallModule"; moduleType: bigint; module: Address; deInitData: Hex };

export const MODULE_TYPE = { validator: 1n, executor: 2n, fallback: 3n, hook: 4n } as const;

/** A quantum-locked vault's root op signs uninstallModule only for module types 1 to 4. */
export function assertLockedUninstallTypes(vault: Address, c: RootCall) {
  const types: bigint[] = [];
  if (c.kind === "uninstallModule") types.push(c.moduleType);
  const calls = c.kind === "single" ? [c.call] : c.kind === "execute" ? c.calls : [];
  for (const x of calls) {
    if (x.to.toLowerCase() !== vault.toLowerCase() || !x.data || x.data.slice(0, 10).toLowerCase() !== "0xa71763a8") continue;
    types.push((decodeFunctionData({ abi: accountAbi, data: x.data }).args as readonly [bigint, Address, Hex])[0]);
  }
  const known: bigint[] = Object.values(MODULE_TYPE);
  const wrong = types.find((t) => !known.includes(t));
  if (wrong !== undefined) throw new Error(`uninstallModule with module type ${wrong} is not signed for a locked vault: only types 1 to 4`);
}

const SCHEDULE_ABI = [{ type: "function", name: "schedule", inputs: [{ type: "bytes", name: "callData" }], outputs: [], stateMutability: "nonpayable" }] as const;
const SCHEDULE_SELECTOR = toFunctionSelector("schedule(bytes)").toLowerCase();

/**
 * Reads the callData of a root userOp back into a RootCall: execute in single or batch mode, installModule or
 * uninstallModule. Throws on anything else, including execute with another call type.
 */
export function decodeRootCall(data: Hex): RootCall {
  const d = decodeFunctionData({ abi: accountAbi, data });
  if (d.functionName === "installModule") {
    const [moduleType, module, initData] = d.args;
    return { kind: "installModule", moduleType, module, initData };
  }
  if (d.functionName === "uninstallModule") {
    const [moduleType, module, deInitData] = d.args;
    return { kind: "uninstallModule", moduleType, module, deInitData };
  }
  if (d.functionName !== "execute") throw new Error(`${d.functionName} is not a root call`);
  const [mode, packed] = d.args;
  // The first byte of the mode is the call type, as Safe7579 and the timelock read it.
  const callType = mode.slice(2, 4);
  if (callType === "00") {
    if (size(packed) < 52) throw new Error("a single call shorter than a target and a value");
    return { kind: "single", call: { to: slice(packed, 0, 20), value: hexToBigInt(slice(packed, 20, 52)), data: size(packed) > 52 ? slice(packed, 52) : "0x" } };
  }
  if (callType === "01") {
    const [executions] = decodeAbiParameters([{ type: "tuple[]", components: executionComponents }], packed);
    return { kind: "execute", calls: executions.map((e) => ({ to: e.target, value: e.value, data: e.callData })) };
  }
  throw new Error(`execute with call type 0x${callType}`);
}

/**
 * The root calls that `c` schedules on a timelock, and those they schedule in turn, at most two levels down: on the
 * vault's hook, and on any of Mortise's timelocks, since a root call can install one and schedule on it in the same
 * operation. The timelock runs a scheduled call later as the callData of a new root userOp. With `strict`, scheduled
 * data this SDK cannot read throws; otherwise it is skipped.
 */
export function scheduledRootCalls(c: RootCall, hook: Address, o: { strict: boolean }): RootCall[] {
  const out: RootCall[] = [];
  const timelocks = timelocksOf(hook);
  const visit = (rc: RootCall, depth: number) => {
    for (const x of rc.kind === "single" ? [rc.call] : rc.kind === "execute" ? rc.calls : []) {
      if (!timelocks.has(x.to.toLowerCase())) continue;
      let inner: RootCall | undefined;
      try {
        inner = readSchedule(x, depth);
      } catch (e) {
        if (o.strict) throw e;
        continue;
      }
      if (!inner) continue;
      out.push(inner);
      visit(inner, depth + 1);
    }
  };
  visit(c, 0);
  return out;
}

/** Mortise's timelocks and the vault's hook, lowercased: where a root call can schedule another. */
export function timelocksOf(hook: Address): Set<string> {
  const out = new Set([mortise.timelock, mortise.quantumTimelock, mortise.lockV2Timelock].map((a) => a.toLowerCase()));
  if (hook !== zeroAddress) out.add(hook.toLowerCase());
  return out;
}

/**
 * The root call a schedule(bytes) call stores, or undefined when `x` is another call. `depth` is how many schedules
 * already wrap it: a third level, or stored data that is not an installModule, an uninstallModule or an execute with
 * a single or batch call, throws.
 */
export function readSchedule(x: Call, depth: number): RootCall | undefined {
  if (!x.data || x.data.slice(0, 10).toLowerCase() !== SCHEDULE_SELECTOR) return undefined;
  if (depth >= 2) throw new Error("the call nests schedules more than two deep; it is not signed");
  try {
    return decodeRootCall(decodeFunctionData({ abi: SCHEDULE_ABI, data: x.data }).args[0]);
  } catch {
    throw new Error("the call schedules data that is not an installModule, an uninstallModule or an execute with a single or batch call; it is not signed");
  }
}

/**
 * assertLockedUninstallTypes for what a locked vault schedules on its hook: a root call that schedules an
 * uninstallModule of a module type outside 1 to 4, on its own or inside a scheduled execute, is not signed either.
 */
export function assertScheduledUninstallTypes(vault: Address, c: RootCall, hook: Address) {
  for (const inner of scheduledRootCalls(c, hook, { strict: true })) {
    try {
      assertLockedUninstallTypes(vault, inner);
    } catch (e) {
      throw new Error(`the call schedules on the timelock what is not signed: ${(e as Error).message}`);
    }
  }
}

/** ERC-7579 batch mode: call type 0x01, default exec type, no selector or payload. */
const BATCH_MODE: Hex = pad("0x01", { dir: "right", size: 32 });
/** ERC-7579 single mode: call type 0x00, default exec type. */
const SINGLE_MODE: Hex = pad("0x00", { size: 32 });

/** The callData of a root userOp. */
const executionComponents = [
  { name: "target", type: "address" },
  { name: "value", type: "uint256" },
  { name: "callData", type: "bytes" },
] as const;

export function encodeRootCall(c: RootCall): Hex {
  if (c.kind === "execute") {
    if (c.calls.length === 0) throw new Error("nothing to execute");
    const executions = encodeAbiParameters(
      [{ type: "tuple[]", components: executionComponents }],
      [c.calls.map((x) => ({ target: x.to, value: x.value ?? 0n, callData: x.data ?? "0x" }))],
    );
    return encodeFunctionData({ abi: accountAbi, functionName: "execute", args: [BATCH_MODE, executions] });
  }
  if (c.kind === "single") {
    // ExecutionLib.encodeSingle: target, value and callData packed.
    const execution = concat([c.call.to, pad(toHex(c.call.value ?? 0n), { size: 32 }), c.call.data ?? "0x"]);
    return encodeFunctionData({ abi: accountAbi, functionName: "execute", args: [SINGLE_MODE, execution] });
  }
  if (c.kind === "installModule") {
    return encodeFunctionData({ abi: accountAbi, functionName: "installModule", args: [c.moduleType, c.module, c.initData] });
  }
  // Removing the root validator or a quantum lock would lock the vault for good: the Safe's own owner is sealed.
  const roots = [mortise.rootValidator, mortise.quantumLock, mortise.lockV2].map((r) => r.toLowerCase());
  if (c.moduleType === MODULE_TYPE.validator && roots.includes(c.module.toLowerCase())) {
    throw new Error("refusing to remove the vault's root (the root validator or the quantum lock): the vault would have no way in");
  }
  return encodeFunctionData({ abi: accountAbi, functionName: "uninstallModule", args: [c.moduleType, c.module, c.deInitData] });
}

/** EntryPoint v0.7 PackedUserOperation. */
export interface PackedUserOperation {
  sender: Address;
  nonce: bigint;
  initCode: Hex;
  callData: Hex;
  accountGasLimits: Hex;
  preVerificationGas: bigint;
  gasFees: Hex;
  paymasterAndData: Hex;
  signature: Hex;
}

/** The unpacked fields a userOp is built from. */
export interface UserOperation {
  sender: Address;
  nonce: bigint;
  factory?: Address;
  factoryData?: Hex;
  callData: Hex;
  callGasLimit: bigint;
  verificationGasLimit: bigint;
  preVerificationGas: bigint;
  maxFeePerGas: bigint;
  maxPriorityFeePerGas: bigint;
  paymaster?: Address;
  paymasterVerificationGasLimit?: bigint;
  paymasterPostOpGasLimit?: bigint;
  paymasterData?: Hex;
  signature: Hex;
}

const u128 = (v: bigint) => pad(toHex(v), { size: 16 });

export function packUserOp(op: UserOperation): PackedUserOperation {
  return {
    sender: op.sender,
    nonce: op.nonce,
    initCode: op.factory ? concat([op.factory, op.factoryData ?? "0x"]) : "0x",
    callData: op.callData,
    accountGasLimits: concat([u128(op.verificationGasLimit), u128(op.callGasLimit)]),
    preVerificationGas: op.preVerificationGas,
    gasFees: concat([u128(op.maxPriorityFeePerGas), u128(op.maxFeePerGas)]),
    paymasterAndData: op.paymaster
      ? concat([
          op.paymaster,
          u128(op.paymasterVerificationGasLimit ?? 0n),
          u128(op.paymasterPostOpGasLimit ?? 0n),
          op.paymasterData ?? "0x",
        ])
      : "0x",
    signature: op.signature,
  };
}

/** The nonce of the vault's next root userOp: Safe7579 picks the validator from the nonce key. */
export async function rootNonce(client: PublicClient, vault: Address): Promise<bigint> {
  return client.readContract({
    address: external.safe7579,
    abi: safe7579Abi,
    functionName: "getNonce",
    args: [vault, mortise.rootValidator],
  });
}

/**
 * The EntryPoint v0.7 hash of `op` on Robinhood Chain, computed here rather than asked of the RPC, so a node that
 * lies cannot get a signature on an operation this code did not build. `client` is kept for compatibility.
 */
export async function userOpHash(_client: PublicClient | undefined, op: UserOperation): Promise<Hex> {
  const p = packUserOp(op);
  const inner = keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "uint256" }, { type: "bytes32" }, { type: "bytes32" }, { type: "bytes32" }, { type: "uint256" }, { type: "bytes32" }, { type: "bytes32" }],
      [p.sender, p.nonce, keccak256(p.initCode), keccak256(p.callData), p.accountGasLimits, p.preVerificationGas, p.gasFees, keccak256(p.paymasterAndData)],
    ),
  );
  return keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "address" }, { type: "uint256" }], [inner, external.entryPoint, BigInt(robinhood.id)]));
}

/**
 * Runs the root call as the EntryPoint would, without a signature, and returns the gas it used. A revert here
 * (for instance the timelock's NotScheduled) would also revert inside the userOp.
 */
export async function simulateRootCall(client: PublicClient, vault: Address, callData: Hex): Promise<bigint> {
  try {
    await client.call({ account: external.entryPoint, to: vault, data: callData });
  } catch (err) {
    throw await explainRootFailure(client, vault, callData, err);
  }
  return client.estimateGas({ account: external.entryPoint, to: vault, data: callData });
}

/** A root call that failed, with the reason Safe7579 hid behind ExecutionFailed when it can be recovered. */
export class RootCallError extends Error {
  /** Where the failure came from: the vault's hook (such as the timelock), one call of the batch, or a module's install. */
  readonly source: "hook" | "call" | "install" | "account";
  /** Index of the failing call in the batch, when source is "call". */
  readonly callIndex: number | undefined;
  /** The revert data that carries the reason; decode it with decodeMortiseError. */
  readonly data: Hex | undefined;
  constructor(message: string, source: "hook" | "call" | "install" | "account", data: Hex | undefined, cause: unknown, callIndex?: number) {
    super(message, { cause });
    this.name = "RootCallError";
    this.source = source;
    this.data = data;
    this.callIndex = callIndex;
  }
}

/**
 * Safe7579 runs the hook and every batch through Safe module calls and reverts with a bare ExecutionFailed, which
 * drops the reason. This replays the hook's preCheck, then the batch call by call, as the vault, to find it.
 */
async function explainRootFailure(client: PublicClient, vault: Address, callData: Hex, err: unknown): Promise<unknown> {
  const data = revertData(err);
  if (!data || decodeMortiseError(data)?.name !== "ExecutionFailed") {
    return new RootCallError(`root call failed: ${describe(data)}`, "account", data, err);
  }
  const hook = await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" });
  if (hook !== zeroAddress) {
    try {
      // Safe7579 passes the account call with the EntryPoint appended as the sender.
      const preCheck = encodeFunctionData({ abi: hookAbi, functionName: "preCheck", args: [external.entryPoint, 0n, concat([callData, external.entryPoint])] });
      await client.call({ account: vault, to: hook, data: preCheck });
    } catch (hookErr) {
      const hookData = revertData(hookErr);
      return new RootCallError(`the vault's hook ${hook} refused the call: ${describe(hookData)}`, "hook", hookData, err);
    }
  }
  const decoded = decodeFunctionData({ abi: accountAbi, data: callData });
  if (decoded.functionName === "installModule") {
    // The data Safe7579 hands to onInstall for each module type; other types (such as multi-type installs)
    // are not replayed, so a revert is never pinned on the wrong cause.
    const [moduleType, module, initData] = decoded.args;
    let moduleInitData: Hex | undefined;
    if (moduleType === MODULE_TYPE.validator || moduleType === MODULE_TYPE.executor || moduleType === MODULE_TYPE.hook) moduleInitData = initData;
    else if (moduleType === MODULE_TYPE.fallback) moduleInitData = decodeAbiParameters([{ type: "bytes4" }, { type: "bytes1" }, { type: "bytes" }], initData)[2];
    else if (moduleType === 8n || moduleType === 9n) moduleInitData = decodeAbiParameters([{ type: "uint256" }, { type: "bytes" }], initData)[1];
    if (moduleInitData !== undefined) {
      try {
        await client.call({ account: vault, to: module, data: encodeFunctionData({ abi: moduleAbi, functionName: "onInstall", args: [moduleInitData] }) });
      } catch (installErr) {
        const installData = revertData(installErr);
        return new RootCallError(`${module} refused to install: ${describe(installData)}`, "install", installData, err);
      }
    }
  }
  if (decoded.functionName === "execute") {
    const [mode, packed] = decoded.args;
    const executions =
      mode === SINGLE_MODE
        ? [{ target: slice(packed, 0, 20), value: hexToBigInt(slice(packed, 20, 52)), callData: size(packed) > 52 ? slice(packed, 52) : ("0x" as Hex) }]
        : decodeAbiParameters([{ type: "tuple[]", components: executionComponents }], packed)[0];
    try {
      const [block] = await client.simulateBlocks({
        blocks: [{ calls: executions.map((e) => ({ account: vault, to: e.target, value: e.value, data: e.callData })) }],
      });
      const i = block?.calls.findIndex((c) => c.status === "failure") ?? -1;
      if (i >= 0) {
        const failed = block!.calls[i]!;
        const callErr = (failed as { error?: unknown }).error;
        const callData_ = revertData(callErr) ?? ((failed as { data?: Hex }).data !== "0x" ? (failed as { data?: Hex }).data : undefined);
        return new RootCallError(`call ${i} to ${executions[i]!.target} failed: ${describe(callData_)}`, "call", callData_, err, i);
      }
    } catch {
      // The RPC may not support eth_simulateV1; the plain ExecutionFailed is all there is.
    }
  }
  return new RootCallError("root call failed: ExecutionFailed (no reason recovered)", "account", data, err);
}

function describe(data: Hex | undefined): string {
  if (!data) return "no revert data";
  const d = decodeMortiseError(data);
  if (!d) return `unknown error ${data.slice(0, 10)}`;
  return d.args.length ? `${d.name}(${d.args.map(String).join(", ")})` : d.name;
}

const moduleAbi = [
  { type: "function", name: "onInstall", inputs: [{ type: "bytes" }], outputs: [], stateMutability: "nonpayable" },
] as const;

const hookAbi = [
  {
    type: "function",
    name: "preCheck",
    inputs: [{ type: "address" }, { type: "uint256" }, { type: "bytes" }],
    outputs: [{ type: "bytes" }],
    stateMutability: "nonpayable",
  },
] as const;

/** A key that signs root userOps: its index in the root and how it signs a userOp hash. */
export interface RootKeySigner {
  index: number;
  sign(userOpHash: Hex): Promise<Hex>;
}

/** An ECDSA member signs the EIP-191 hash of the userOp hash. */
export function ecdsaRootSigner(index: number, account: { signMessage(a: { message: { raw: Hex } }): Promise<Hex> }): RootKeySigner {
  return { index, sign: (hash) => account.signMessage({ message: { raw: hash } }) };
}

/** Fields a gas sponsor adds; see ERC-4337 v0.7. */
export interface PaymasterFields {
  paymaster: Address;
  paymasterVerificationGasLimit: bigint;
  paymasterPostOpGasLimit: bigint;
  paymasterData: Hex;
}

export interface RootOpOptions {
  /** The vault's root, to encode the signatures in the format it expects. */
  root: Root;
  signers: RootKeySigner[];
  /** Creates the vault in the same userOp when it does not exist yet. */
  create?: { salt: bigint };
  /**
   * Asked for paymaster fields; required when the vault is in paymaster-only mode. With a bundler it is asked
   * twice, as ERC-7677's pm_getPaymasterStubData and pm_getPaymasterData: `stub: true` before the gas estimate,
   * for fields that need not validate, then `stub: false` over the final gas values.
   */
  paymaster?: (op: UserOperation, phase: { stub: boolean }) => Promise<PaymasterFields>;
  /** When set, gas and the priority fee come from this bundler's estimates (never lower than the SDK's own). */
  bundlerUrl?: string;
  /** Overrides for the gas fields. */
  gas?: Partial<Pick<UserOperation, "callGasLimit" | "verificationGasLimit" | "preVerificationGas" | "maxFeePerGas" | "maxPriorityFeePerGas">>;
}

/**
 * Builds and signs a root userOp. The call is simulated first; the signatures cover every field, including gas
 * and paymaster, so nothing is changed after signing.
 */
export async function buildRootOp(client: PublicClient, vault: Address, call: RootCall, o: RootOpOptions): Promise<UserOperation> {
  const callData = encodeRootCall(call);
  const exists = (await client.getCode({ address: vault }))?.length ? true : false;
  let factory: Address | undefined;
  let factoryData: Hex | undefined;
  if (!exists) {
    if (!o.create) throw new Error(`vault ${vault} does not exist; pass create to deploy it in this userOp`);
    factory = mortise.factory;
    factoryData = encodeFunctionData({ abi: factoryAbi, functionName: "createVault", args: [encodeRoot(o.root), o.create.salt] });
  }
  // A new vault has no hook yet and no debt; an existing one is read for what it schedules.
  const hook = exists ? await client.readContract({ address: vault, abi: safe7579Abi, functionName: "getActiveHook" }) : zeroAddress;
  await assertAaveV3Separation(client, vault, call, hook);
  await assertSafeGrants(client, vault, call, hook);
  // Without code at the vault the call cannot be simulated, so a first userOp gets a fixed call gas limit.
  const callGas = o.gas?.callGasLimit ?? (exists ? ((await simulateRootCall(client, vault, callData)) * 13n) / 10n + 50_000n : 3_000_000n);
  const block = await client.getBlock();
  const base = block.baseFeePerGas ?? (await client.getGasPrice());
  const op: UserOperation = {
    sender: vault,
    nonce: await rootNonce(client, vault),
    factory,
    factoryData,
    callData,
    callGasLimit: callGas,
    verificationGasLimit: o.gas?.verificationGasLimit ?? (exists ? 800_000n : 2_500_000n),
    preVerificationGas: o.gas?.preVerificationGas ?? 100_000n,
    maxFeePerGas: o.gas?.maxFeePerGas ?? base * 2n + (o.gas?.maxPriorityFeePerGas ?? 0n),
    maxPriorityFeePerGas: o.gas?.maxPriorityFeePerGas ?? 0n,
    signature: "0x",
  };
  // The sponsor's fields go in before the bundler estimates, as their bytes and checks cost gas too; then the
  // sponsor is asked again for fields over the final gas values (as ERC-7677's stub and final data).
  if (o.paymaster && o.bundlerUrl) Object.assign(op, await o.paymaster(op, { stub: true }));
  if (o.bundlerUrl) {
    const indices = o.signers.map((sg) => sg.index);
    await applyBundlerGas(o.bundlerUrl, op, dummyRootSignature(o.root, indices), keysAllowance(o.root, indices) + (op.paymaster ? 0n : 25_000n), o.gas);
  }
  // The final fields are kept as returned: a verifying paymaster signs its own gas limits, so changing them
  // here would break its signature. The bundler's estimates are already in the op it receives.
  if (o.paymaster) Object.assign(op, await o.paymaster(op, { stub: false }));
  const hash = await userOpHash(client, op);
  const sigs = await Promise.all(o.signers.map(async (s) => ({ index: s.index, signature: await s.sign(hash) })));
  op.signature = encodeRootSignature(o.root, sigs);
  return op;
}

/** A signature of the right shape that fails validation without reverting, for gas estimation only. */
/**
 * A signature of the right shape for gas estimation, for the members that will sign (by index; the first
 * `threshold` members when not given), so the estimate runs the same validation path as the real one.
 */
export function dummyRootSignature(root: Root, signerIndices?: number[]): Hex {
  const ecdsa = concat([pad("0xff", { size: 32 }), pad("0xff", { size: 32 }), "0x1b"]);
  const passkey = encodePasskeySignature({
    authenticatorData: pad("0x", { size: 37 }),
    clientDataJSON: `{"type":"webauthn.get","challenge":"${"A".repeat(43)}","origin":"https://mortiseagentvault.xyz"}`,
    r: 1n,
    s: 1n,
  });
  const sigs = signingIndices(root, signerIndices).map((index) => ({ index, signature: root.members[index]!.type === "ecdsa" ? ecdsa : passkey }));
  return encodeRootSignature(root, sigs);
}

/** Verification gas the real keys' signatures cost above the dummy's (see applyBundlerGas). */
export function keysAllowance(root: Root, signerIndices?: number[]): bigint {
  return signingIndices(root, signerIndices)
    .map((i) => root.members[i]!)
    .reduce((g, m, i) => g + (m.type === "ecdsa" ? (i === 0 ? 5_000n : 15_000n) : i === 0 ? 20_000n : 40_000n), 0n);
}

function signingIndices(root: Root, signerIndices?: number[]): number[] {
  const all = signerIndices?.length ? [...new Set(signerIndices)].sort((a, b) => a - b) : root.members.map((_, i) => i);
  return all.slice(0, root.threshold).filter((i) => i >= 0 && i < root.members.length);
}

/**
 * Takes gas limits and the priority fee from a bundler's estimate, run with `dummySignature` (a signature of the real
 * shape). `verificationAllowance` is added to the estimated verification limit for what the dummy does not cost;
 * limits the caller fixed are sent as they are and kept.
 */
export async function applyBundlerGas(url: string, op: UserOperation, dummySignature: Hex, verificationAllowance: bigint, fixed: RootOpOptions["gas"]): Promise<void> {
  const est = await bundlerRpc<{
    preVerificationGas: Hex;
    verificationGasLimit: Hex;
    callGasLimit: Hex;
    paymasterVerificationGasLimit?: Hex | null;
    paymasterPostOpGasLimit?: Hex | null;
  }>(url, "eth_estimateUserOperationGas", [
    // Rundler returns any limit the request already carries unchanged; 0 means "estimate it". So the limits
    // go out as 0 unless the caller fixed them.
    rpcUserOp({
      ...op,
      signature: dummySignature,
      verificationGasLimit: fixed?.verificationGasLimit ?? 0n,
      callGasLimit: fixed?.callGasLimit ?? 0n,
      preVerificationGas: fixed?.preVerificationGas ?? 0n,
    }),
    external.entryPoint,
  ]);
  const max = (a: bigint, b: bigint) => (a > b ? a : b);
  // Paid in full, not metered: the estimate plus a margin for a price move before the op is sent.
  if (fixed?.preVerificationGas === undefined) op.preVerificationGas = (BigInt(est.preVerificationGas) * 12n) / 10n;
  // A bundler rejects limits far above what the op uses (Rundler: under 40% of the verification limit used, as
  // seen on Robinhood Chain), so the limits come from its estimate, not from fixed defaults. The estimate runs
  // with the dummy signature, which costs less than the real one: measured on a mainnet fork, a real first
  // member costs about 0.7k more (ECDSA) or 9.4k more (passkey), and the validator stops at the dummy's first
  // member, so each further one adds about 8k (ECDSA) or 25k (passkey). The allowance covers that with room.
  // The estimate also runs with fees at zero, so a vault that pays its own gas spends more than estimated on
  // the prefund (about 46k more, seen between a vault's first and later userOps): 25k on top of Rundler's 30k.
  if (fixed?.verificationGasLimit === undefined) op.verificationGasLimit = (BigInt(est.verificationGasLimit) * 11n) / 10n + verificationAllowance;
  if (fixed?.callGasLimit === undefined) op.callGasLimit = (BigInt(est.callGasLimit) * 11n) / 10n;
  // ERC-7677's final paymaster data carries no gas limits, so the bundler's estimates are kept here.
  if (op.paymaster) {
    if (est.paymasterVerificationGasLimit) op.paymasterVerificationGasLimit = max(op.paymasterVerificationGasLimit ?? 0n, (BigInt(est.paymasterVerificationGasLimit) * 13n) / 10n);
    if (est.paymasterPostOpGasLimit) op.paymasterPostOpGasLimit = max(op.paymasterPostOpGasLimit ?? 0n, BigInt(est.paymasterPostOpGasLimit));
  }
  try {
    // A little over the bundler's minimum, in case it moves between this call and the send.
    const tip = (BigInt(await bundlerRpc<Hex>(url, "rundler_maxPriorityFeePerGas", [])) * 105n) / 100n + 1n;
    if (tip > op.maxPriorityFeePerGas) {
      op.maxFeePerGas += tip - op.maxPriorityFeePerGas;
      op.maxPriorityFeePerGas = tip;
    }
  } catch {
    // A bundler without this method takes the fees as they are.
  }
}

/** The outcome of a userOp, read from the EntryPoint's events. */
export interface UserOpResult {
  userOpHash: Hex;
  transactionHash: Hex;
  success: boolean;
  actualGasCost: bigint;
  revertReason?: Hex;
}

function readResult(logs: readonly { address: Address; data: Hex; topics: readonly Hex[] }[], hash: Hex, tx: Hex): UserOpResult {
  let result: UserOpResult | undefined;
  let revertReason: Hex | undefined;
  for (const log of logs) {
    if (log.address.toLowerCase() !== external.entryPoint.toLowerCase()) continue;
    try {
      const ev = decodeEventLog({ abi: entryPointAbi, data: log.data, topics: log.topics as [Hex, ...Hex[]] });
      if (ev.eventName === "UserOperationEvent" && ev.args.userOpHash === hash) {
        result = { userOpHash: hash, transactionHash: tx, success: ev.args.success, actualGasCost: ev.args.actualGasCost };
      } else if (ev.eventName === "UserOperationRevertReason" && ev.args.userOpHash === hash) {
        revertReason = ev.args.revertReason;
      }
    } catch {
      // Other EntryPoint events are not needed here.
    }
  }
  if (!result) throw new Error(`no UserOperationEvent for ${hash} in ${tx}`);
  return revertReason ? { ...result, revertReason } : result;
}

/**
 * Sends a signed userOp straight to the EntryPoint from an ordinary account, which acts as its own bundler and
 * is paid the gas back by the vault (or the paymaster). No third-party bundler is needed.
 */
export async function sendUserOpDirect(
  client: PublicClient,
  wallet: WalletClient<Transport, Chain, Account>,
  op: UserOperation,
): Promise<UserOpResult> {
  const hash = await userOpHash(client, op);
  const tx = await wallet.writeContract({
    address: external.entryPoint,
    abi: entryPointAbi,
    functionName: "handleOps",
    args: [[packUserOp(op)], wallet.account.address],
  });
  const receipt = await client.waitForTransactionReceipt({ hash: tx });
  if (receipt.status !== "success") throw new Error(`handleOps reverted in ${tx}`);
  return readResult(receipt.logs, hash, tx);
}

function rpcUserOp(op: UserOperation) {
  const q = (v: bigint) => numberToHex(v);
  return {
    sender: op.sender,
    nonce: q(op.nonce),
    ...(op.factory ? { factory: op.factory, factoryData: op.factoryData ?? "0x" } : {}),
    callData: op.callData,
    callGasLimit: q(op.callGasLimit),
    verificationGasLimit: q(op.verificationGasLimit),
    preVerificationGas: q(op.preVerificationGas),
    maxFeePerGas: q(op.maxFeePerGas),
    maxPriorityFeePerGas: q(op.maxPriorityFeePerGas),
    ...(op.paymaster
      ? {
          paymaster: op.paymaster,
          paymasterVerificationGasLimit: q(op.paymasterVerificationGasLimit ?? 0n),
          paymasterPostOpGasLimit: q(op.paymasterPostOpGasLimit ?? 0n),
          paymasterData: op.paymasterData ?? "0x",
        }
      : {}),
    signature: op.signature,
  };
}

/** An error the bundler answered with, as opposed to one on the way to it. */
export class BundlerError extends Error {
  readonly code: number;
  constructor(method: string, code: number, message: string) {
    super(`${method}: ${message}`);
    this.name = "BundlerError";
    this.code = code;
  }
}

async function bundlerRpc<T>(url: string, method: string, params: unknown[]): Promise<T> {
  const res = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(30_000),
  });
  // Rate limits and server errors are on the way, whatever the body says.
  if (res.status === 429 || res.status >= 500) throw new Error(`${method}: HTTP ${res.status} from the bundler`);
  const text = await res.text();
  let body: { result?: T; error?: { code: number; message: string; data?: unknown } };
  try {
    body = JSON.parse(text);
  } catch {
    throw new Error(`${method}: HTTP ${res.status} from the bundler`);
  }
  if (body.error) throw new BundlerError(method, body.error.code, body.error.message);
  if (!res.ok) throw new BundlerError(method, res.status, `HTTP ${res.status}`);
  return body.result as T;
}

/** Sends a signed userOp through an ERC-4337 bundler (for Robinhood Chain, Alchemy's) and waits for it. */
export async function sendUserOpToBundler(
  client: PublicClient,
  bundlerUrl: string,
  op: UserOperation,
  timeoutMs = 120_000,
): Promise<UserOpResult> {
  // The hash is known before sending, so a send whose answer is lost can still be polled. Sending the same op
  // again is safe: its nonce lets it run only once.
  const hash = await userOpHash(client, op);
  try {
    await bundlerRpc<Hex>(bundlerUrl, "eth_sendUserOperation", [rpcUserOp(op), external.entryPoint]);
  } catch (err) {
    throw Object.assign(new Error(`${err instanceof Error ? err.message : String(err)} (userOp ${hash})`, { cause: err }), { userOpHash: hash });
  }
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    // The userOp is already sent: a poll that fails on the way is retried until the deadline, while an
    // answer from the bundler itself (such as a revoked key) ends the wait.
    const r = await bundlerRpc<{ receipt?: { transactionHash: Hex } } | null>(bundlerUrl, "eth_getUserOperationReceipt", [hash]).catch((e) => {
      if (e instanceof BundlerError) throw e;
      return null;
    });
    if (r?.receipt) {
      // The bundler may see the block before this client's RPC does.
      const receipt = await client.waitForTransactionReceipt({ hash: r.receipt.transactionHash, timeout: Math.max(deadline - Date.now(), 30_000) });
      return readResult(receipt.logs, hash, r.receipt.transactionHash);
    }
    await new Promise((f) => setTimeout(f, 2_000));
  }
  throw new Error(`userOp ${hash} not included within ${timeoutMs / 1000} s`);
}
