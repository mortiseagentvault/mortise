import {
  decodeEventLog,
  encodeAbiParameters,
  encodeFunctionData,
  hexToBytes,
  bytesToHex,
  keccak256,
  concat,
  toFunctionSelector,
  type Account,
  type Address,
  type Chain,
  type Hex,
  type PublicClient,
  type Transport,
  type WalletClient,
} from "viem";
import { cosignedAgentAbi, cosignedAgentFactoryAbi, gateAbi, quantumAgentAbi, quantumAgentFactoryAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";
import type { Action } from "./actions.ts";
import { TransactionRevertedError, type ActionReceipt, type SendOptions } from "./agent.ts";
import { decodeMortiseError, revertData } from "./errors.ts";
import type { HssSigner } from "./hss.ts";
import { headBlock, releaseIndex, signWithStore, type HssIndexStore } from "./hssIndex.ts";
import { restoreState, type RestoreCounter } from "./restore.ts";
import { assertKeyFree } from "./quantum.ts";
import { gate } from "./calls.ts";
import type { Call } from "./userop.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

const restoresOf = (client: PublicClient, key: QuantumAgentKey) => (key.counter ? (b?: bigint) => restoreState(client, key.counter!, b) : undefined);

/** A quantum agent's HSS key and the store that records its indices. */
export interface QuantumAgentKey {
  signer: HssSigner;
  store: HssIndexStore;
  /** The phrase's restore counter (restoreCounterOf): the record stops signing once the phrase was restored elsewhere after it. */
  counter?: RestoreCounter;
}

/** What the agent asks the Gate to do. */
export type GateCall = { kind: "execute"; vault: Address; actions: Action[] } | { kind: "trigger"; vault: Address; module: Address };

const F = { address: mortise.quantumAgents, abi: quantumAgentFactoryAbi } as const;
const CF = { address: mortise.cosignedAgents, abi: cosignedAgentFactoryAbi } as const;

/**
 * The address of a quantum agent v1 (MortiseQuantumAgent) for its first key, whether or not it exists yet. New agents
 * are co-signed (predictCosignedAgent).
 */
export function predictQuantumAgent(client: PublicClient, key: { quantumId: Hex; quantumRoot: Hex }): Promise<Address> {
  return client.readContract({ ...F, functionName: "predict", args: [key.quantumId, key.quantumRoot] });
}

/**
 * The address of a co-signed quantum agent (v1.1, MortiseCosignedAgent) for its co-signer and first key, whether or not
 * it exists yet; the vault names it in the Gate. Everything it does needs its HSS key and its co-signer, the only
 * account that can send its calls.
 */
export function predictCosignedAgent(client: PublicClient, cosigner: Address, key: { quantumId: Hex; quantumRoot: Hex }): Promise<Address> {
  return client.readContract({ ...CF, functionName: "predict", args: [cosigner, key.quantumId, key.quantumRoot] });
}

/**
 * Deploys the co-signed agent for this co-signer and key (anyone may pay), after checking no other contract ever held
 * the key. `created` is true only when this call's own transaction deployed it.
 */
export async function createCosignedAgent(client: PublicClient, wallet: Wallet, cosigner: Address, key: { quantumId: Hex; quantumRoot: Hex }): Promise<{ agent: Address; created: boolean }> {
  const agent = await predictCosignedAgent(client, cosigner, key);
  await assertKeyFree(client, key.quantumId, agent);
  const code = await client.getCode({ address: agent });
  if (code && code !== "0x") return { agent, created: false };
  const { request } = await client.simulateContract({ ...CF, account: wallet.account, functionName: "create", args: [cosigner, key.quantumId, key.quantumRoot] });
  const hash = await wallet.writeContract(request);
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`creating the co-signed agent reverted in ${hash}`);
  const created = r.logs.some((log) => {
    if (log.address.toLowerCase() !== mortise.cosignedAgents.toLowerCase()) return false;
    try {
      const ev = decodeEventLog({ abi: cosignedAgentFactoryAbi, data: log.data, topics: log.topics });
      return ev.eventName === "AgentCreated" && ev.args.agent.toLowerCase() === agent.toLowerCase();
    } catch {
      return false;
    }
  });
  return { agent, created };
}

/** Which quantum agent contract is at `agent`: v1 (MortiseQuantumAgent) or v1.1 (MortiseCosignedAgent). */
export type QuantumAgentVersion = "v1" | "v1.1";

/**
 * The runtime code hash of every agent each live factory deploys (the Gate is their only immutable), so an agent's
 * version is read from its code: never from a call that a failing RPC could answer wrongly.
 */
export const QUANTUM_AGENT_CODE_HASHES: Record<QuantumAgentVersion, Hex> = {
  v1: "0x638f6fb66ddf765e7f9c2cc3a6f360b560b88c9203be2c44e64f53b87fe2b26a",
  "v1.1": "0x9cc73a7804efb97210e22a48be8f732f5a173dc382e39f970b386c73190aceb4",
};

const versions = new Map<string, QuantumAgentVersion>();

/** The version of the Mortise quantum agent at `agent`, from its code; anything else is refused. */
export async function quantumAgentVersion(client: PublicClient, agent: Address): Promise<QuantumAgentVersion> {
  const key = `${await client.getChainId()}:${agent.toLowerCase()}`;
  const known = versions.get(key);
  if (known) return known;
  const code = await client.getCode({ address: agent });
  if (!code || code === "0x") throw new Error(`no quantum agent is deployed at ${agent}`);
  const hash = keccak256(code);
  const version = (Object.keys(QUANTUM_AGENT_CODE_HASHES) as QuantumAgentVersion[]).find((v) => QUANTUM_AGENT_CODE_HASHES[v] === hash);
  if (!version) throw new Error(`the contract at ${agent} is not a Mortise quantum agent`);
  versions.set(key, version);
  return version;
}

/**
 * Deploys a quantum agent v1 for this key (anyone may pay), after checking no other contract ever held the key. `created` is
 * true only when this call's own transaction deployed it, not when it existed or another transaction got there first.
 */
export async function createQuantumAgent(client: PublicClient, wallet: Wallet, key: { quantumId: Hex; quantumRoot: Hex }): Promise<{ agent: Address; created: boolean }> {
  const agent = await predictQuantumAgent(client, key);
  await assertKeyFree(client, key.quantumId, agent);
  const code = await client.getCode({ address: agent });
  if (code && code !== "0x") return { agent, created: false };
  const { request } = await client.simulateContract({ ...F, account: wallet.account, functionName: "create", args: [key.quantumId, key.quantumRoot] });
  const hash = await wallet.writeContract(request);
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`creating the quantum agent reverted in ${hash}`);
  const created = r.logs.some((log) => {
    if (log.address.toLowerCase() !== mortise.quantumAgents.toLowerCase()) return false;
    try {
      const ev = decodeEventLog({ abi: quantumAgentFactoryAbi, data: log.data, topics: log.topics });
      return ev.eventName === "AgentCreated" && ev.args.agent.toLowerCase() === agent.toLowerCase();
    } catch {
      return false;
    }
  });
  return { agent, created };
}

function gateCallData(c: GateCall): Hex {
  return c.kind === "execute"
    ? encodeFunctionData({ abi: gateAbi, functionName: "execute", args: [c.vault, c.actions] })
    : encodeFunctionData({ abi: gateAbi, functionName: "trigger", args: [c.vault, c.module] });
}

/**
 * The agent's key, its next HSS index (at `blockNumber`, or the latest block) and how many it has left before its
 * rotation-only indices; for a co-signed agent (v1.1), also its co-signer.
 */
export async function quantumAgentStatus(client: PublicClient, agent: Address, blockNumber?: bigint) {
  const version = await quantumAgentVersion(client, agent);
  const A = { address: agent, abi: quantumAgentAbi, blockNumber } as const;
  const [quantumId, quantumRoot, nextIndex, capacity, reserved, cosigner] = await Promise.all([
    client.readContract({ ...A, functionName: "quantumId" }),
    client.readContract({ ...A, functionName: "quantumRoot" }),
    client.readContract({ ...A, functionName: "nextIndex" }),
    client.readContract({ ...A, functionName: "CAPACITY" }),
    client.readContract({ ...A, functionName: "RESERVED" }),
    version === "v1.1" ? client.readContract({ address: agent, abi: cosignedAgentAbi, functionName: "cosigner", blockNumber }) : undefined,
  ]);
  return { version, quantumId, quantumRoot, cosigner, nextIndex: Number(nextIndex), left: Math.max(0, Number(capacity - reserved - nextIndex)) };
}

export interface QuantumActOptions extends SendOptions {
  /** Seconds the signed call stays valid (default 600). A call never sent stays valid until then. */
  validFor?: number;
}

/**
 * Has the quantum agent run a Gate call, sent by `relayer`, which pays the gas and is named in the signature so no
 * one else can send it; for a co-signed agent (v1.1) the relayer must be its co-signer. The Gate call is simulated as
 * the agent first and its gas set from that, so a call the Gate would refuse is never signed; the act transaction is
 * simulated again after signing and is not sent if the Gate would refuse it then. Returns the transaction hash once
 * broadcast (see quantumActReceipt).
 */
export async function sendAsQuantumAgent(client: PublicClient, relayer: Wallet, agent: Address, key: QuantumAgentKey, call: GateCall, o: QuantumActOptions = {}): Promise<Hex> {
  const status = await quantumAgentStatus(client, agent);
  const mine = key.signer.publicKey();
  if (status.quantumId.toLowerCase() !== mine.quantumId.toLowerCase() || status.quantumRoot.toLowerCase() !== mine.quantumRoot.toLowerCase()) {
    throw new Error("this HSS key is not the agent's current key");
  }
  const cosigned = status.version === "v1.1";
  if (cosigned && status.cosigner!.toLowerCase() !== relayer.account.address.toLowerCase()) {
    throw new Error(`only the agent's co-signer ${status.cosigner} can send its calls; nothing was signed`);
  }
  const data = gateCallData(call);
  try {
    await client.call({ account: agent, to: mortise.gate, data });
  } catch (err) {
    const d = revertData(err);
    const e = d ? decodeMortiseError(d) : undefined;
    throw Object.assign(new Error(`the Gate refuses this call: ${e ? `${e.name}(${e.args.map(String).join(", ")})` : "no reason given"}`), { cause: err, data: d });
  }
  const gateGas = ((await client.estimateGas({ account: agent, to: mortise.gate, data })) * 13n) / 10n + 30_000n;
  const block = await client.getBlock();
  const deadline = block.timestamp + BigInt(o.validFor ?? 600);
  const digest = keccak256(
    encodeAbiParameters(
      [{ type: "uint256" }, { type: "address" }, { type: "uint256" }, { type: "uint256" }, { type: "address" }, { type: "bytes" }],
      [BigInt(await client.getChainId()), agent, deadline, gateGas, relayer.account.address, data],
    ),
  );
  // The relayer pays the act: the Gate's gas plus the HSS check (about 0.65 million) and the call around it.
  const fees = await client.estimateFeesPerGas();
  const need = (gateGas + 1_000_000n) * fees.maxFeePerGas;
  const has = await client.getBalance({ address: relayer.account.address });
  if (has < need) throw new Error(`the relayer ${relayer.account.address} holds ${has} wei and the call may cost up to ${need}; nothing was signed`);
  if (o.shouldSend && !o.shouldSend()) throw new Error("the send was stopped before anything was signed");
  const { index, signature } = await signWithStore(key.signer, key.store, agent, async (b) => (await quantumAgentStatus(client, agent, b)).nextIndex, hexToBytes(digest), {
    restores: restoresOf(client, key),
    head: () => headBlock(client),
  });
  if (o.shouldSend && !o.shouldSend()) {
    // The signature never left this process, so its index may be handed out again.
    await releaseIndex(key.store, agent, index);
    throw new Error("the send was stopped before the transaction went out");
  }
  const sig = bytesToHex(signature);
  const actData = cosigned
    ? encodeFunctionData({ abi: cosignedAgentAbi, functionName: "act", args: [data, deadline, gateGas, sig] })
    : encodeFunctionData({ abi: quantumAgentAbi, functionName: "act", args: [data, deadline, gateGas, relayer.account.address, sig] });
  // The index is spent from here on: the RPC sees the signature. If the Gate would refuse now, it is not sent.
  const [ran, reason] = cosigned
    ? (await client.simulateContract({ account: relayer.account, address: agent, abi: cosignedAgentAbi, functionName: "act", args: [data, deadline, gateGas, sig] })).result
    : (await client.simulateContract({ account: relayer.account, address: agent, abi: quantumAgentAbi, functionName: "act", args: [data, deadline, gateGas, relayer.account.address, sig] })).result;
  if (!ran) {
    const e = decodeMortiseError(reason);
    throw new Error(`the Gate refuses this call now, so it was not sent: ${e ? e.name : reason.slice(0, 10)}`);
  }
  if (o.shouldSend && !o.shouldSend()) throw new Error("the send was stopped before the transaction went out");
  const gas = ((await client.estimateGas({ account: relayer.account, to: agent, data: actData })) * 12n) / 10n;
  const request = await relayer.prepareTransactionRequest({ to: agent, data: actData, gas });
  // The exact limit and fee are known now: a relayer short of them never broadcasts a transaction that would fail.
  const cost = request.gas * (request.maxFeePerGas ?? request.gasPrice ?? 0n);
  const balance = await client.getBalance({ address: relayer.account.address });
  if (balance < cost) throw new Error(`the relayer holds ${balance} wei and the transaction may cost up to ${cost}; it was not sent`);
  const signed = await relayer.signTransaction(request);
  const hash = keccak256(signed);
  if (o.shouldSend && !o.shouldSend()) throw new Error("the send was stopped before the transaction went out");
  o.onSigned?.(hash);
  await relayer.sendRawTransaction({ serializedTransaction: signed });
  return hash;
}

/** The Gate refused a quantum agent's call on chain; its index is spent. */
export class QuantumActRefusedError extends Error {
  readonly transactionHash: Hex;
  readonly reason: Hex;
  constructor(hash: Hex, reason: Hex) {
    const e = decodeMortiseError(reason);
    super(`the Gate refused the agent's call in ${hash}: ${e ? e.name : reason.slice(0, 10)}`);
    this.name = "QuantumActRefusedError";
    this.transactionHash = hash;
    this.reason = reason;
  }
}

/** Waits for an act transaction and lists the actions the Gate ran. Throws when it reverted or the Gate refused. */
export async function quantumActReceipt(client: PublicClient, agent: Address, hash: Hex, timeoutMs = 180_000): Promise<ActionReceipt> {
  const receipt = await client.waitForTransactionReceipt({ hash, timeout: timeoutMs });
  if (receipt.status !== "success") throw new TransactionRevertedError(hash);
  const executed: { adapter: Address; market: Hex }[] = [];
  for (const log of receipt.logs) {
    try {
      if (log.address.toLowerCase() === agent.toLowerCase()) {
        const ev = decodeEventLog({ abi: quantumAgentAbi, data: log.data, topics: log.topics });
        if (ev.eventName === "ActFailed") throw new QuantumActRefusedError(hash, ev.args.reason);
      } else if (log.address.toLowerCase() === mortise.gate.toLowerCase()) {
        const ev = decodeEventLog({ abi: gateAbi, data: log.data, topics: log.topics });
        if (ev.eventName === "ActionExecuted") executed.push({ adapter: ev.args.adapter, market: ev.args.market });
      }
    } catch (err) {
      if (err instanceof QuantumActRefusedError) throw err;
    }
  }
  return { transactionHash: hash, gasUsed: receipt.gasUsed, executed };
}

/**
 * Rotates the agent's HSS key to `next`, a key it never held (indices start from zero). Signed by the current key,
 * which may use its last, rotation-only indices for this. The rotation has no deadline, so it is sent at once by
 * `relayer` (for a co-signed agent, its co-signer). The new key gets its own index record (initIndex with the agent as
 * contract).
 */
export async function rotateQuantumAgent(client: PublicClient, relayer: Wallet, agent: Address, key: QuantumAgentKey, next: { quantumId: Hex; quantumRoot: Hex }): Promise<Hex> {
  await assertCosigner(client, relayer, agent);
  await assertCurrentKey(client, agent, key);
  await assertGas(client, relayer, 1_500_000n);
  await assertKeyFree(client, next.quantumId, agent);
  const used = await client.readContract({ address: agent, abi: quantumAgentAbi, functionName: "isKeyUsed", args: [keccak256(concat([next.quantumId, next.quantumRoot]))] });
  if (used || BigInt(next.quantumId) === 0n || BigInt(next.quantumRoot) === 0n) throw new Error("the agent would refuse this key (zero or held before)");
  const digest = keccak256(
    encodeAbiParameters(
      [{ type: "uint256" }, { type: "address" }, { type: "bytes4" }, { type: "bytes16" }, { type: "bytes32" }],
      [BigInt(await client.getChainId()), agent, toFunctionSelector("rotate(bytes16,bytes32,bytes)"), next.quantumId, next.quantumRoot],
    ),
  );
  const { signature } = await signWithStore(key.signer, key.store, agent, async (b) => (await quantumAgentStatus(client, agent, b)).nextIndex, hexToBytes(digest), {
    rotation: true,
    restores: restoresOf(client, key),
    head: () => headBlock(client),
  });
  const { request, result } = await client.simulateContract({
    account: relayer.account,
    address: agent,
    abi: quantumAgentAbi,
    functionName: "rotate",
    args: [next.quantumId, next.quantumRoot, bytesToHex(signature)],
  });
  if (!result) throw new Error("the agent would refuse this key (zero or held before); nothing was sent");
  const hash = await relayer.writeContract(request);
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`rotate reverted in ${hash}`);
  return hash;
}

/** The key must be the agent's current one; checked before anything is signed. */
async function assertCurrentKey(client: PublicClient, agent: Address, key: QuantumAgentKey): Promise<void> {
  const status = await quantumAgentStatus(client, agent);
  const mine = key.signer.publicKey();
  if (status.quantumId.toLowerCase() !== mine.quantumId.toLowerCase() || status.quantumRoot.toLowerCase() !== mine.quantumRoot.toLowerCase()) {
    throw new Error("this HSS key is not the agent's current key; nothing was signed");
  }
}

/** The sender must hold the ETH for `gas` at today's fee; checked before anything is signed. */
async function assertGas(client: PublicClient, sender: Wallet, gas: bigint): Promise<void> {
  const [fees, has] = await Promise.all([client.estimateFeesPerGas(), client.getBalance({ address: sender.account.address })]);
  if (has < gas * fees.maxFeePerGas) throw new Error(`${sender.account.address} holds ${has} wei and the call may cost up to ${gas * fees.maxFeePerGas}; nothing was signed`);
}

/** For a co-signed agent, only its co-signer sends anything; checked before anything is signed. */
async function assertCosigner(client: PublicClient, sender: Wallet, agent: Address): Promise<void> {
  if ((await quantumAgentVersion(client, agent)) !== "v1.1") return;
  const cosigner = await client.readContract({ address: agent, abi: cosignedAgentAbi, functionName: "cosigner" });
  if (cosigner.toLowerCase() !== sender.account.address.toLowerCase()) throw new Error(`only the agent's co-signer ${cosigner} can send this; nothing was signed`);
}

/**
 * Replaces a co-signed agent's co-signer, with both keys: signed by the agent's HSS key and sent by the current
 * co-signer. Calls signed for the old co-signer lapse. The new co-signer must be an account no one else can make call
 * the agent: an EOA, or a contract with its own access control.
 */
export async function setAgentCosigner(client: PublicClient, cosigner: Wallet, agent: Address, key: QuantumAgentKey, next: Address): Promise<Hex> {
  if ((await quantumAgentVersion(client, agent)) !== "v1.1") throw new Error("only a co-signed agent (v1.1) has a co-signer");
  await assertCosigner(client, cosigner, agent);
  if (BigInt(next) === 0n || next.toLowerCase() === mortise.gate.toLowerCase() || next.toLowerCase() === agent.toLowerCase()) {
    throw new Error("the agent would refuse this co-signer (zero, the Gate or itself)");
  }
  await assertCurrentKey(client, agent, key);
  await assertGas(client, cosigner, 1_500_000n);
  const digest = keccak256(
    encodeAbiParameters(
      [{ type: "uint256" }, { type: "address" }, { type: "bytes4" }, { type: "address" }],
      [BigInt(await client.getChainId()), agent, toFunctionSelector("setCosigner(address,bytes)"), next],
    ),
  );
  const { signature } = await signWithStore(key.signer, key.store, agent, async (b) => (await quantumAgentStatus(client, agent, b)).nextIndex, hexToBytes(digest), {
    restores: restoresOf(client, key),
    head: () => headBlock(client),
  });
  const { request } = await client.simulateContract({ account: cosigner.account, address: agent, abi: cosignedAgentAbi, functionName: "setCosigner", args: [next, bytesToHex(signature)] });
  const hash = await cosigner.writeContract(request);
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error(`setCosigner reverted in ${hash}`);
  return hash;
}

/**
 * The calls that move an agent's place in the Gate to another agent in one root operation, such as a quantum agent v1
 * to its co-signed successor: the new agent is named until `until` with the old one's adapters, open markets, caps and
 * open floor (read from the Gate for the adapters and tokens given), then the old one is removed. The new agent's caps
 * start a fresh window, so in the window of the move it may spend a full cap on top of what the old one spent. A module
 * that names the old agent as its keeper keeps it until the owner changes that module's settings.
 */
export async function moveAgentCalls(
  client: PublicClient,
  vault: Address,
  from: Address,
  to: Address,
  q: { until: bigint; adapters: Address[]; tokens: Address[] },
): Promise<Call[]> {
  if (q.until === 0n) throw new Error("until 0 removes the agent; give the time the Gate should stop naming the new agent");
  if (from.toLowerCase() === to.toLowerCase()) throw new Error("the new agent is the old one");
  const g = { address: mortise.gate, abi: gateAbi } as const;
  const calls: Call[] = [gate.setAgent(to, q.until)];
  for (const adapter of q.adapters) {
    const [canUse, open] = await Promise.all([
      client.readContract({ ...g, functionName: "canUse", args: [vault, from, adapter] }),
      client.readContract({ ...g, functionName: "hasOpenMarkets", args: [vault, from, adapter] }),
    ]);
    if (canUse) calls.push(gate.setAdapterAccess(to, adapter, true));
    if (open) calls.push(gate.setOpenMarkets(to, adapter, true));
  }
  for (const token of q.tokens) {
    const c = await client.readContract({ ...g, functionName: "cap", args: [vault, from, token] });
    if (c.limit !== 0n || c.period !== 0n) calls.push(gate.setCap(to, token, c.limit, c.period));
  }
  if (await client.readContract({ ...g, functionName: "hasOpenFloor", args: [vault, from] })) calls.push(gate.setOpenFloor(to, true));
  calls.push(gate.setAgent(from, 0n));
  return calls;
}
