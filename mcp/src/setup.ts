import { closeSync, existsSync, fsyncSync, mkdirSync, openSync, rmSync, statSync, writeSync } from "node:fs";
import { join, resolve } from "node:path";
import { createPublicClient, http, type Address } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { HssSigner, generateQuantumPhrase, hssKeyFromPhrase, predictCosignedAgent, robinhood } from "@mortiseagentvault/sdk";

export interface QuantumSetup {
  dir: string;
  phraseFile: string;
  relayerKeyFile: string;
  stateDir: string;
  agent: Address;
  relayer: Address;
}

/** Writes `text` to a new file only its owner can read; refuses to replace an existing one. */
function writeNew(path: string, text: string) {
  const fd = openSync(path, "wx", 0o600);
  try {
    writeSync(fd, text + "\n");
    fsyncSync(fd);
  } finally {
    closeSync(fd);
  }
}

/**
 * Makes a quantum agent's keys in `dir`: a new 24-word phrase (agent.phrase) and a new relayer key (relayer.key),
 * both mode 600, and the empty index directory (hss). Never replaces a file that exists. The agent's address is
 * read from the chain before anything is written, so a failed read leaves nothing behind.
 */
export async function quantumNew(dirArg: string, rpcUrl: string): Promise<QuantumSetup> {
  const dir = resolve(dirArg);
  const phraseFile = join(dir, "agent.phrase");
  const relayerKeyFile = join(dir, "relayer.key");
  const stateDir = join(dir, "hss");
  for (const p of [phraseFile, relayerKeyFile, stateDir]) {
    if (existsSync(p)) throw new Error(`${p} already exists; quantum-new never replaces keys, so choose a new directory`);
  }

  const phrase = generateQuantumPhrase();
  const relayerKey = generatePrivateKey();
  const client = createPublicClient({ chain: robinhood, transport: http(rpcUrl, { retryCount: 2, timeout: 10_000 }) });
  const chainId = await client.getChainId();
  if (chainId !== robinhood.id) throw new Error(`the RPC serves chain ${chainId}, not Robinhood Chain (${robinhood.id})`);
  // A co-signed agent (v1.1): the relayer is its co-signer, so its calls need both the phrase's key and the relayer's.
  const agent = await predictCosignedAgent(client, privateKeyToAccount(relayerKey).address, new HssSigner(hssKeyFromPhrase(phrase, 0)).publicKey());

  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const st = statSync(dir);
  if (typeof process.getuid === "function" && st.uid !== process.getuid()) throw new Error(`${dir} belongs to another user`);
  if ((st.mode & 0o077) !== 0) throw new Error(`${dir} is open to other users; use a directory only you can read (chmod 700)`);
  writeNew(phraseFile, phrase);
  let wroteRelayerKey = false;
  try {
    writeNew(relayerKeyFile, relayerKey);
    wroteRelayerKey = true;
    mkdirSync(stateDir, { mode: 0o700 });
  } catch (err) {
    // Only what this run wrote is removed: the phrase made a moment ago and never used, and the relayer key if it
    // was this run's. A file another process put there in the meantime stays.
    rmSync(phraseFile, { force: true });
    if (wroteRelayerKey) rmSync(relayerKeyFile, { force: true });
    throw err;
  }
  return { dir, phraseFile, relayerKeyFile, stateDir, agent, relayer: privateKeyToAccount(relayerKey).address };
}

export function describeSetup(s: QuantumSetup): string {
  return [
    `Agent address    ${s.agent}`,
    `Relayer address  ${s.relayer}  (the agent's co-signer: only it sends the agent's calls; send it a little ETH for gas)`,
    "",
    `Written in ${s.dir}, readable by you only:`,
    "  agent.phrase   the agent's 24-word backup phrase: copy it somewhere offline now",
    "  relayer.key    the relayer's private key, the agent's second key",
    "  hss            the record of used signatures: never copy, sync or back it up",
    "",
    "Next: the vault's owner plugs the agent address in, then the MCP client starts this server with",
    `  MORTISE_QUANTUM_PHRASE_FILE=${s.phraseFile}`,
    `  MORTISE_QUANTUM_STATE_DIR=${s.stateDir}`,
    `  MORTISE_RELAYER_KEY_FILE=${s.relayerKeyFile}`,
    "and MORTISE_VAULT. Its first start creates the agent contract, with the relayer paying.",
  ].join("\n");
}
