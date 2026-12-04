import { readFileSync, statSync } from "node:fs";
import { createPublicClient, createWalletClient, http, isAddress, isHex, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";

type Wallet = WalletClient<Transport, Chain, Account>;
import { privateKeyToAccount } from "viem/accounts";
import {
  HSS_LEAD,
  HssSigner,
  checkRestore,
  createQuantumAgent,
  hssKeyFromPhrase,
  initIndex,
  numberRestoreAt,
  predictQuantumAgent,
  quantumAgentStatus,
  restoreCounterKey,
  restoreFunding,
  restoreGeneration,
  restoreIndex,
  robinhood,
  vaultStatus,
  type QuantumAgentKey,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";

const PUBLIC_RPC = "https://rpc.mainnet.chain.robinhood.com";

/** A quantum agent: its HSS key's phrase file and key number, where its indices are recorded, and how it starts. */
export interface QuantumConfig {
  phraseFile: string;
  keyNumber: number;
  stateDir: string;
  agent: Address | undefined;
  restore: boolean;
}

export interface Config {
  vault: Address;
  /** The agent's key, or with `quantum` the relayer's key, which only pays gas. */
  keyFile: string;
  rpcUrl: string;
  quantum: QuantumConfig | undefined;
}

/**
 * Reads the configuration from the environment:
 *   MORTISE_VAULT           the vault the agent works in (required)
 *   MORTISE_AGENT_KEY_FILE  a file holding the agent's private key, readable by its owner only (required for an
 *                           ECDSA agent)
 *   MORTISE_RPC_URL_FILE    a file holding the RPC URL, for URLs that carry an API key (optional)
 *   MORTISE_RPC_URL         the RPC URL (optional; defaults to the public Robinhood Chain RPC)
 * A quantum agent (MortiseQuantumAgent, signed by a hash-based key) instead takes:
 *   MORTISE_QUANTUM_PHRASE_FILE  a file holding the agent's 24-word backup phrase, readable by its owner only
 *   MORTISE_QUANTUM_KEY_NUMBER   which key of the phrase the agent holds now (optional; default 0)
 *   MORTISE_QUANTUM_STATE_DIR    where the key's used indices are recorded; never back it up, sync or copy it
 *   MORTISE_QUANTUM_AGENT        the agent's address (optional; by default the one its first key gives)
 *   MORTISE_RELAYER_KEY_FILE     a file holding the private key of the account that sends and pays for the agent's calls
 *   MORTISE_QUANTUM_RESTORE=1    for one start only, when restoring the phrase on a machine without its record (or to
 *                                continue past operations that will never land): numbers the restore on chain (the
 *                                relayer pays a little gas) and starts past anything signed elsewhere
 */
export function configFromEnv(env: NodeJS.ProcessEnv = process.env): Config {
  const vault = env.MORTISE_VAULT;
  if (!vault || !isAddress(vault)) throw new Error("MORTISE_VAULT must be the vault's address");
  let quantum: QuantumConfig | undefined;
  if (env.MORTISE_QUANTUM_PHRASE_FILE) {
    if (env.MORTISE_AGENT_KEY_FILE) throw new Error("set MORTISE_AGENT_KEY_FILE for an ECDSA agent or MORTISE_QUANTUM_PHRASE_FILE for a quantum agent, not both");
    if (!env.MORTISE_RELAYER_KEY_FILE) throw new Error("a quantum agent needs MORTISE_RELAYER_KEY_FILE, the key of the account that sends its calls");
    if (!env.MORTISE_QUANTUM_STATE_DIR) throw new Error("a quantum agent needs MORTISE_QUANTUM_STATE_DIR, where its used key indices are recorded");
    const keyNumber = Number(env.MORTISE_QUANTUM_KEY_NUMBER ?? "0");
    if (!Number.isInteger(keyNumber) || keyNumber < 0 || keyNumber > 0xffff) throw new Error("MORTISE_QUANTUM_KEY_NUMBER must be 0 to 65535");
    const agent = env.MORTISE_QUANTUM_AGENT;
    if (agent !== undefined && !isAddress(agent)) throw new Error("MORTISE_QUANTUM_AGENT must be an address");
    quantum = { phraseFile: env.MORTISE_QUANTUM_PHRASE_FILE, keyNumber, stateDir: env.MORTISE_QUANTUM_STATE_DIR, agent, restore: env.MORTISE_QUANTUM_RESTORE === "1" };
  }
  const keyFile = quantum ? env.MORTISE_RELAYER_KEY_FILE! : env.MORTISE_AGENT_KEY_FILE;
  if (!keyFile) throw new Error("MORTISE_AGENT_KEY_FILE must point to a file holding the agent's private key");
  return { vault, keyFile, rpcUrl: rpcUrlFromEnv(env), quantum };
}

/** The RPC URL from MORTISE_RPC_URL_FILE or MORTISE_RPC_URL, else the public Robinhood Chain RPC. */
export function rpcUrlFromEnv(env: NodeJS.ProcessEnv = process.env): string {
  // An empty value would make viem fall back to another RPC without a word, so it is refused instead.
  let rpcUrl = env.MORTISE_RPC_URL === undefined ? PUBLIC_RPC : env.MORTISE_RPC_URL.trim();
  if (env.MORTISE_RPC_URL_FILE) rpcUrl = readPrivateFile(env.MORTISE_RPC_URL_FILE, "MORTISE_RPC_URL_FILE");
  if (!/^https?:\/\/\S+$/.test(rpcUrl)) throw new Error("the RPC URL must be an http(s) URL");
  return rpcUrl;
}

/** Reads a secret file, refusing one that other users can read or write. */
function readPrivateFile(path: string, name: string): string {
  const st = statSync(path);
  if (!st.isFile()) throw new Error(`${name} is not a regular file`);
  if ((st.mode & 0o077) !== 0) throw new Error(`${name} is readable or writable by other users; run chmod 600 on it`);
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error(`${name} belongs to another user`);
  return readFileSync(path, "utf8").trim();
}

/**
 * Builds the clients and checks the key before any tool runs: the vault must exist, and the key must be neither
 * a root key nor a guardian of the vault. An agent key belongs in the Gate, where the owner's limits apply.
 */
export async function connect(cfg: Config) {
  const keyName = cfg.quantum ? "MORTISE_RELAYER_KEY_FILE" : "MORTISE_AGENT_KEY_FILE";
  const key = readPrivateFile(cfg.keyFile, keyName);
  const hex = (key.startsWith("0x") ? key : `0x${key}`) as Hex;
  if (!isHex(hex) || hex.length !== 66) throw new Error(`${keyName} must hold a 32-byte hex private key`);
  const account = privateKeyToAccount(hex);
  const transport = http(cfg.rpcUrl, { retryCount: 2, retryDelay: 500, timeout: 10_000 });
  const client = createPublicClient({ chain: robinhood, transport });
  const wallet = createWalletClient({ account, chain: robinhood, transport });

  const chainId = await client.getChainId();
  if (chainId !== robinhood.id) throw new Error(`the RPC serves chain ${chainId}, not Robinhood Chain (${robinhood.id})`);
  const status = await vaultStatus(client, cfg.vault);
  if (!status.exists) throw new Error(`no vault is deployed at ${cfg.vault}`);
  // A quantum agent's key is the phrase's; the relayer's key only sends. Both stay out of the vault's root.
  // Checked before anything is sent: the quantum agent's key and address, not yet its record or contract.
  const q = cfg.quantum ? await quantumKey(cfg.quantum, client) : undefined;
  // The vault's own root and guardians, then those of every vault above it: the sub-vault parent whose root
  // runs it through MortiseSubVaults, and the Gate's family parent.
  const me = account.address.toLowerCase();
  const seen = new Set<string>();
  const queue: { status: Awaited<ReturnType<typeof vaultStatus>>; depth: number }[] = [{ status, depth: 0 }];
  while (queue.length > 0) {
    const { status: s, depth } = queue.shift()!;
    if (!s.exists || seen.has(s.vault.toLowerCase()) || depth > 8) continue;
    seen.add(s.vault.toLowerCase());
    const whose = depth === 0 ? "the vault" : `the parent vault ${s.vault}`;
    if (s.root.members.some((m) => m.type === "ecdsa" && m.signer.toLowerCase() === me)) {
      throw new Error(`this key is a root key of ${whose}; give the agent its own key and add it with gate.setAgent`);
    }
    if (s.recovery.guardians.some((g) => g.toLowerCase() === me)) throw new Error(`this key is a guardian of ${whose}; give the agent its own key`);
    if (q && s.recovery.guardians.some((g) => g.toLowerCase() === q.agent.toLowerCase())) throw new Error(`the quantum agent is a guardian of ${whose}`);
    if (q && s.quantum?.key.quantumId.toLowerCase() === q.signer.publicKey().quantumId.toLowerCase()) {
      throw new Error(`the agent's HSS key is the root key of ${whose}; give the agent its own phrase`);
    }
    for (const up of [s.family.controller, s.family.parent]) {
      if (up && !seen.has(up.toLowerCase())) queue.push({ status: await vaultStatus(client, up), depth: depth + 1 });
    }
  }
  const quantum = q ? await quantumStart(q, client, wallet, transport) : undefined;
  return { client, wallet, agent: quantum ? quantum.agent : account.address, vault: cfg.vault, quantum };
}

/** The quantum agent's key from its phrase, and its address. Reads only. */
async function quantumKey(q: QuantumConfig, client: PublicClient) {
  const phrase = readPrivateFile(q.phraseFile, "MORTISE_QUANTUM_PHRASE_FILE");
  const signer = new HssSigner(hssKeyFromPhrase(phrase, q.keyNumber));
  const agent = q.agent ?? (await predictQuantumAgent(client, signer.publicKey()));
  return { config: q, phrase, signer, agent };
}

/**
 * Loads a quantum agent: its key from the phrase, its address, its index record. A record is started from zero only
 * when this start creates the agent (no signature for it can exist before); otherwise a missing record means this
 * machine never signed for it, and only an explicit restore (MORTISE_QUANTUM_RESTORE=1) may start one.
 */
async function quantumStart(k: Awaited<ReturnType<typeof quantumKey>>, client: PublicClient, relayer: Wallet, transport: Transport) {
  const { config: q, phrase, signer, agent } = k;
  const pub = signer.publicKey();
  const store = fileIndexStore(q.stateDir, pub.quantumId);
  const counterAccount = privateKeyToAccount(restoreCounterKey(phrase));
  const code = await client.getCode({ address: agent });
  let created = false;
  if (!code || code === "0x") {
    if (q.agent) throw new Error(`no quantum agent is deployed at ${q.agent}`);
    // Only a deployment by this start's own transaction proves no signature for the agent exists anywhere.
    created = (await createQuantumAgent(client, relayer, pub)).created;
  }
  const st = await quantumAgentStatus(client, agent);
  if (st.quantumId.toLowerCase() !== pub.quantumId.toLowerCase() || st.quantumRoot.toLowerCase() !== pub.quantumRoot.toLowerCase()) {
    throw new Error(`the agent's current key is not key ${q.keyNumber} of this phrase; set MORTISE_QUANTUM_KEY_NUMBER to the key it holds`);
  }
  const record = await store.update(async (r) => ({ result: r }));
  const hasRecord = record !== undefined;
  if (q.restore && record && record.next < Math.max(st.nextIndex, record.base) + HSS_LEAD) {
    throw new Error("this machine has a working record of the key: remove MORTISE_QUANTUM_RESTORE, which is for one start only");
  }
  if (q.restore) {
    // A restore numbered on chain: also the way past HSS_LEAD signed operations that will never land, as it starts
    // past everything this machine handed out (restoreIndex refuses otherwise).
    await checkRestore(store, agent);
    const counter = createWalletClient({ account: counterAccount, chain: robinhood, transport });
    const need = await restoreFunding(client, counter.account.address);
    const have = await client.getBalance({ address: counter.account.address });
    if (have < need) {
      const fund = await relayer.sendTransaction({ to: counter.account.address, value: need - have });
      await client.waitForTransactionReceipt({ hash: fund });
    }
    const { number, block } = await numberRestoreAt(client, counter);
    // The agent's index in the block that numbered the restore, so nothing signed before it is skipped over.
    await restoreIndex(store, agent, (await quantumAgentStatus(client, agent, block)).nextIndex, number);
  } else if (!hasRecord) {
    if (created && st.nextIndex === 0) await initIndex(store, { contract: agent, generation: await restoreGeneration(client, counterAccount.address) });
    else throw new Error(`no record of this key's used indices in ${q.stateDir}; if the phrase is being restored on this machine, start once with MORTISE_QUANTUM_RESTORE=1`);
  }
  return { agent, key: { signer, store, counter: counterAccount.address } satisfies QuantumAgentKey, keysLeft: st.left };
}

export type Connection = Awaited<ReturnType<typeof connect>>;
