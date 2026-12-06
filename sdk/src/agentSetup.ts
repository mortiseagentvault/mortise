import { keccak256, type Address, type Hex, type PublicClient } from "viem";
import { mortise } from "./addresses.ts";
import { gate } from "./calls.ts";
import { QUANTUM_AGENT_CODE_HASHES, predictCosignedAgent, predictQuantumAgent } from "./quantumAgent.ts";
import type { Call } from "./userop.ts";

/** How long agentCalls names an agent when no `until` is given. */
export const DEFAULT_AGENT_DAYS = 30;

export interface AgentLimits {
  /** Unix time the Gate stops naming the agent. Default: DEFAULT_AGENT_DAYS from the latest block. */
  until?: bigint;
  /** Adapters the agent may use. */
  adapters: Address[];
  /** Spending caps per token (address zero is ETH), in raw units per `period` seconds. */
  caps: { token: Address; limit: bigint; period: bigint }[];
  /** Adapters on which the agent may use any market, not only those the vault listed. Quantum agents only. */
  openMarkets?: Address[];
  /** Whether the agent may trade without the vault's price floors. Quantum agents only. */
  openFloor?: boolean;
  /**
   * For a quantum agent not deployed yet: its first HSS key and, for a co-signed agent, its co-signer. The agent's
   * address must be the one they predict. A deployed agent is recognised by its code.
   */
  quantum?: { key: { quantumId: Hex; quantumRoot: Hex }; cosigner?: Address };
}

/** Whether `agent` is a deployed Mortise quantum agent (v1 or co-signed), by its code; an EOA or a lease is not. */
export async function isQuantumAgent(client: PublicClient, agent: Address): Promise<boolean> {
  const code = await client.getCode({ address: agent });
  if (!code || code === "0x") return false;
  return Object.values(QUANTUM_AGENT_CODE_HASHES).includes(keccak256(code));
}

/**
 * The calls that name an agent in the vault's Gate with its limits, for the vault's root operation. The agent is named
 * for DEFAULT_AGENT_DAYS unless `until` says otherwise. An ECDSA agent (an ordinary key, or an agent lease run by one)
 * gets no open markets, no open floor and not the ERC-8004 identity adapter: what a stolen or broken ECDSA key could do
 * stays inside the markets and floors the owner listed, and the vault's identity stays with keys that are post-quantum.
 * The Gate's own setters (gate.*) remain for anything else.
 */
export async function agentCalls(client: PublicClient, agent: Address, l: AgentLimits): Promise<Call[]> {
  const code = await client.getCode({ address: agent });
  const deployed = !!code && code !== "0x";
  let quantum = deployed && (await isQuantumAgent(client, agent));
  if (l.quantum && !quantum) {
    if (deployed) throw new Error(`the contract at ${agent} is not a Mortise quantum agent`);
    const predicted = l.quantum.cosigner ? await predictCosignedAgent(client, l.quantum.cosigner, l.quantum.key) : await predictQuantumAgent(client, l.quantum.key);
    if (predicted.toLowerCase() !== agent.toLowerCase()) throw new Error(`${agent} is not the quantum agent this key${l.quantum.cosigner ? " and co-signer" : ""} give (${predicted})`);
    quantum = true;
  }
  if (!quantum) {
    if (l.openMarkets?.length) throw new Error("open markets are for quantum agents only; list the markets the agent may use");
    if (l.openFloor) throw new Error("an open floor is for quantum agents only");
    if (l.adapters.some((a) => a.toLowerCase() === mortise.erc8004.toLowerCase())) throw new Error("the ERC-8004 identity adapter is for quantum agents or the root only");
  }
  const until = l.until ?? (await client.getBlock({ blockTag: "latest" })).timestamp + BigInt(DEFAULT_AGENT_DAYS) * 86_400n;
  if (until === 0n) throw new Error("until 0 removes the agent");
  return [
    gate.setAgent(agent, until),
    ...l.adapters.map((a) => gate.setAdapterAccess(agent, a, true)),
    ...l.caps.map((c) => gate.setCap(agent, c.token, c.limit, c.period)),
    ...(l.openMarkets ?? []).map((a) => gate.setOpenMarkets(agent, a, true)),
    ...(l.openFloor ? [gate.setOpenFloor(agent, true)] : []),
  ];
}
