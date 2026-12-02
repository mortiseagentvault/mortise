import { readFileSync, statSync } from "node:fs";
import { createPublicClient, createWalletClient, http, isAddress, isHex, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { robinhood, vaultStatus } from "@mortiseagentvault/sdk";

const PUBLIC_RPC = "https://rpc.mainnet.chain.robinhood.com";

export interface Config {
  vault: Address;
  keyFile: string;
  rpcUrl: string;
}

/**
 * Reads the configuration from the environment:
 *   MORTISE_VAULT           the vault the agent works in (required)
 *   MORTISE_AGENT_KEY_FILE  a file holding the agent's private key, readable by its owner only (required)
 *   MORTISE_RPC_URL_FILE    a file holding the RPC URL, for URLs that carry an API key (optional)
 *   MORTISE_RPC_URL         the RPC URL (optional; defaults to the public Robinhood Chain RPC)
 */
export function configFromEnv(env: NodeJS.ProcessEnv = process.env): Config {
  const vault = env.MORTISE_VAULT;
  if (!vault || !isAddress(vault)) throw new Error("MORTISE_VAULT must be the vault's address");
  const keyFile = env.MORTISE_AGENT_KEY_FILE;
  if (!keyFile) throw new Error("MORTISE_AGENT_KEY_FILE must point to a file holding the agent's private key");
  // An empty value would make viem fall back to another RPC without a word, so it is refused instead.
  let rpcUrl = env.MORTISE_RPC_URL === undefined ? PUBLIC_RPC : env.MORTISE_RPC_URL.trim();
  if (env.MORTISE_RPC_URL_FILE) rpcUrl = readPrivateFile(env.MORTISE_RPC_URL_FILE, "MORTISE_RPC_URL_FILE");
  if (!/^https?:\/\/\S+$/.test(rpcUrl)) throw new Error("the RPC URL must be an http(s) URL");
  return { vault, keyFile, rpcUrl };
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
  const key = readPrivateFile(cfg.keyFile, "MORTISE_AGENT_KEY_FILE");
  const hex = (key.startsWith("0x") ? key : `0x${key}`) as Hex;
  if (!isHex(hex) || hex.length !== 66) throw new Error("MORTISE_AGENT_KEY_FILE must hold a 32-byte hex private key");
  const account = privateKeyToAccount(hex);
  const transport = http(cfg.rpcUrl, { retryCount: 2, retryDelay: 500, timeout: 10_000 });
  const client = createPublicClient({ chain: robinhood, transport });
  const wallet = createWalletClient({ account, chain: robinhood, transport });

  const chainId = await client.getChainId();
  if (chainId !== robinhood.id) throw new Error(`the RPC serves chain ${chainId}, not Robinhood Chain (${robinhood.id})`);
  const status = await vaultStatus(client, cfg.vault);
  if (!status.exists) throw new Error(`no vault is deployed at ${cfg.vault}`);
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
    for (const up of [s.family.controller, s.family.parent]) {
      if (up && !seen.has(up.toLowerCase())) queue.push({ status: await vaultStatus(client, up), depth: depth + 1 });
    }
  }
  return { client, wallet, agent: account.address, vault: cfg.vault };
}

export type Connection = Awaited<ReturnType<typeof connect>>;
