import { readFileSync, statSync } from "node:fs";
import { isAbsolute } from "node:path";
import { createPublicClient, createWalletClient, http, isAddress, isHex, type Account, type Address, type Chain, type Hex, type PublicClient, type Transport, type WalletClient } from "viem";

type Wallet = WalletClient<Transport, Chain, Account>;
import { privateKeyToAccount } from "viem/accounts";
import {
  HSS_LEAD,
  HssSigner,
  agentLeaseAbi,
  checkRestore,
  createCosignedAgent,
  predictQuantumAgent,
  hssKeyFromPhrase,
  hssKeyHolders,
  initIndex,
  isMortiseLease,
  isQuantumAgent,
  mortise,
  numberPhraseRestore,
  predictCosignedAgent,
  quantumAgentStatus,
  quantumPhraseOf,
  restoreChainFor,
  restoreCounterOf,
  restoreStart,
  restoreIndex,
  robinhood,
  vaultStatus,
  type QuantumAgentKey,
} from "@mortiseagentvault/sdk";
import { fileIndexStore } from "@mortiseagentvault/sdk/node";
import { VaultCredit } from "@mortiseagentvault/sdk/credit";
import { payerKeyStore } from "./payerKeys.ts";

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
  /** An agent lease (MortiseAgentLeaseV2, or one of the first factory) the key acts through as its operator; the lease is the vault's agent. */
  lease: Address | undefined;
  /** Where one-time x402 payer keys are kept; without it, x402 pays through the escrow only. */
  x402KeyDir: string | undefined;
  /** Where the vault's private AI credit is kept; without it, the credit tools are left out. */
  creditDir: string | undefined;
}

/**
 * Reads the configuration from the environment. An agent that starts with no vault sets only MORTISE_HOME (and the RPC
 * settings): a directory, readable by its user only, where the server keeps the agent's key and its vault (see
 * home.ts). Otherwise:
 *   MORTISE_VAULT           the vault the agent works in (required)
 *   MORTISE_AGENT_KEY_FILE  a file holding the agent's private key, readable by its owner only (required for an
 *                           ECDSA agent)
 *   MORTISE_RPC_URL_FILE    a file holding the RPC URL, for URLs that carry an API key (optional)
 *   MORTISE_RPC_URL         the RPC URL (optional; defaults to the public Robinhood Chain RPC)
 *   MORTISE_LEASE           an agent lease (MortiseAgentLease) whose operator the key is (optional): the agent acts
 *                           through the lease, which the vault names in its Gate, and stops when the owner stops renewing
 *   MORTISE_X402_KEY_DIR    where one-time x402 payer keys are kept, a directory readable by its owner only (optional;
 *                           without it, x402 pays through the escrow only)
 *   MORTISE_CREDIT_DIR      where private AI credit is kept, a directory readable by its owner only (optional; without
 *                           it, the credit tools are left out; MORTISE_HOME keeps it in its own "credit")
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
/** An address from the environment; a mixed-case one must carry a correct EIP-55 checksum, and the error says so. */
function envAddress(name: string, value: string, what: string): Address {
  if (!/^0x[0-9a-fA-F]{40}$/.test(value)) throw new Error(`${name} must be ${what}`);
  if (!isAddress(value)) throw new Error(`${name}: its letters are not in EIP-55 checksum case; copy the address again, or give it in lowercase`);
  return value as Address;
}

export function configFromEnv(env: NodeJS.ProcessEnv = process.env): Config {
  if (!env.MORTISE_VAULT) throw new Error("MORTISE_VAULT must be the vault's address");
  const vault = envAddress("MORTISE_VAULT", env.MORTISE_VAULT, "the vault's address");
  let quantum: QuantumConfig | undefined;
  if (env.MORTISE_QUANTUM_PHRASE_FILE) {
    if (env.MORTISE_AGENT_KEY_FILE) throw new Error("set MORTISE_AGENT_KEY_FILE for an ECDSA agent or MORTISE_QUANTUM_PHRASE_FILE for a quantum agent, not both");
    if (!env.MORTISE_RELAYER_KEY_FILE) throw new Error("a quantum agent needs MORTISE_RELAYER_KEY_FILE, the key of the account that sends its calls");
    if (!env.MORTISE_QUANTUM_STATE_DIR) throw new Error("a quantum agent needs MORTISE_QUANTUM_STATE_DIR, where its used key indices are recorded");
    const keyNumber = Number(env.MORTISE_QUANTUM_KEY_NUMBER ?? "0");
    if (!Number.isInteger(keyNumber) || keyNumber < 0 || keyNumber > 0xffff) throw new Error("MORTISE_QUANTUM_KEY_NUMBER must be 0 to 65535");
    const agent = env.MORTISE_QUANTUM_AGENT === undefined ? undefined : envAddress("MORTISE_QUANTUM_AGENT", env.MORTISE_QUANTUM_AGENT, "an address");
    quantum = { phraseFile: env.MORTISE_QUANTUM_PHRASE_FILE, keyNumber, stateDir: env.MORTISE_QUANTUM_STATE_DIR, agent, restore: env.MORTISE_QUANTUM_RESTORE === "1" };
  }
  const keyFile = quantum ? env.MORTISE_RELAYER_KEY_FILE! : env.MORTISE_AGENT_KEY_FILE;
  if (!keyFile) throw new Error("MORTISE_AGENT_KEY_FILE must point to a file holding the agent's private key");
  const lease = env.MORTISE_LEASE === undefined ? undefined : envAddress("MORTISE_LEASE", env.MORTISE_LEASE, "the lease's address");
  if (lease && quantum) throw new Error("MORTISE_LEASE is for an ECDSA operator key, not a quantum agent");
  const x402KeyDir = env.MORTISE_X402_KEY_DIR?.trim() || undefined;
  const creditDir = env.MORTISE_CREDIT_DIR?.trim() || undefined;
  // From another working directory a relative one would hold no credit.
  if (creditDir && !isAbsolute(creditDir)) throw new Error("MORTISE_CREDIT_DIR must be a whole path, from the root on");
  return { vault, keyFile, rpcUrl: rpcUrlFromEnv(env), quantum, lease, x402KeyDir, creditDir };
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
export function readPrivateFile(path: string, name: string): string {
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
  const q = cfg.quantum ? await quantumKey(cfg.quantum, client, account.address) : undefined;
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
    // The vault's own HSS keys, a proposed one included.
    const rootHss = !s.quantum ? [] : s.quantum.version === 2 ? [s.quantum.keys.pq.lmsId, s.quantum.pending?.pq.lmsId] : [s.quantum.key.quantumId];
    if (q && rootHss.some((id) => id?.toLowerCase() === q.signer.publicKey().quantumId.toLowerCase())) {
      throw new Error(`the agent's HSS key is the root key of ${whose}; give the agent its own phrase`);
    }
    for (const up of [s.family.controller, s.family.parent]) {
      if (up && !seen.has(up.toLowerCase())) queue.push({ status: await vaultStatus(client, up), depth: depth + 1 });
    }
  }
  if (cfg.lease) await checkLeaseOf(client, cfg.lease, cfg.vault, account.address);
  const quantum = q ? await quantumStart(q, client, wallet) : undefined;
  const payerKeys = cfg.x402KeyDir ? payerKeyStore(cfg.x402KeyDir, cfg.vault) : undefined;
  const credit = cfg.creditDir ? new VaultCredit({ dir: cfg.creditDir, vault: cfg.vault, rpcUrl: cfg.rpcUrl }) : undefined;
  return { client, wallet, agent: quantum ? quantum.agent : (cfg.lease ?? account.address), vault: cfg.vault, quantum, lease: cfg.lease, payerKeys, credit };
}

/** The lease must be one of Mortise's, for this vault and this key; whether it is live is the lease's own business. */
async function checkLeaseOf(client: PublicClient, lease: Address, vault: Address, operator: Address) {
  const code = await client.getCode({ address: lease });
  if (!code || code === "0x") throw new Error(`no agent lease is deployed at ${lease}`);
  if (!(await isMortiseLease(client, lease))) throw new Error(`${lease} was not created by a Mortise lease factory`);
  const read = (functionName: "VAULT" | "OPERATOR" | "GATE") => client.readContract({ address: lease, abi: agentLeaseAbi, functionName });
  const [v, o, g] = await Promise.all([read("VAULT"), read("OPERATOR"), read("GATE")]).catch(() => {
    throw new Error(`${lease} is not an agent lease`);
  });
  if (g.toLowerCase() !== mortise.gate.toLowerCase()) throw new Error(`the lease at ${lease} is for another Gate`);
  if (v.toLowerCase() !== vault.toLowerCase()) throw new Error(`the lease at ${lease} is for the vault ${v}, not ${vault}`);
  if (o.toLowerCase() !== operator.toLowerCase()) throw new Error(`this key is not the lease's operator (${o})`);
}

const hasCode = async (client: PublicClient, address: Address) => {
  const code = await client.getCode({ address });
  return !!code && code !== "0x";
};

/** The quantum agent's key from its phrase, and its address. Reads only. */
async function quantumKey(q: QuantumConfig, client: PublicClient, relayer: Address) {
  // 24 words, or the same secret as a 64-character hex key; either way the key is checked against the agent's before it signs.
  const phrase = quantumPhraseOf(readPrivateFile(q.phraseFile, "MORTISE_QUANTUM_PHRASE_FILE"));
  const signer = new HssSigner(hssKeyFromPhrase(phrase, q.keyNumber));
  // A new agent is co-signed (v1.1), the relayer being its co-signer. An agent made before 0.4.0 (v1) for this key
  // runs as before; MORTISE_QUANTUM_AGENT may also name either.
  let agent = q.agent ?? (await predictCosignedAgent(client, relayer, signer.publicKey()));
  if (!q.agent && !(await hasCode(client, agent))) {
    const v1 = await predictQuantumAgent(client, signer.publicKey());
    if (await hasCode(client, v1)) agent = v1;
  }
  return { config: q, phrase, signer, agent };
}

/**
 * Loads a quantum agent: its key from the phrase, its address, its index record. A record is started from zero only
 * when this start creates the agent (no signature for it can exist before); otherwise a missing record means this
 * machine never signed for it, and only an explicit restore (MORTISE_QUANTUM_RESTORE=1) may start one.
 */
async function quantumStart(k: Awaited<ReturnType<typeof quantumKey>>, client: PublicClient, relayer: Wallet) {
  const { config: q, phrase, signer, agent } = k;
  const pub = signer.publicKey();
  const store = fileIndexStore(q.stateDir, pub.quantumId);
  const counter = restoreCounterOf(await restoreChainFor(client, phrase));
  const code = await client.getCode({ address: agent });
  let created = false;
  if (!code || code === "0x") {
    if (q.agent) throw new Error(`no quantum agent is deployed at ${q.agent}`);
    // The key may already be an agent's current key at another address: its co-signer was changed, or the key was
    // rotated into it. That agent is the one the vault names, so it is named here rather than a new one made.
    for (const holder of await hssKeyHolders(client, pub.quantumId)) {
      if (!(await isQuantumAgent(client, holder))) continue;
      const h = await quantumAgentStatus(client, holder);
      if (h.quantumId.toLowerCase() === pub.quantumId.toLowerCase() && h.quantumRoot.toLowerCase() === pub.quantumRoot.toLowerCase()) {
        throw new Error(`key ${q.keyNumber} of this phrase is the current key of the quantum agent ${holder}; set MORTISE_QUANTUM_AGENT=${holder}`);
      }
    }
    // Only a deployment by this start's own transaction proves no signature for the agent exists anywhere.
    created = (await createCosignedAgent(client, relayer, relayer.account.address, pub)).created;
  }
  const st = await quantumAgentStatus(client, agent);
  if (st.version === "v1.1" && st.cosigner!.toLowerCase() !== relayer.account.address.toLowerCase()) {
    throw new Error(`the relayer key is not the agent's co-signer (${st.cosigner}): only the co-signer can send its calls`);
  }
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
    // The relayer pays: the restore counter's transaction, and before and after it one that retires SDK 0.3's records.
    const { number, count, block, retiredAfter } = await numberPhraseRestore(client, relayer, phrase);
    // The agent's index in the block that numbered the restore, so nothing signed before it is skipped over.
    await restoreIndex(store, agent, (await quantumAgentStatus(client, agent, block)).nextIndex, number, count);
    if (!retiredAfter) console.error("mortise: the restore is numbered, but the second transaction retiring SDK 0.3's records failed; update every device that holds this phrase");
  } else if (!hasRecord) {
    if (created && st.nextIndex === 0) await initIndex(store, { contract: agent, ...(await restoreStart(client, counter)) });
    else throw new Error(`no record of this key's used indices in ${q.stateDir}; if the phrase is being restored on this machine, start once with MORTISE_QUANTUM_RESTORE=1`);
  }
  return { agent, key: { signer, store, counter } satisfies QuantumAgentKey, keysLeft: st.left };
}

export type Connection = Awaited<ReturnType<typeof connect>>;

// Everything that sends from the agent's key waits its turn here, work tools and owner tools alike, so two
// transactions never pick the same nonce.
const turns = new WeakMap<object, Promise<unknown>>();
export function inTurn<T>(c: object, fn: () => Promise<T>): Promise<T> {
  const next = (turns.get(c) ?? Promise.resolve()).then(fn);
  turns.set(c, next.catch(() => undefined));
  return next;
}
