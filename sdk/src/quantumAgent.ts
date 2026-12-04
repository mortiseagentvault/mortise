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
import { gateAbi, quantumAgentAbi, quantumAgentFactoryAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";
import type { Action } from "./actions.ts";
import { TransactionRevertedError, type ActionReceipt, type SendOptions } from "./agent.ts";
import { decodeMortiseError, revertData } from "./errors.ts";
import type { HssSigner } from "./hss.ts";
import { headBlock, releaseIndex, restoreGeneration, signWithStore, type HssIndexStore } from "./hssIndex.ts";

const generationOf = (client: PublicClient, key: QuantumAgentKey) => (key.counter ? (b?: bigint) => restoreGeneration(client, key.counter!, b) : undefined);
import { assertKeyFree } from "./quantum.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

/** A quantum agent's HSS key and the store that records its indices. */
export interface QuantumAgentKey {
  signer: HssSigner;
  store: HssIndexStore;
  /** The phrase's restore counter: the record stops signing once the phrase was restored elsewhere after it. */
  counter?: Address;
}

/** What the agent asks the Gate to do. */
export type GateCall = { kind: "execute"; vault: Address; actions: Action[] } | { kind: "trigger"; vault: Address; module: Address };

const F = { address: mortise.quantumAgents, abi: quantumAgentFactoryAbi } as const;

/** The agent's address for its first key, whether or not it exists yet; the vault names it in the Gate. */
export function predictQuantumAgent(client: PublicClient, key: { quantumId: Hex; quantumRoot: Hex }): Promise<Address> {
  return client.readContract({ ...F, functionName: "predict", args: [key.quantumId, key.quantumRoot] });
}

/**
 * Deploys the agent for this key (anyone may pay), after checking no other contract ever held the key. `created` is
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

/** The agent's next HSS index (at `blockNumber`, or the latest block) and how many it has left before its rotation-only indices. */
export async function quantumAgentStatus(client: PublicClient, agent: Address, blockNumber?: bigint) {
  const A = { address: agent, abi: quantumAgentAbi, blockNumber } as const;
  const [quantumId, quantumRoot, nextIndex, capacity, reserved] = await Promise.all([
    client.readContract({ ...A, functionName: "quantumId" }),
    client.readContract({ ...A, functionName: "quantumRoot" }),
    client.readContract({ ...A, functionName: "nextIndex" }),
    client.readContract({ ...A, functionName: "CAPACITY" }),
    client.readContract({ ...A, functionName: "RESERVED" }),
  ]);
  return { quantumId, quantumRoot, nextIndex: Number(nextIndex), left: Math.max(0, Number(capacity - reserved - nextIndex)) };
}

export interface QuantumActOptions extends SendOptions {
  /** Seconds the signed call stays valid (default 600). A call never sent stays valid until then. */
  validFor?: number;
}

/**
 * Has the quantum agent run a Gate call, sent by `relayer`, which pays the gas and is named in the signature so no
 * one else can send it. The Gate call is simulated as the agent first and its gas set from that, so a call the Gate
 * would refuse is never signed; the act transaction is simulated again after signing and is not sent if the Gate
 * would refuse it then. Returns the transaction hash once broadcast (see quantumActReceipt).
 */
export async function sendAsQuantumAgent(client: PublicClient, relayer: Wallet, agent: Address, key: QuantumAgentKey, call: GateCall, o: QuantumActOptions = {}): Promise<Hex> {
  const status = await quantumAgentStatus(client, agent);
  const mine = key.signer.publicKey();
  if (status.quantumId.toLowerCase() !== mine.quantumId.toLowerCase() || status.quantumRoot.toLowerCase() !== mine.quantumRoot.toLowerCase()) {
    throw new Error("this HSS key is not the agent's current key");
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
    generation: generationOf(client, key),
    head: () => headBlock(client),
  });
  if (o.shouldSend && !o.shouldSend()) {
    // The signature never left this process, so its index may be handed out again.
    await releaseIndex(key.store, agent, index);
    throw new Error("the send was stopped before the transaction went out");
  }
  const args = [data, deadline, gateGas, relayer.account.address, bytesToHex(signature)] as const;
  // The index is spent from here on: the RPC sees the signature. If the Gate would refuse now, it is not sent.
  const { result } = await client.simulateContract({ account: relayer.account, address: agent, abi: quantumAgentAbi, functionName: "act", args });
  if (!result[0]) {
    const e = decodeMortiseError(result[1]);
    throw new Error(`the Gate refuses this call now, so it was not sent: ${e ? e.name : result[1].slice(0, 10)}`);
  }
  if (o.shouldSend && !o.shouldSend()) throw new Error("the send was stopped before the transaction went out");
  const gas = ((await client.estimateGas({ account: relayer.account, to: agent, data: encodeFunctionData({ abi: quantumAgentAbi, functionName: "act", args }) })) * 12n) / 10n;
  const request = await relayer.prepareTransactionRequest({ to: agent, data: encodeFunctionData({ abi: quantumAgentAbi, functionName: "act", args }), gas });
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
 * which may use its last, rotation-only indices for this. The rotation has no deadline or relayer, so it is sent
 * at once by `relayer`. The new key gets its own index record (initIndex with the agent as contract).
 */
export async function rotateQuantumAgent(client: PublicClient, relayer: Wallet, agent: Address, key: QuantumAgentKey, next: { quantumId: Hex; quantumRoot: Hex }): Promise<Hex> {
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
    generation: generationOf(client, key),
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
