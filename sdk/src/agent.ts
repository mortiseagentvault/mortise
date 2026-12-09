import { decodeEventLog, encodeFunctionData, keccak256, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";
import { adapterAbi, agentLeaseAbi, gateAbi } from "./abis.ts";
import { mortise } from "./addresses.ts";
import type { Action } from "./actions.ts";

type Wallet = WalletClient<Transport, Chain, Account>;

/** What an adapter would do for an action: the market it needs and every call and token involved. */
export function planAction(client: PublicClient, vault: Address, action: Action) {
  return client.readContract({ address: action.adapter, abi: adapterAbi, functionName: "plan", args: [vault, action.data] });
}

/**
 * Runs the actions as the agent without sending anything, exactly as the Gate would, and returns each
 * action's call results. Throws with the Gate's or adapter's error otherwise (see mortiseErrorName). With `lease`,
 * `agent` is the lease's operator and the actions run through the lease (MortiseAgentLease), in the lease's vault.
 */
export async function simulateActions(client: PublicClient, agent: Address, vault: Address, actions: Action[], lease?: Address) {
  if (lease) {
    await checkLeaseVault(client, lease, vault);
    const { result } = await client.simulateContract({ account: agent, address: lease, abi: agentLeaseAbi, functionName: "execute", args: [actions] });
    return result;
  }
  const { result } = await client.simulateContract({ account: agent, address: mortise.gate, abi: gateAbi, functionName: "execute", args: [vault, actions] });
  return result;
}

export interface ActionReceipt {
  transactionHash: Hex;
  gasUsed: bigint;
  executed: { adapter: Address; market: Hex }[];
}

/**
 * Hooks into a send. `shouldSend` is asked right before signing and again right before broadcasting; false
 * stops the send, so nothing goes out. `onSigned` gets the hash just before the broadcast starts.
 */
export interface SendOptions {
  shouldSend?: () => boolean;
  onSigned?: (hash: Hex) => void;
  /** Send through this agent lease (MortiseAgentLease), the wallet being its operator; the vault is the lease's own. */
  lease?: Address;
}

/** The transaction was mined and reverted. */
export class TransactionRevertedError extends Error {
  readonly transactionHash: Hex;
  constructor(hash: Hex) {
    super(`transaction ${hash} reverted`);
    this.name = "TransactionRevertedError";
    this.transactionHash = hash;
  }
}

/** Simulates, then sends the actions from the agent's own key, and returns the transaction hash at once. */
export async function sendActions(client: PublicClient, wallet: Wallet, vault: Address, actions: Action[], o: SendOptions = {}): Promise<Hex> {
  if (o.lease) {
    await checkLeaseVault(client, o.lease, vault);
    const { request } = await client.simulateContract({ account: wallet.account, address: o.lease, abi: agentLeaseAbi, functionName: "execute", args: [actions] });
    return sendSigned(wallet, o.lease, encodeFunctionData({ abi: agentLeaseAbi, functionName: "execute", args: request.args }), o);
  }
  const { request } = await client.simulateContract({ account: wallet.account, address: mortise.gate, abi: gateAbi, functionName: "execute", args: [vault, actions] });
  return sendSigned(wallet, mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "execute", args: request.args }), o);
}

/** Simulates, then sends the actions from the agent's own key and waits for them. The agent pays the gas. */
export async function executeActions(client: PublicClient, wallet: Wallet, vault: Address, actions: Action[], o: Pick<SendOptions, "lease"> = {}): Promise<ActionReceipt> {
  return actionReceipt(client, await sendActions(client, wallet, vault, actions, o));
}

/** Sends a trigger of an enabled module (the module decides who may trigger it, e.g. its keeper); returns the hash. */
export async function sendTrigger(client: PublicClient, wallet: Wallet, vault: Address, module: Address, o: SendOptions = {}): Promise<Hex> {
  if (o.lease) {
    await checkLeaseVault(client, o.lease, vault);
    const { request } = await client.simulateContract({ account: wallet.account, address: o.lease, abi: agentLeaseAbi, functionName: "trigger", args: [module] });
    return sendSigned(wallet, o.lease, encodeFunctionData({ abi: agentLeaseAbi, functionName: "trigger", args: request.args }), o);
  }
  const { request } = await client.simulateContract({ account: wallet.account, address: mortise.gate, abi: gateAbi, functionName: "trigger", args: [vault, module] });
  return sendSigned(wallet, mortise.gate, encodeFunctionData({ abi: gateAbi, functionName: "trigger", args: request.args }), o);
}

/** Runs what an enabled module proposes now and waits for it. */
export async function triggerModule(client: PublicClient, wallet: Wallet, vault: Address, module: Address, o: Pick<SendOptions, "lease"> = {}): Promise<ActionReceipt> {
  return actionReceipt(client, await sendTrigger(client, wallet, vault, module, o));
}

/** A lease acts only in its own vault: a different `vault` is refused rather than silently ignored. */
async function checkLeaseVault(client: PublicClient, lease: Address, vault: Address): Promise<void> {
  const own = await client.readContract({ address: lease, abi: agentLeaseAbi, functionName: "VAULT" });
  if (own.toLowerCase() !== vault.toLowerCase()) throw new Error(`the lease ${lease} acts in the vault ${own}, not ${vault}`);
}

/**
 * Sends one transaction. With a local key it is signed here, so its hash is known before it is broadcast: if the RPC
 * then fails to answer, the caller still has the hash to check instead of sending again; and `shouldSend` is checked
 * right before the broadcast.
 */
export async function sendSigned(wallet: Wallet, to: Address, data: Hex, o: SendOptions): Promise<Hex> {
  if (wallet.account.type !== "local") return wallet.sendTransaction({ to, data });
  const stopped = () => new Error("the send was stopped before the transaction went out");
  const prepared = await wallet.prepareTransactionRequest({ to, data });
  if (o.shouldSend && !o.shouldSend()) throw stopped();
  const signed = await wallet.signTransaction(prepared);
  const hash = keccak256(signed);
  // No await between this check and the start of the broadcast, so a stop can never land in between.
  if (o.shouldSend && !o.shouldSend()) throw stopped();
  o.onSigned?.(hash);
  await wallet.sendRawTransaction({ serializedTransaction: signed });
  return hash;
}

/** Waits for a Gate transaction and lists the actions it ran. Throws on revert or after `timeoutMs`. */
export async function actionReceipt(client: PublicClient, hash: Hex, timeoutMs = 180_000): Promise<ActionReceipt> {
  const receipt = await client.waitForTransactionReceipt({ hash, timeout: timeoutMs });
  if (receipt.status !== "success") throw new TransactionRevertedError(hash);
  const executed: { adapter: Address; market: Hex }[] = [];
  for (const log of receipt.logs) {
    if (log.address.toLowerCase() !== mortise.gate.toLowerCase()) continue;
    try {
      const ev = decodeEventLog({ abi: gateAbi, data: log.data, topics: log.topics });
      if (ev.eventName === "ActionExecuted") executed.push({ adapter: ev.args.adapter, market: ev.args.market });
    } catch {
      // Only ActionExecuted is reported.
    }
  }
  return { transactionHash: hash, gasUsed: receipt.gasUsed, executed };
}

/**
 * What an actor (an agent, or a module) may do in a vault right now: whether it is live, which adapters it may
 * use and with which markets, and how much of each token is left under its caps in the current window.
 */
export async function permissions(
  client: PublicClient,
  vault: Address,
  actor: Address,
  q: { adapters: Address[]; tokens: Address[]; markets?: { adapter: Address; market: Hex }[] },
) {
  const g = { address: mortise.gate, abi: gateAbi } as const;
  const [installed, live, until, paused, openFloor, block] = await Promise.all([
    client.readContract({ ...g, functionName: "installed", args: [vault] }),
    client.readContract({ ...g, functionName: "isAgent", args: [vault, actor] }),
    client.readContract({ ...g, functionName: "agentUntil", args: [vault, actor] }),
    client.readContract({ ...g, functionName: "isPaused", args: [vault] }),
    client.readContract({ ...g, functionName: "hasOpenFloor", args: [vault, actor] }),
    client.getBlock(),
  ]);
  const adapters = await Promise.all(
    q.adapters.map(async (adapter) => ({
      adapter,
      canUse: await client.readContract({ ...g, functionName: "canUse", args: [vault, actor, adapter] }),
      openMarkets: await client.readContract({ ...g, functionName: "hasOpenMarkets", args: [vault, actor, adapter] }),
    })),
  );
  const now = block.timestamp;
  const caps = await Promise.all(
    q.tokens.map(async (token) => {
      const c = await client.readContract({ ...g, functionName: "cap", args: [vault, actor, token] });
      const fresh = c.period === 0n || now >= c.windowStart + c.period;
      const used = fresh ? 0n : c.used;
      return { token, limit: c.limit, period: c.period, used, left: c.limit > used ? c.limit - used : 0n, resetsAt: fresh ? undefined : c.windowStart + c.period };
    }),
  );
  const markets = await Promise.all(
    (q.markets ?? []).map(async (m) => ({ ...m, allowed: await client.readContract({ ...g, functionName: "isMarket", args: [vault, m.adapter, m.market] }) })),
  );
  return { installed, live, until, paused, openFloor, adapters, caps, markets };
}

/** The floor the vault set for selling tokenIn for tokenOut, in raw tokenOut per 1e36 raw tokenIn (0 = none). */
export function minRate(client: PublicClient, vault: Address, tokenIn: Address, tokenOut: Address): Promise<bigint> {
  return client.readContract({ address: mortise.gate, abi: gateAbi, functionName: "minRate", args: [vault, tokenIn, tokenOut] });
}
