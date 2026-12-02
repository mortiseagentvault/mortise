// Starts anvil on a fork of Robinhood Chain mainnet, so tests run against the live Mortise contracts.
import { spawn, type ChildProcess } from "node:child_process";
import { createPublicClient, createTestClient, createWalletClient, http, parseEther, type Hex } from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";
import { robinhood } from "@mortiseagentvault/sdk";

// Fresh keys every run. anvil's well-known default keys must not be used on a mainnet fork: on Robinhood Chain they
// carry an EIP-7702 delegation to a sweeper contract that forwards away any ETH they receive.
export const KEYS: Hex[] = Array.from({ length: 7 }, () => generatePrivateKey());

/** Starts the fork, trying again when the public RPC rate-limits anvil's first requests. */
export async function startFork() {
  for (let attempt = 1; ; attempt++) {
    try {
      return await startForkOnce();
    } catch (err) {
      // Rate limits (429) and outages behind Cloudflare (5xx) pass; anything else is a real failure.
      if (attempt >= 3 || !/HTTP error (429|5\d\d)/.test(String(err))) throw err;
      await new Promise((r) => setTimeout(r, 10_000 * attempt));
    }
  }
}

async function startForkOnce() {
  const port = 8600 + Math.floor(Math.random() * 1000);
  const forkUrl = process.env.FORK_RPC ?? "https://rpc.mainnet.chain.robinhood.com";
  const anvil: ChildProcess = spawn(
    "anvil",
    ["--fork-url", forkUrl, "--port", String(port), "--chain-id", "4663", "--hardfork", "osaka", "--accounts", "1", "--retries", "20", "--fork-retry-backoff", "3000", "--compute-units-per-second", "200"],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  let log = "";
  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`anvil did not start: ${mask(log)}`)), 60_000);
    const onData = (b: Buffer) => {
      log += b.toString();
      if (log.includes("Listening on")) {
        clearTimeout(timer);
        resolve();
      }
    };
    anvil.stdout?.on("data", onData);
    anvil.stderr?.on("data", onData);
    anvil.on("exit", (code) => reject(new Error(`anvil exited ${code}: ${mask(log)}`)));
  });
  const transport = http(`http://127.0.0.1:${port}`, { timeout: 120_000 });
  const client = createPublicClient({ chain: robinhood, transport });
  const test = createTestClient({ chain: robinhood, mode: "anvil", transport });
  const accounts = KEYS.map((k) => privateKeyToAccount(k));
  const wallets = accounts.map((account) => createWalletClient({ account, chain: robinhood, transport }));
  for (const a of accounts) await test.setBalance({ address: a.address, value: parseEther("100") });
  return { url: `http://127.0.0.1:${port}`, client, test, accounts, wallets, stop: () => anvil.kill("SIGTERM") };
}

/** Hides an RPC key in anything printed. */
export function mask(s: string) {
  return s.replace(/(\/v2\/)[A-Za-z0-9_-]+/g, "$1<key hidden>");
}
